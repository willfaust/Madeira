/* SPDX-License-Identifier: GPL-3.0-or-later
 * Madeira Converter Exception: see LICENSE-EXCEPTION.md
 *
 * madeira-steam-guest: Madeira Dock's job on the Wine Linux engine. An x86-64 Linux program that runs in the
 * guest beside the game, loads Valve's own unmodified Linux client library (steamclient.so, from the Voile release
 * the player downloaded), hands it the player's own Steam sign-in and asks it whether the account owns the game.
 * Every answer is Valve's: this program has no path that says "ready" when Valve's client says no. While it runs,
 * the game's own Steam API reaches that signed-in client (Steam3Master / SteamClientService).
 *
 * Based on madeira-dock src/session.c and src/auth.c (Copyright 2026 125hz, GPL-3.0-or-later with the Madeira
 * Converter Exception). The two extra calls (BUpdateAppOwnershipTicket, GetAppOwnershipTicketLength) and the order
 * they are asked in follow Obelisk's crates/steam-native (Zagrios, GPL-3.0).
 *
 * Usage: madeira-steam-guest <steamclient.so> <app id> <auth file> <status file> <stop file>
 *        madeira-steam-guest --check <steamclient.so>      no account: checks the client's layout, then exits
 * The auth file is Dock's MDOCK001 envelope. It is unlinked before it is read. No token, account name, Steam ID
 * or path is ever printed: numbers, and source file names from Valve's failed checks.
 * Status file: "ready" or "stopped <code>". Codes are Dock's: 30 unknown client, 33 logon refused, 34 no answer in
 * time, 37 bad sign-in file, 38 no ownership ticket.
 *
 * The program beside this file is built from it, on x86-64 Ubuntu 24.04 with gcc 13.3.0
 * (Ubuntu 13.3.0-6ubuntu2~24.04.2), GNU ld 2.42 and glibc 2.39:
 *   gcc -O2 -Wall -Wextra -s -Wl,--export-dynamic-symbol=pipe2 -o madeira-steam-guest madeira-steam-guest.c -ldl
 * The same tools give the same bytes; another gcc gives a program that differs.
 */
#define _GNU_SOURCE
#include <ctype.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ipc.h>
#include <sys/sem.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

struct callback { int32_t user, id; unsigned char *data; int32_t size; };
struct auth { uint64_t steam_id; uint32_t app_id; char account[65], token[8193]; };

/* IClientUserMap of the bins_sdk_ubuntu12 client in Voile v26.3.0-25 (steamclient.so SHA-256
 * 1a99f39637a505ce2dbfec697dafa118c2d1b8df7dea1412557e2d5ad0a2c7d4, build ID
 * 04049c668c23a4d6503d811c8a0c703f6855653a). Each slot was read from the vtable that belongs to that class's RTTI,
 * and each wrapper names its method in a RIP-relative string (tools/check-steam-guest-layout.py). Same slots as the
 * Windows clients Dock supports. An unknown client fails closed. */
enum { LOGON = 1, LOGGED_ON = 4, CONNECTED = 6, TOKEN = 56, UPDATE_TICKET = 69, TICKET_LENGTH = 103,
       SUBSCRIBED = 181, SUBSCRIPTIONS = 182 };
static const struct { unsigned slot; uintptr_t rva; } layout[] = {
    {LOGON, 0x13edaf0}, {LOGGED_ON, 0x13e3a70}, {CONNECTED, 0x13e3d70}, {TOKEN, 0x148d1f0},
    {UPDATE_TICKET, 0x1421190}, {TICKET_LENGTH, 0x140f970}, {SUBSCRIBED, 0x140e390}, {SUBSCRIPTIONS, 0x145a6a0},
};
#define USER_VTABLE 0x2b37ff8u

static const char *status_path;
static FILE *events;   /* this program's own lines; the client's output is dropped (quiet_client) */

static void event(const char *name, long value)
{
    if (!events) events = stderr;
    fprintf(events, "[linux-steam] %s=%ld\n", name, value);
    fflush(events);
}

static void status(const char *text)
{
    if (!status_path) return;
    char tmp[512];
    if (snprintf(tmp, sizeof tmp, "%s.new", status_path) >= (int)sizeof tmp) return;
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0) return;
    bool ok = write(fd, text, strlen(text)) == (ssize_t)strlen(text);
    close(fd);
    if (ok) rename(tmp, status_path); else unlink(tmp);
}

/* Valve's client names a failed check as "path/file.cpp (line) : text". Only the file's name and the line number go
 * to the log, so a player's log names the check that stopped it. Called by stdio before the client can exit. */
static ssize_t client_text(void *unused, const char *text, size_t size)
{
    static int shown;
    (void)unused;
    for (size_t at = 0; shown < 40 && at + 6 < size; ++at) {
        if (memcmp(text + at, ".cpp (", 6)) continue;
        size_t from = at, end = at + 6;
        while (from && at - from < 48 && (isalnum((unsigned char)text[from - 1]) || text[from - 1] == '_')) --from;
        long line = 0;
        while (end < size && end < at + 12 && isdigit((unsigned char)text[end])) line = line * 10 + (text[end++] - '0');
        if (from == at || end == size || text[end] != ')' || !line) continue;
        char name[72];
        snprintf(name, sizeof name, "check-failed %.*s.cpp", (int)(at - from), text + from);
        event(name, line);
        ++shown;
    }
    return (ssize_t)size;
}

/* The game log can be shared by the player, and Valve's client may print account details or paths: only this
 * program's own numbers and the lines of client_text stay in it. */
static void quiet_client(void)
{
    int own = fcntl(2, F_DUPFD_CLOEXEC, 3), null = open("/dev/null", O_WRONLY | O_CLOEXEC);
    if (own >= 0) events = fdopen(own, "w");
    if (!events || null < 0) return;
    dup2(null, 1);
    dup2(null, 2);
    FILE *text = fopencookie(NULL, "w", (cookie_io_functions_t){.write = client_text});
    if (!text) return;
    setvbuf(text, NULL, _IONBF, 0);
    stderr = text;
}

/* LKD (ObeliskCore 0.2.183-eac, lkd/src/fs/pipe.c) answers EINVAL to a pipe in packet mode (O_DIRECT). Valve's client
 * asks for one in its gamepad helper and ends itself when it gets none (controllerxinput_linux.cpp, the check
 * "m_rgPipe[ 0 ] >= 0 && m_rgPipe[ 1] >= 0"), before any sign-in: Helldivers 2 on 236. This definition comes before
 * libc's for the client's import, so the client gets an ordinary pipe there, and Valve's file stays as it is.
 * Its only other pipe2 call asks for no packet mode. Needs -Wl,--export-dynamic-symbol=pipe2. */
int pipe2(int ends[2], int flags)
{
    int got = (int)syscall(SYS_pipe2, ends, flags);
    if (got && errno == EINVAL && (flags & O_DIRECT)) {
        got = (int)syscall(SYS_pipe2, ends, flags & ~O_DIRECT);
        event("plain-pipe", got == 0);
    }
    return got;
}

/* Valve's client builds its locks on System V semaphores; an engine without them (ObeliskCore 0.2.180-eac) leaves
 * it broken. Logged, so a player's log names that cause at once. */
static void check_semaphores(void)
{
    int id = semget(IPC_PRIVATE, 1, 0600);
    event("sysv-semaphores", id >= 0 ? 1 : -errno);
    if (id >= 0) semctl(id, 0, IPC_RMID);
}

static uint64_t now_ms(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000 + (uint64_t)t.tv_nsec / 1000000;
}

static void sleep_ms(unsigned ms) { usleep(ms * 1000); }
static void clear(void *p, size_t n) { explicit_bzero(p, n); }

static uint64_t little(const unsigned char *p, unsigned count)
{
    uint64_t v = 0;
    for (unsigned i = 0; i < count; ++i) v |= (uint64_t)p[i] << (8 * i);
    return v;
}

/* Dock's envelope, with Dock's checks (madeira-dock src/auth.c). */
static bool parse_auth(const unsigned char *b, size_t size, struct auth *out)
{
    if (size < 24 || memcmp(b, "MDOCK001", 8)) return false;
    uint64_t id = little(b + 8, 8);
    uint32_t app = (uint32_t)little(b + 16, 4);
    size_t name = little(b + 20, 2), token = little(b + 22, 2);
    if ((id >> 56) != 1 || ((id >> 52) & 15) != 1 || ((id >> 32) & 0xfffff) != 1 || !(uint32_t)id || !app ||
        app == UINT32_MAX || !name || name > 64 || !token || token > 8192 || size != 24 + name + token) return false;
    for (size_t i = 24; i < 24 + name; ++i) if (b[i] < 33 || b[i] > 126) return false;
    for (size_t i = 24 + name; i < size; ++i) {
        unsigned char c = b[i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_' ||
              c == '-')) return false;
    }
    out->steam_id = id; out->app_id = app;
    memcpy(out->account, b + 24, name); memcpy(out->token, b + 24 + name, token);
    return true;
}

static bool take_auth(const char *path, struct auth *out)
{
    unsigned char bytes[24 + 64 + 8192 + 1];
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    unlink(path);
    if (fd < 0) return false;
    size_t used = 0;
    ssize_t n;
    while (used < sizeof bytes && (n = read(fd, bytes + used, sizeof bytes - used)) > 0) used += (size_t)n;
    close(fd);
    bool ok = access(path, F_OK) != 0 && used < sizeof bytes && parse_auth(bytes, used, out);
    clear(bytes, sizeof bytes);
    return ok;
}

struct client {
    void *lib, *engine, *user_object;
    uintptr_t base;
    int32_t pipe, user;
    int32_t (*create_global)(int32_t *);
    void (*release_user)(int32_t, int32_t);
    bool (*release_pipe)(int32_t), (*connected)(int32_t, int32_t), (*logged_on)(int32_t, int32_t);
    bool (*get_callback)(int32_t, struct callback *);
    void (*free_callback)(int32_t);
};

/* The object's vtable must be IClientUserMap's, and every slot this program calls must be the inspected method. */
static bool layout_known(const struct client *c)
{
    void **v = *(void ***)c->user_object;
    if ((uintptr_t)v != c->base + USER_VTABLE) { event("user-vtable", (long)((uintptr_t)v - c->base)); return false; }
    for (size_t i = 0; i < sizeof layout / sizeof *layout; ++i)
        if ((uintptr_t)v[layout[i].slot] != c->base + layout[i].rva) { event("user-method-mismatch", layout[i].slot); return false; }
    return true;
}

static bool open_client(struct client *c, const char *path)
{
    c->lib = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!c->lib) { event("client-open", 0); return false; }
    void *(*factory)(const char *, int *) = dlsym(c->lib, "CreateInterface");
    c->create_global = dlsym(c->lib, "Steam_CreateGlobalUser");
    c->release_user = dlsym(c->lib, "Steam_ReleaseUser");
    c->release_pipe = dlsym(c->lib, "Steam_BReleaseSteamPipe");
    c->connected = dlsym(c->lib, "Steam_BConnected");
    c->logged_on = dlsym(c->lib, "Steam_BLoggedOn");
    c->get_callback = dlsym(c->lib, "Steam_BGetCallback");
    c->free_callback = dlsym(c->lib, "Steam_FreeLastCallback");
    Dl_info info;
    if (!factory || !c->create_global || !c->release_user || !c->release_pipe || !c->connected || !c->logged_on ||
        !c->get_callback || !c->free_callback || !dladdr((void *)factory, &info)) { event("client-exports", 0); return false; }
    c->base = (uintptr_t)info.dli_fbase;
    int code = -1;
    c->engine = factory("CLIENTENGINE_INTERFACE_VERSION005", &code);
    if (!c->engine) { event("client-engine", code); return false; }
    c->user = c->create_global(&c->pipe);
    event("global-user", c->user);
    if (c->user <= 0 || c->pipe <= 0) return false;
    /* IClientEngine slot 8, GetIClientUser(user, pipe): Dock's and Obelisk's slot. What it returns is checked by
     * layout_known before any call on it. */
    void *(*get_user)(void *, int32_t, int32_t) = (*(void ***)c->engine)[8];
    if ((uintptr_t)get_user < c->base || !dladdr((void *)get_user, &info) || (uintptr_t)info.dli_fbase != c->base) return false;
    c->user_object = get_user(c->engine, c->user, c->pipe);
    return c->user_object && layout_known(c);
}

static void drain(struct client *c)
{
    for (unsigned i = 0; i < 100; ++i) {
        struct callback cb = {0};
        if (!c->get_callback(c->pipe, &cb)) return;
        if ((cb.id == 102 || cb.id == 103) && cb.data && cb.size >= 4) {
            int32_t result;
            memcpy(&result, cb.data, 4);
            event(cb.id == 102 ? "connect-failed" : "disconnected", result);
        }
        c->free_callback(c->pipe);
    }
}

#define CALL(slot, ret, ...) ((ret (*)(void *, ##__VA_ARGS__))(*(void ***)c.user_object)[slot])

int main(int argc, char **argv)
{
    struct client c = {0};
    struct auth auth = {0};
    int result = 30;
    quiet_client();
    check_semaphores();
    if (argc == 3 && !strcmp(argv[1], "--check")) {
        bool ok = open_client(&c, argv[2]);
        event("layout-known", ok);
        _exit(ok ? 0 : 30);
    }
    if (argc != 6) return 2;
    status_path = argv[4];
    const char *stop = argv[5];
    unlink(status_path);
    char *end = NULL;
    unsigned long app = strtoul(argv[2], &end, 10);
    if (!take_auth(argv[3], &auth) || !end || *end || app != auth.app_id) { result = 37; goto done; }
    if (!open_client(&c, argv[1])) goto done;
    CALL(TOKEN, void, const char *, const char *)(c.user_object, auth.token, auth.account);
    clear(auth.token, sizeof auth.token);
    int32_t started = CALL(LOGON, int32_t, uint64_t)(c.user_object, auth.steam_id);
    clear(&auth, sizeof auth);
    event("logon-start", started);
    if (started != 1) { result = 33; goto done; }

    uint32_t *apps = calloc(65536, sizeof *apps);
    if (!apps) goto done;
    uint64_t begin = now_ms(), asked = 0;
    bool online = false, owned = false, ready = false;
    result = 34;
    while (access(stop, F_OK) != 0) {
        drain(&c);
        uint64_t now = now_ms();
        bool signed_in = c.logged_on(c.user, c.pipe) && c.connected(c.user, c.pipe) &&
            CALL(LOGGED_ON, bool)(c.user_object) && CALL(CONNECTED, bool)(c.user_object);
        if (signed_in != online) { online = signed_in; event("online", online); }
        if (!ready && online && now - asked >= 250) {
            asked = now;
            if (!owned) {
                /* Two answers of Valve's client to the same question, as in Dock. */
                owned = CALL(SUBSCRIBED, bool, uint32_t)(c.user_object, (uint32_t)app);
                int32_t count = CALL(SUBSCRIPTIONS, int32_t, uint32_t *, int32_t, bool)(c.user_object, apps, 65536, true);
                for (int32_t i = 0; !owned && i < count && i < 65536; ++i) owned = apps[i] == app;
                if (owned) {
                    event("owned", 1);
                    CALL(UPDATE_TICKET, bool, uint32_t, bool)(c.user_object, (uint32_t)app, false);
                    result = 38;
                }
            }
            if (owned) {
                uint32_t length = CALL(TICKET_LENGTH, uint32_t, uint32_t)(c.user_object, (uint32_t)app);
                if (length) { ready = true; result = 0; event("ownership-ticket-bytes", length); status("ready\n"); }
            }
        }
        if (!ready && now - begin > 90000) break;
        sleep_ms(ready ? 50 : 20);
    }
    free(apps);
done:
    clear(&auth, sizeof auth);
    event("result", result);
    if (result) {
        char text[32];
        snprintf(text, sizeof text, "stopped %d\n", result);
        status(text);
    }
    if (c.user > 0 && c.pipe > 0) { c.release_user(c.pipe, c.user); c.release_pipe(c.pipe); }
    _exit(result);
}
