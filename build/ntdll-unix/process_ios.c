/* Portions copyright 2026 thebcd69 (BCD): code taken from pull requests willfaust/Madeira#337 to #346 (thebcd69, 2026-10-15) and https://github.com/thebcd69/bcd-games
 * under GPL-3.0-or-later and modified for Madeira in October and November 2026. See THIRD-PARTY-NOTICES.md. */
/*
 * NT process handling
 *
 * Copyright 1996-1998 Marcus Meissner
 * Copyright 2018, 2020 Alexandre Julliard
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with this library; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA 02110-1301, USA
 */

#if 0
#pragma makedep unix
#endif

#include "config.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/socket.h>
#include <sys/time.h>
#ifdef HAVE_SYS_TIMES_H
# include <sys/times.h>
#endif
#include <sys/types.h>
#include <sys/wait.h>
#ifdef HAVE_SYS_SYSCTL_H
# include <sys/sysctl.h>
#endif
#ifdef HAVE_SYS_PARAM_H
# include <sys/param.h>
#endif
#ifdef HAVE_SYS_QUEUE_H
# include <sys/queue.h>
#endif
#ifdef HAVE_SYS_USER_H
# include <sys/user.h>
#endif
#ifdef HAVE_LIBPROCSTAT_H
# include <libprocstat.h>
#endif
#include <unistd.h>
#ifdef HAVE_MACH_MACH_H
# include <mach/mach.h>
#endif

#ifdef WINE_IOS
#include <pthread.h>
#include <setjmp.h>
#include <stdint.h>
#include <sys/stat.h>
#endif

#include "ntstatus.h"
#include "windef.h"
#include "winternl.h"
#include "winioctl.h"
#include "ddk/ntddk.h"
#include "unix_private.h"
#include "ios_wow.h"
#include "wine/condrv.h"
#include "wine/server.h"
#include "wine/debug.h"
#define MADEIRA_REDACT_WINE
#include "../madeira_redact.h"   /* command lines are logged with credential-like values redacted */

WINE_DEFAULT_DEBUG_CHANNEL(process);


static ULONG execute_flags = MEM_EXECUTE_OPTION_DISABLE;

static UINT process_error_mode;
ULONG process_cookie = 0xdeadbeef;

static char **build_argv( const UNICODE_STRING *cmdline, int reserved )
{
    char **argv, *arg, *src, *dst;
    int argc, in_quotes = 0, bcount = 0, len = cmdline->Length / sizeof(WCHAR);

    if (!(src = malloc( len * 3 + 1 ))) return NULL;
    len = ntdll_wcstoumbs( cmdline->Buffer, len, src, len * 3, FALSE );
    src[len++] = 0;

    argc = reserved + 2 + len / 2;
    argv = malloc( argc * sizeof(*argv) + len );
    arg = dst = (char *)(argv + argc);
    argc = reserved;
    while (*src)
    {
        if ((*src == ' ' || *src == '\t') && !in_quotes)
        {
            /* skip the remaining spaces */
            while (*src == ' ' || *src == '\t') src++;
            if (!*src) break;
            /* close the argument and copy it */
            *dst++ = 0;
            argv[argc++] = arg;
            /* start with a new argument */
            arg = dst;
            bcount = 0;
        }
        else if (*src == '\\')
        {
            *dst++ = *src++;
            bcount++;
        }
        else if (*src == '"')
        {
            if ((bcount & 1) == 0)
            {
                /* Preceded by an even number of '\', this is half that
                 * number of '\', plus a '"' which we discard.
                 */
                dst -= bcount / 2;
                src++;
                if (in_quotes && *src == '"') *dst++ = *src++;
                else in_quotes = !in_quotes;
            }
            else
            {
                /* Preceded by an odd number of '\', this is half that
                 * number of '\' followed by a '"'
                 */
                dst -= bcount / 2 + 1;
                *dst++ = *src++;
            }
            bcount = 0;
        }
        else  /* a regular character */
        {
            *dst++ = *src++;
            bcount = 0;
        }
    }
    *dst = 0;
    argv[argc++] = arg;
    argv[argc] = NULL;
    return argv;
}


/***********************************************************************
 *           get_non_pe_file_info
 */
static NTSTATUS get_non_pe_file_info( int fd, struct pe_image_info *info )
{
    union
    {
        struct
        {
            unsigned char magic[4];
            unsigned char class;
            unsigned char data;
            unsigned char version;
            unsigned char ignored1[9];
            unsigned short type;
            unsigned short machine;
            unsigned char ignored2[8];
            unsigned int phoff;
            unsigned char ignored3[12];
            unsigned short phnum;
        } elf;
        struct
        {
            unsigned char magic[4];
            unsigned char class;
            unsigned char data;
            unsigned char ignored1[10];
            unsigned short type;
            unsigned short machine;
            unsigned char ignored2[12];
            unsigned __int64 phoff;
            unsigned char ignored3[16];
            unsigned short phnum;
        } elf64;
        struct
        {
            unsigned int magic;
            unsigned int cputype;
            unsigned int cpusubtype;
            unsigned int filetype;
        } macho;
        IMAGE_DOS_HEADER mz;
    } header;

    off_t pos;

    if (pread( fd, &header, sizeof(header), 0 ) != sizeof(header)) return STATUS_INVALID_IMAGE_NOT_MZ;

    if (!memcmp( header.elf.magic, "\177ELF", 4 ))
    {
        unsigned int type;
        unsigned short phnum;

        if (header.elf.version != 1 /* EV_CURRENT */) return STATUS_INVALID_IMAGE_NOT_MZ;
#ifdef WORDS_BIGENDIAN
        if (header.elf.data != 2 /* ELFDATA2MSB */) return STATUS_INVALID_IMAGE_NOT_MZ;
#else
        if (header.elf.data != 1 /* ELFDATA2LSB */) return STATUS_INVALID_IMAGE_NOT_MZ;
#endif
        switch (header.elf.machine)
        {
        case 3:   info->machine = IMAGE_FILE_MACHINE_I386; break;
        case 40:  info->machine = IMAGE_FILE_MACHINE_ARMNT; break;
        case 62:  info->machine = IMAGE_FILE_MACHINE_AMD64; break;
        case 183: info->machine = IMAGE_FILE_MACHINE_ARM64; break;
        }
        if (header.elf.type != 3 /* ET_DYN */) return STATUS_INVALID_IMAGE_NOT_MZ;
        if (header.elf.class == 2 /* ELFCLASS64 */)
        {
            pos = header.elf64.phoff;
            phnum = header.elf64.phnum;
        }
        else
        {
            pos = header.elf.phoff;
            phnum = header.elf.phnum;
        }
        while (phnum--)
        {
            if (pread( fd, &type, sizeof(type), pos ) != sizeof(type)) return STATUS_INVALID_IMAGE_NOT_MZ;
            if (type == 3 /* PT_INTERP */) return STATUS_INVALID_IMAGE_NOT_MZ;
            pos += (header.elf.class == 2) ? 56 : 32;
        }
        return STATUS_SUCCESS;
    }
    else if (header.macho.magic == 0xfeedface || header.macho.magic == 0xfeedfacf)
    {
        switch (header.macho.cputype)
        {
        case 0x00000007: info->machine = IMAGE_FILE_MACHINE_I386; break;
        case 0x01000007: info->machine = IMAGE_FILE_MACHINE_AMD64; break;
        case 0x0000000c: info->machine = IMAGE_FILE_MACHINE_ARMNT; break;
        case 0x0100000c: info->machine = IMAGE_FILE_MACHINE_ARM64; break;
        }
        if (header.macho.filetype == 8) return STATUS_SUCCESS;
    }
    else if (header.mz.e_magic == IMAGE_DOS_SIGNATURE)
    {
        IMAGE_OS2_HEADER os2;

        if (pread( fd, &os2, sizeof(os2), header.mz.e_lfanew ) != sizeof(os2))
            return STATUS_INVALID_IMAGE_PROTECT;
        if (os2.ne_magic != IMAGE_OS2_SIGNATURE) return STATUS_INVALID_IMAGE_PROTECT;
        if (os2.ne_exetyp != 2) return STATUS_INVALID_IMAGE_NE_FORMAT;
        if (os2.ne_flags & 0x8000 /* NE_FFLAGS_LIBMODULE */) return STATUS_INVALID_IMAGE_FORMAT;
        return STATUS_INVALID_IMAGE_WIN_16;
    }
    return STATUS_INVALID_IMAGE_NOT_MZ;
}


/***********************************************************************
 *           get_pe_file_info
 */
static unsigned int get_pe_file_info( OBJECT_ATTRIBUTES *attr, UNICODE_STRING *nt_name,
                                      char **unix_name, HANDLE *handle, struct pe_image_info *info )
{
    unsigned int status;
    HANDLE mapping;

    *handle = 0;
    memset( info, 0, sizeof(*info) );
    if (!(status = get_nt_and_unix_names( attr, nt_name, unix_name, FILE_OPEN, FALSE )))
    {
        status = open_unix_file( handle, *unix_name, GENERIC_READ | SYNCHRONIZE, attr, 0,
                                 FILE_SHARE_READ | FILE_SHARE_DELETE,
                                 FILE_OPEN, FILE_SYNCHRONOUS_IO_NONALERT, NULL, 0 );
    }
    if (status) goto done;

    if (!(status = NtCreateSection( &mapping, STANDARD_RIGHTS_REQUIRED | SECTION_QUERY |
                                    SECTION_MAP_READ | SECTION_MAP_EXECUTE,
                                    NULL, NULL, PAGE_EXECUTE_READ, SEC_IMAGE, *handle )))
    {
        SERVER_START_REQ( get_mapping_info )
        {
            req->handle = wine_server_obj_handle( mapping );
            req->access = SECTION_QUERY;
            wine_server_set_reply( req, info, sizeof(*info) );
            status = wine_server_call( req );
        }
        SERVER_END_REQ;
        NtClose( mapping );
        if (info->image_charact & IMAGE_FILE_DLL) return STATUS_INVALID_IMAGE_FORMAT;
    }
    else if (status == STATUS_INVALID_IMAGE_NOT_MZ || status == STATUS_INVALID_IMAGE_WIN_16)
    {
        int unix_fd, needs_close;

        if (!server_get_unix_fd( *handle, FILE_READ_DATA, &unix_fd, &needs_close, NULL, NULL ))
        {
            status = get_non_pe_file_info( unix_fd, info );
            if (needs_close) close( unix_fd );
        }
    }

 done:
    if (status && is_prefix_bootstrap && is_system_dir_path( attr->ObjectName, &info->machine ))
    {
        TRACE( "assuming %04x builtin for %s\n", info->machine, debugstr_us(attr->ObjectName));
        return STATUS_SUCCESS;
    }
    return status;
}


/***********************************************************************
 *           get_env_size
 */
static ULONG get_env_size( const RTL_USER_PROCESS_PARAMETERS *params, char **winedebug )
{
    WCHAR *ptr = params->Environment;

    while (*ptr)
    {
        static const WCHAR WINEDEBUG[] = {'W','I','N','E','D','E','B','U','G','=',0};
        if (!*winedebug && !wcsncmp( ptr, WINEDEBUG, ARRAY_SIZE( WINEDEBUG ) - 1 ))
        {
            DWORD len = wcslen(ptr) * 3 + 1;
            if ((*winedebug = malloc( len )))
                ntdll_wcstoumbs( ptr, wcslen(ptr) + 1, *winedebug, len, FALSE );
        }
        ptr += wcslen(ptr) + 1;
    }
    ptr++;
    return (ptr - params->Environment) * sizeof(WCHAR);
}


/***********************************************************************
 *           get_unix_curdir
 */
static int get_unix_curdir( const RTL_USER_PROCESS_PARAMETERS *params )
{
    UNICODE_STRING nt_name, true_nt_name;
    OBJECT_ATTRIBUTES attr;
    NTSTATUS status;
    HANDLE handle;
    int fd = -1;
    char *unix_name;

    if (get_nt_path( params->CurrentDirectory.DosPath.Buffer, &nt_name )) return -1;
    nt_name.Length = wcslen( nt_name.Buffer ) * sizeof(WCHAR);

    InitializeObjectAttributes( &attr, &nt_name, OBJ_CASE_INSENSITIVE, 0, NULL );
    status = get_nt_and_unix_names( &attr, &true_nt_name, &unix_name, FILE_OPEN, FALSE );
    if (status) goto done;
    status = open_unix_file( &handle, unix_name, FILE_TRAVERSE | SYNCHRONIZE, &attr, 0,
                             FILE_SHARE_READ | FILE_SHARE_DELETE,
                             FILE_OPEN, FILE_SYNCHRONOUS_IO_NONALERT, NULL, 0 );
    if (status) goto done;
    wine_server_handle_to_fd( handle, FILE_TRAVERSE, &fd, NULL );
    NtClose( handle );

done:
    free( unix_name );
    free( nt_name.Buffer );
    free( true_nt_name.Buffer );
    return fd;
}


/***********************************************************************
 *           set_stdio_fd
 */
static void set_stdio_fd( int stdin_fd, int stdout_fd )
{
    int fd = -1;

    if (stdin_fd == -1 || stdout_fd == -1)
    {
        fd = open( "/dev/null", O_RDWR );
        if (stdin_fd == -1) stdin_fd = fd;
        if (stdout_fd == -1) stdout_fd = fd;
    }

    if (stdin_fd != 0) dup2( stdin_fd, 0 );
    if (stdout_fd != 1) dup2( stdout_fd, 1 );
    if (fd != -1) close( fd );
}


/***********************************************************************
 *           is_unix_console_handle
 */
static BOOL is_unix_console_handle( HANDLE handle )
{
    return !sync_ioctl( handle, IOCTL_CONDRV_IS_UNIX, NULL, 0, NULL, 0 );
}


/***********************************************************************
 *           spawn_process
 */
#ifdef WINE_IOS
/* Child process thread entry point */
extern void wine_ios_child_main( int argc, char *argv[], int child_fd_socket );

/* Thread-local exit handling (from wine_ios_exit.h) */
extern _Thread_local jmp_buf wine_ios_exit_jmpbuf;
extern _Thread_local volatile int wine_ios_exit_code;
extern _Thread_local pthread_t wine_ios_main_thread;
extern _Thread_local int wine_ios_exit_initialized;

struct ios_child_args {
    int socketfd;
    int unixdir;
    char **argv;
    int argc;
    struct pe_image_info pe_info;
    int slot;   /* ios_child_slots index, -1 = none */
};


/* Pseudo-process children that are still running. A launcher stub that
 * starts the game and exits at once (GTA V Enhanced: PlayGTAV.exe starts
 * GTA5_Enhanced.exe and exits ~1 s later) ended the whole session: the main
 * process's exit stops the wineserver, and the game died loading.
 * WineProcessBridge asks madeira_live_game_children() after the main process
 * exits and keeps the session while such a child runs. Crash reporters and
 * helpers (crs-handler, crashpad, *helper*, *report*) do not count: they live
 * as long as the game and used to end with it. */
#define IOS_CHILD_SLOTS 32
static pthread_mutex_t ios_child_lock = PTHREAD_MUTEX_INITIALIZER;
/* Madeira child-exit: peb = the child's PEB once it registered with the wineserver (ios_child_slot_bind_peb);
 * exited = its process ended (ios_child_slot_exited, from process_exit_wrapper, the chokepoint every exit
 * reaches). A child whose process ended on a thread other than its boot thread never returns from
 * wine_ios_child_main, so ios_child_slot_release below never ran for it and its slot stayed "used" for good:
 * the launcher wait in WineProcessBridge.m then waited for a program that was long dead (an abort_process
 * 0xc0000005 on a worker thread, "still running ... 60 s", and the session never ended). Used only to decide
 * whether anything still runs; the slot itself is released as before. env.MADEIRA_CHILD_EXIT_TRACK=0 counts an
 * ended child as running until its boot thread returns, as before. */
#define IOS_CHILD_PATH 260
static struct { char name[64]; char path[IOS_CHILD_PATH]; double started; int used; void *peb; int exited; double exited_at; int noted; } ios_child_slots[IOS_CHILD_SLOTS];
/* Madeira child-exit: the last processes that ended, with the status each ended with. The slots above are
 * released when a child's boot thread returns (milliseconds after a healthy exit), so the status has to live
 * elsewhere: this ring keeps the last IOS_CHILD_ENDED ends (process_exit_wrapper, through
 * ios_child_slot_note_exit). Read by madeira_child_report, for an app-side game-end watch. */
#define IOS_CHILD_ENDED 64
static struct { char name[64]; char path[IOS_CHILD_PATH]; double started; double ended_at; int status; } ios_child_ended[IOS_CHILD_ENDED];
static unsigned ios_child_ended_count;   /* ends ever noted; the ring holds the last IOS_CHILD_ENDED */
/* spawns that found no free slot: processes this table cannot see (madeira_live_user_processes counts them as running) */
static unsigned ios_child_untracked;
/* the slot of the child whose boot thread this is (set by ios_child_thread_entry) */
static _Thread_local int ios_child_slot_current = -1;

static double ios_child_now(void)
{
    struct timespec ts;
    clock_gettime( CLOCK_MONOTONIC, &ts );
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

/* A child whose process ended and whose boot thread has not released the slot for this long never will (its
 * ExitProcess ran on another thread). A child that ends on its boot thread releases it within milliseconds, so a
 * healthy session sees no change: the slot counts until then, as it always did. */
#define IOS_CHILD_EXIT_SETTLE 2.0
static int ios_child_switch_off( const char *name, int *cache )
{
    if (*cache < 0)
    {
        const char *e = getenv( name );
        *cache = (e && e[0] == '0' && !e[1]) ? 1 : 0;
    }
    return *cache;
}

static int ios_child_slot_gone( int i, double now )
{
    static int off = -1;   /* env.MADEIRA_CHILD_EXIT_TRACK=0: an ended child counts until its boot thread returns */
    if (ios_child_switch_off( "MADEIRA_CHILD_EXIT_TRACK", &off )) return 0;
    return ios_child_slots[i].exited && now - ios_child_slots[i].exited_at >= IOS_CHILD_EXIT_SETTLE;
}

/* Madeira child-helper-names: the bare substring "crash" made a game whose file name begins with "crash" a
 * "crash reporter", so the program-end watch and the launcher-stub wait never saw the game, and the session
 * stayed "running" long after the game died. "handler", "report" and "helper" still match as substrings, as
 * before (the real helpers seen in logs have one of them: crashpad_handler, UnityCrashHandler32/64,
 * crs-handler, steamerrorreporter(64), launcher error handlers and helpers, CrashReportClient). "crash" alone
 * now counts only when a helper word follows it (crashpad, crash_service, crash-sender, crashdump, crashrpt ...)
 * or when it is the whole name (crash.exe, foo_crash.exe): never as the beginning of a program's name. The
 * names are lower case, as ios_child_slot_take stores them. env.MADEIRA_CHILD_HELPER_NAMES=0 brings back the
 * bare "crash" substring. */
static int ios_child_is_helper( const char *name )
{
    static int legacy = -1;
    static const char *const parts[] = { "crs-handler", "crs-video", "handler", "report", "helper" };
    static const char *const after_crash[] = { "pad", "rpt", "send", "dump", "log", "monitor", "service", "submit",
                                               "upload", "client", "server", "collect", "watch", "guard", "daemon",
                                               "catch", "notif", "telemetry", "analy", "diag", "trace", "detect",
                                               "util", "tool", "info", "manage", "process" };
    const char *p;
    unsigned i;
    for (i = 0; i < ARRAY_SIZE(parts); i++) if (strstr( name, parts[i] )) return 1;
    if (ios_child_switch_off( "MADEIRA_CHILD_HELPER_NAMES", &legacy )) return strstr( name, "crash" ) != NULL;
    for (p = name; (p = strstr( p, "crash" )); p += 5)
    {
        const char *q = p + 5;
        if (*q == '.' || !*q) { if (p == name || p[-1] == '_' || p[-1] == '-' || p[-1] == ' ') return 1; continue; }
        if (*q == '_' || *q == '-' || *q == ' ') q++;
        for (i = 0; i < ARRAY_SIZE(after_crash); i++)
            if (!strncmp( q, after_crash[i], strlen( after_crash[i] ))) return 1;
    }
    return 0;
}

/* The image path as the process was spawned (a Windows path), printable ASCII only, cut to IOS_CHILD_PATH - 1. Never logged:
 * an app-side game-end watch reads it (madeira_child_report) to tell where a program lives. */
static void ios_child_path_text( char *out, const UNICODE_STRING *image )
{
    unsigned i, len = image->Length / sizeof(WCHAR), n = 0;

    for (i = 0; i < len && n < IOS_CHILD_PATH - 1; i++)
    {
        WCHAR c = image->Buffer[i];
        out[n++] = (c >= 32 && c < 127 && c != '\t') ? (char)c : '?';
    }
    out[n] = 0;
}

static int ios_child_slot_take( const UNICODE_STRING *image )
{
    char name[64];
    unsigned i, n = 0, start = 0, len = image->Length / sizeof(WCHAR);
    int slot = -1;

    for (i = 0; i < len; i++) if (image->Buffer[i] == '\\' || image->Buffer[i] == '/') start = i + 1;
    for (i = start; i < len && n < sizeof(name) - 1; i++)
    {
        WCHAR c = image->Buffer[i];
        name[n++] = (c >= 'A' && c <= 'Z') ? c + 32 : (c >= 32 && c < 127) ? c : '?';
    }
    if (!n) name[n++] = '?';
    name[n] = 0;
    pthread_mutex_lock( &ios_child_lock );
    for (i = 0; i < IOS_CHILD_SLOTS; i++)
    {
        if (ios_child_slots[i].used) continue;
        ios_child_slots[i].used = 1;
        ios_child_slots[i].started = ios_child_now();
        ios_child_slots[i].noted = 0;
        memcpy( ios_child_slots[i].name, name, n + 1 );
        ios_child_path_text( ios_child_slots[i].path, image );
        slot = i;
        break;
    }
    if (slot < 0) ios_child_untracked++;
    pthread_mutex_unlock( &ios_child_lock );
    return slot;
}

static void ios_child_slot_release( int slot )
{
    if (slot < 0 || slot >= IOS_CHILD_SLOTS) return;
    pthread_mutex_lock( &ios_child_lock );
    ios_child_slots[slot].used = 0;
    ios_child_slots[slot].peb = NULL;
    ios_child_slots[slot].exited = 0;
    ios_child_slots[slot].exited_at = 0;
    ios_child_slots[slot].noted = 0;
    pthread_mutex_unlock( &ios_child_lock );
}

/* The child whose boot thread this is has registered its PEB with the wineserver (server_init_process_child). */
void ios_child_slot_bind_peb( void *peb )
{
    int slot = ios_child_slot_current;
    if (slot < 0 || slot >= IOS_CHILD_SLOTS || !peb) return;
    pthread_mutex_lock( &ios_child_lock );
    if (ios_child_slots[slot].used) { ios_child_slots[slot].peb = peb; ios_child_slots[slot].exited = 0; ios_child_slots[slot].exited_at = 0; }
    pthread_mutex_unlock( &ios_child_lock );
}

/* The Windows image path of the child whose boot thread this is, NULL for a child without a slot. The slot is this
 * thread's until its boot thread returns, so no lock. Read by virtual_ios.c: a guest-window placeholder held for the
 * game's folder (MADEIRA_WOW_HOLD_FOR) goes only to a program from that folder. */
const char *ios_child_image_path( void )
{
    int slot = ios_child_slot_current;
    if (slot < 0 || slot >= IOS_CHILD_SLOTS || !ios_child_slots[slot].used) return NULL;
    return ios_child_slots[slot].path;
}

/* The child process with this PEB ended (process_exit_wrapper). Marks the slot that holds it, whichever thread
 * ended it; the slot itself is released when the child's boot thread returns, if it ever does. */
void ios_child_slot_exited( void *peb )
{
    unsigned i;
    double now = ios_child_now();
    if (!peb) return;
    pthread_mutex_lock( &ios_child_lock );
    for (i = 0; i < IOS_CHILD_SLOTS; i++)
        if (ios_child_slots[i].used && !ios_child_slots[i].exited && ios_child_slots[i].peb == peb)
        {
            ios_child_slots[i].exited = 1;
            ios_child_slots[i].exited_at = now;
        }
    pthread_mutex_unlock( &ios_child_lock );
}

/* Madeira storm-end: the file name (lower case) of the child process with this PEB, for the one log line that says which Windows
 * process the redelivery storm guard ended (server_ios.c, ios_end_child_process_async). 1 and the name in `out`, or 0 (the table has no such process: out is "?"). Never the path. */
int ios_child_slot_name( void *peb, char *out, size_t len )
{
    unsigned i;
    int found = 0;

    if (!out || !len) return 0;
    out[0] = '?'; if (len > 1) out[1] = 0;
    if (!peb) return 0;
    pthread_mutex_lock( &ios_child_lock );
    for (i = 0; i < IOS_CHILD_SLOTS && !found; i++)
        if (ios_child_slots[i].used && ios_child_slots[i].peb == peb)
        {
            size_t n = strlen( ios_child_slots[i].name );

            if (n > len - 1) n = len - 1;
            memcpy( out, ios_child_slots[i].name, n );
            out[n] = 0;
            found = 1;
        }
    pthread_mutex_unlock( &ios_child_lock );
    return found;
}

/* Madeira child-exit: the child process with this PEB ended with this status (process_exit_wrapper, any thread,
 * right after ios_child_slot_exited). Kept in the ring of ended processes with the slot's file name, image path, start
 * and end time. Once per slot: a second call for the same process is ignored. No allocation, no logging. Returns 1 when
 * the status was noted, 0 when no slot holds this PEB (the caller says so for a crash status: the watch would miss it). */
int ios_child_slot_note_exit( void *peb, int status )
{
    unsigned i;
    int noted = 0;
    double now = ios_child_now();
    char trace_name[64] = "";
    double trace_life = 0;
    if (!peb) return 0;
    pthread_mutex_lock( &ios_child_lock );
    for (i = 0; i < IOS_CHILD_SLOTS; i++)
        if (ios_child_slots[i].used && !ios_child_slots[i].noted && ios_child_slots[i].peb == peb)
        {
            unsigned at = ios_child_ended_count++ % IOS_CHILD_ENDED;
            memcpy( ios_child_ended[at].name, ios_child_slots[i].name, sizeof(ios_child_ended[at].name) );
            memcpy( ios_child_ended[at].path, ios_child_slots[i].path, sizeof(ios_child_ended[at].path) );
            ios_child_ended[at].started = ios_child_slots[i].started;
            ios_child_ended[at].ended_at = now;
            ios_child_ended[at].status = status;
            ios_child_slots[i].noted = 1;
            noted = 1;
            memcpy( trace_name, ios_child_ended[at].name, sizeof(trace_name) );
            trace_life = now - ios_child_slots[i].started;
            break;
        }
    pthread_mutex_unlock( &ios_child_lock );
    /* Madeira (log only, launcher-restart-trace): one line per ended child, with the seconds it lived. A launcher
     * that ends 0 after ~3 s and is started again (Fallout NV, 23-39 times a run) shows as a repeating pattern. */
    if (noted) ERR("[child-end] %s status=0x%x lived=%.2fs\n", trace_name, (unsigned)status, trace_life);
    return noted;
}

/* Children still running that are not helpers, started at most max_age
 * seconds ago (max_age < 0: any age); their names go to buf. Called by
 * WineProcessBridge.m (same binary). */
int madeira_live_game_children( char *buf, int len, double max_age )
{
    double now = ios_child_now();
    int count = 0, used = 0;
    unsigned i;

    if (buf && len > 0) buf[0] = 0;
    pthread_mutex_lock( &ios_child_lock );
    for (i = 0; i < IOS_CHILD_SLOTS; i++)
    {
        if (!ios_child_slots[i].used || ios_child_slot_gone( i, now ) || ios_child_is_helper( ios_child_slots[i].name )) continue;
        if (max_age >= 0 && now - ios_child_slots[i].started > max_age) continue;
        count++;
        if (buf && len - used > 1)
            used += snprintf( buf + used, len - used, "%s%s", used ? " " : "", ios_child_slots[i].name );
        if (used >= len) used = len - 1;
    }
    pthread_mutex_unlock( &ios_child_lock );
    return count;
}

/* Madeira child-exit: Wine's own processes (and the Dock host). They start with the desktop or the first
 * program and end with the session; a program that has ended (WineProcessBridge.m "Session end") is not kept
 * alive by them. Wine's own names, not any game's. */
static int ios_child_is_system( const char *name )
{
    static const char *const names[] = { "explorer.exe", "services.exe", "winedevice.exe", "conhost.exe",
                                         "plugplay.exe", "rpcss.exe", "svchost.exe", "dockhost.exe" };
    unsigned i;
    for (i = 0; i < ARRAY_SIZE(names); i++) if (!strcmp( name, names[i] )) return 1;
    return 0;
}

/* How many processes the program started still run, besides Wine's own and the helpers (any age); their file
 * names go to buf. A child the table could not track counts as running: with an unknown tree the library never
 * ends a session by itself. For an app-side program-end watch (same binary, through the bridging header, as
 * madeira_live_game_children is for WineProcessBridge.m); nothing in this tree calls it yet. */
int madeira_live_user_processes( char *buf, int len )
{
    double now = ios_child_now();
    int count = 0, used = 0;
    unsigned i;

    if (buf && len > 0) buf[0] = 0;
    pthread_mutex_lock( &ios_child_lock );
    for (i = 0; i < IOS_CHILD_SLOTS; i++)
    {
        if (!ios_child_slots[i].used || ios_child_slot_gone( i, now )) continue;
        if (ios_child_is_helper( ios_child_slots[i].name ) || ios_child_is_system( ios_child_slots[i].name )) continue;
        count++;
        if (buf && len - used > 1)
            used += snprintf( buf + used, len - used, "%s%s", used ? " " : "", ios_child_slots[i].name );
        if (used >= len) used = len - 1;
    }
    if (ios_child_untracked)
    {
        count += (int)ios_child_untracked;
        if (buf && len - used > 1)
            used += snprintf( buf + used, len - used, "%s(%u untracked)", used ? " " : "", ios_child_untracked );
        if (used >= len) used = len - 1;
    }
    pthread_mutex_unlock( &ios_child_lock );
    return count;
}

/* Madeira child-exit: a text snapshot of this table for an app-side game-end watch of a Dock session (nothing
 * in this tree calls it yet): one line per process, fields separated by tabs, the image path last.
 *   R <helper> <seconds since start> <path>                              still runs
 *   E <helper> <status in hex> <seconds since the end> <seconds it lived> <path>   ended (the last IOS_CHILD_ENDED ends)
 *   U <count>                                                            spawns this table could not track
 *   T                                                                    the text was cut: the snapshot is incomplete
 * <helper> is 1 for a crash reporter or helper by the file-name rule above; where a program lives is judged by the
 * library from its path. Returns the number of process lines. Paths go nowhere else (no log line carries them). */
/* respawn-guard (fix respawn-guard): a program that keeps starting a new copy of
 * itself that dies at once (Fallout: New Vegas with FalloutNV.exe in the launcher's place:
 * 32 copies of FalloutNVLauncher.exe, each living 1.05-4.80 s, status 0, until a copy died
 * out of memory; GET-HELP-LOGS-137). A spawn is refused (STATUS_ACCESS_DENIED, as a failed
 * CreateProcess; logged once) only when all of these hold:
 *  - its image is the spawning process's own image (a self-respawn);
 *  - its command line has no "--type=" (Chromium/CEF helpers: Battle.net.exe starts 6 copies
 *    of itself with --type= in one session, bnettest16 log 41384ecd);
 *  - its image is not under C:\windows\ (cmd.exe, start.exe, conhost.exe and the other
 *    system programs Wine and launchers start again and again);
 *  - its file name does not start with "busybox" (ml-erE037: a busybox shell script);
 *  - at least IOS_RESPAWN_FAST copies of that image already ENDED inside the last
 *    IOS_RESPAWN_WINDOW seconds, each after living less than IOS_RESPAWN_SHORT seconds
 *    (the ended ring, ios_child_slot_note_exit). Long-lived helpers never count.
 * The app only tells the player after the session (madeira_respawn_guard_image); nothing
 * else changes. env.MADEIRA_RESPAWN_GUARD = 0: no check (old behaviour). */
#define IOS_RESPAWN_FAST   3
#define IOS_RESPAWN_SHORT  6.0
#define IOS_RESPAWN_WINDOW 60.0
static pthread_mutex_t ios_respawn_lock = PTHREAD_MUTEX_INITIALIZER;
static char ios_respawn_tripped[IOS_CHILD_PATH];
static int ios_respawn_logged;

/* "\??\" and "\\?\" prefixes skipped. */
static const char *ios_respawn_path_body( const char *p )
{
    if ((p[0] == '\\') && (p[1] == '?' || p[1] == '\\') && p[2] == '?' && p[3] == '\\') return p + 4;
    return p;
}

/* A system program: the path starts with C:\windows\ (any case, / or \, prefixes ignored). */
static int ios_respawn_is_system( const char *p )
{
    static const char want[] = "c:\\windows\\";
    unsigned k;
    p = ios_respawn_path_body( p );
    for (k = 0; k < sizeof(want) - 1; k++)
    {
        char c = p[k];
        if (c >= 'A' && c <= 'Z') c += 32;
        if (c == '/') c = '\\';
        if (c != want[k]) return 0;
    }
    return 1;
}

/* Same Windows path, ASCII case folded, / = \, prefixes ignored. */
static int ios_respawn_same_path( const char *a, const char *b )
{
    a = ios_respawn_path_body( a ); b = ios_respawn_path_body( b );
    if (!*a) return 0;
    for (;; a++, b++)
    {
        char c = *a, d = *b;
        if (c >= 'A' && c <= 'Z') c += 32;
        if (d >= 'A' && d <= 'Z') d += 32;
        if (c == '/') c = '\\';
        if (d == '/') d = '\\';
        if (c != d) return 0;
        if (!c) return 1;
    }
}

/* ml-erE037: a busybox multi-call program (busybox64.exe, busybox.exe ...). busybox-w32 cannot fork, so a shell
 * script it runs starts every command as a new short-lived copy of the same exe; tModLoader's start script
 * (LaunchUtils\busybox64.exe) looked exactly like a crash loop and was stopped ("tModLoader kept restarting
 * itself (busybox64.exe)"). env.MADEIRA_RESPAWN_BUSYBOX = 0: such copies count again (old behaviour). */
static int ios_respawn_is_busybox( const char *p )
{
    static int skip = -1;
    static const char want[] = "busybox";
    const char *base = p, *e;
    unsigned k;

    if (skip < 0)
    {
        e = getenv( "MADEIRA_RESPAWN_BUSYBOX" );
        skip = (e && e[0] == '0' && !e[1]) ? 0 : 1;
    }
    if (!skip) return 0;
    for (; *p; p++) if (*p == '\\' || *p == '/') base = p + 1;
    for (k = 0; k < sizeof(want) - 1; k++)
    {
        char c = base[k];
        if (c >= 'A' && c <= 'Z') c += 32;
        if (c != want[k]) return 0;
    }
    return 1;
}

static int ios_respawn_has_type_arg( const UNICODE_STRING *cmdline )
{
    static const char want[] = "--type=";
    unsigned i, k, len = cmdline && cmdline->Buffer ? cmdline->Length / sizeof(WCHAR) : 0;

    for (i = 0; i + sizeof(want) - 1 <= len; i++)
    {
        for (k = 0; k < sizeof(want) - 1 && cmdline->Buffer[i + k] == (WCHAR)want[k]; k++) ;
        if (k == sizeof(want) - 1) return 1;
    }
    return 0;
}

static int ios_respawn_guard_stop( const UNICODE_STRING *image, const UNICODE_STRING *cmdline )
{
    const char *e = getenv( "MADEIRA_RESPAWN_GUARD" );
    const RTL_USER_PROCESS_PARAMETERS *self = NtCurrentTeb()->Peb ? NtCurrentTeb()->Peb->ProcessParameters : NULL;
    char path[IOS_CHILD_PATH], own[IOS_CHILD_PATH];
    double now;
    unsigned i, first;
    int fast = 0, log = 0;

    if (e && e[0] == '0' && !e[1]) return 0;
    if (!image || !image->Length || !self || !self->ImagePathName.Length) return 0;
    ios_child_path_text( path, image );
    ios_child_path_text( own, &self->ImagePathName );
    if (!ios_respawn_same_path( path, own )) return 0;
    if (ios_respawn_is_system( path )) return 0;
    if (ios_respawn_is_busybox( path )) return 0;   /* ml-erE037 */
    if (ios_respawn_has_type_arg( cmdline )) return 0;
    now = ios_child_now();
    pthread_mutex_lock( &ios_child_lock );
    first = ios_child_ended_count > IOS_CHILD_ENDED ? ios_child_ended_count - IOS_CHILD_ENDED : 0;
    for (i = first; i < ios_child_ended_count; i++)
    {
        unsigned at = i % IOS_CHILD_ENDED;
        if (now - ios_child_ended[at].ended_at > IOS_RESPAWN_WINDOW) continue;
        if (ios_child_ended[at].ended_at - ios_child_ended[at].started >= IOS_RESPAWN_SHORT) continue;
        if (ios_respawn_same_path( ios_child_ended[at].path, path )) fast++;
    }
    pthread_mutex_unlock( &ios_child_lock );
    if (fast < IOS_RESPAWN_FAST) return 0;
    pthread_mutex_lock( &ios_respawn_lock );
    memcpy( ios_respawn_tripped, path, sizeof(path) );
    if (!ios_respawn_logged) log = ios_respawn_logged = 1;
    pthread_mutex_unlock( &ios_respawn_lock );
    if (log) ERR( "[respawn-guard] image=%s stopped: %d copies of it ended within %.0f s of starting in the last %.0f s "
                  "(MADEIRA_RESPAWN_GUARD=0 turns this off)\n", path, fast, IOS_RESPAWN_SHORT, IOS_RESPAWN_WINDOW );
    return 1;
}

/* The image the guard stopped this session, "" when none. Read by the app at the session's end. */
int madeira_respawn_guard_image( char *buf, int len )
{
    int n;
    if (!buf || len <= 0) return 0;
    pthread_mutex_lock( &ios_respawn_lock );
    n = snprintf( buf, len, "%s", ios_respawn_tripped );
    pthread_mutex_unlock( &ios_respawn_lock );
    return n < 0 ? 0 : (n < len ? n : len - 1);
}

/* A new session starts with nothing counted (the app calls it as a game starts). */
void madeira_respawn_guard_reset( void )
{
    pthread_mutex_lock( &ios_respawn_lock );
    ios_respawn_tripped[0] = 0;
    ios_respawn_logged = 0;
    pthread_mutex_unlock( &ios_respawn_lock );
}

int madeira_child_report( char *buf, int len )
{
    double now = ios_child_now();
    int used = 0, lines = 0, cut = 0;
    unsigned i, first;

    if (!buf || len < 8) return 0;
    buf[0] = 0;
    pthread_mutex_lock( &ios_child_lock );
    for (i = 0; i < IOS_CHILD_SLOTS && !cut; i++)
    {
        int room = len - used - 4, n;   /* 4 bytes stay free for the cut mark */
        if (!ios_child_slots[i].used || ios_child_slots[i].exited) continue;   /* an ended one is in the ring */
        n = room > 0 ? snprintf( buf + used, room, "R\t%d\t%.1f\t%s\n", ios_child_is_helper( ios_child_slots[i].name ),
                                 now - ios_child_slots[i].started, ios_child_slots[i].path ) : -1;
        if (n < 0 || n >= room) { cut = 1; break; }
        used += n; lines++;
    }
    first = ios_child_ended_count > IOS_CHILD_ENDED ? ios_child_ended_count - IOS_CHILD_ENDED : 0;
    for (i = first; i < ios_child_ended_count && !cut; i++)
    {
        int room = len - used - 4, n;
        unsigned at = i % IOS_CHILD_ENDED;
        n = room > 0 ? snprintf( buf + used, room, "E\t%d\t%x\t%.1f\t%.1f\t%s\n", ios_child_is_helper( ios_child_ended[at].name ),
                                 (unsigned)ios_child_ended[at].status, now - ios_child_ended[at].ended_at,
                                 ios_child_ended[at].ended_at - ios_child_ended[at].started, ios_child_ended[at].path ) : -1;
        if (n < 0 || n >= room) { cut = 1; break; }
        used += n; lines++;
    }
    if (ios_child_untracked && !cut)
    {
        int room = len - used - 4, n = room > 0 ? snprintf( buf + used, room, "U\t%u\n", ios_child_untracked ) : -1;
        if (n < 0 || n >= room) cut = 1; else used += n;
    }
    if (cut) { memcpy( buf + used, "T\n", 3 ); used += 2; }
    buf[used] = 0;
    pthread_mutex_unlock( &ios_child_lock );
    return lines;
}

/* the machine of the child's main image, published to
 * wine_ios_child_main so it can reserve the child's [B, B+4G) guest window
 * BEFORE allocating the child's TEB/PEB pair — those must live in the window
 * (guest code reads TEB32->Self / TEB32->Peb as 32-bit guest addresses), and
 * unix_init_startup_info, which is where the machine would otherwise first be
 * known, runs long after the TEB exists.  The parent already has the image
 * info in struct ios_child_args. */
_Thread_local WORD ios_child_main_machine;

/* Where this child currently is in wine_ios_child_main (which updates it).  A
 * child that dies during bring-up used to leave no trace at all beyond a couple
 * of dprintf lines, so a failed CreateProcess from the desktop looked like
 * nothing happening; the thread entry below names the stage in one ERR. */
_Thread_local const char *ios_child_boot_stage = "not started";

/* ml-erE041: env.MADEIRA_CHILD_FAIL_EXIT, read once. "0": a child whose boot fails after it
 * registered with the server keeps its socket open, as before. Unset or anything else: on. */
static int ios_child_fail_exit_on( void )
{
    static int on = -1;
    if (on < 0)
    {
        const char *e = getenv( "MADEIRA_CHILD_FAIL_EXIT" );
        on = !(e && !strcmp( e, "0" ));
    }
    return on;
}

static void *ios_child_thread_entry( void *arg )
{
    struct ios_child_args *args = arg;

    /* An IL-only .NET image without 32BITREQUIRED runs as a native process: the
     * server and exec_wineloader both promote it, so it must not get a guest
     * window either.  With one, the process is 64-bit to everyone but lives in
     * 32-bit furniture, and wow64.dll faults on the PEB32 nobody built. */
    ios_child_main_machine = (args->pe_info.image_flags & IMAGE_FLAGS_ComPlusNativeReady)
                             ? native_machine : args->pe_info.machine;

    /* Use dprintf for early logging — ERR requires TEB which isn't set up yet */
    dprintf(STDERR_FILENO, "[Wine child thread] ENTRY: fd=%d, argc=%d, exe=%s\n",
            args->socketfd, args->argc, args->argc > 1 ? args->argv[1] : "(none)");

    /* Set up exit handling for this child thread */
    wine_ios_main_thread = pthread_self();
    wine_ios_exit_initialized = 1;
    ios_child_slot_current = args->slot;   /* child-exit: server_init_process_child binds the PEB to it */

    if (setjmp(wine_ios_exit_jmpbuf) == 0) {
        /* Change working directory if requested */
        if (args->unixdir != -1) {
            fchdir( args->unixdir );
            close( args->unixdir );
        }

        dprintf(STDERR_FILENO, "[Wine child thread] calling wine_ios_child_main...\n");
        wine_ios_child_main( args->argc, args->argv, args->socketfd );
        /* Should not return */
        dprintf(STDERR_FILENO, "[Wine child thread] wine_ios_child_main returned unexpectedly!\n");
        /* madeira-bcd [child-boot-fail]: a child that failed before
         * server_init_process_child never used its server socket, so the
         * wineserver still holds a process that will never start and a
         * parent waiting on it (WaitForSingleObject on the process handle,
         * WiX's vc_redist waiting for its clean-room copy) hangs forever.
         * Closing the socket makes the server see the process die, as a
         * failed exec does in upstream Wine. */
        {
            static const char *const pre_server[] = { "entry", "guest-window-reserve", "virtual_alloc_teb",
                                                      "windowed-peb-alloc", "peb-mmap", "window-bind" };
            const char *stage = ios_child_boot_stage;
            unsigned int i;

            for (i = 0; stage && i < sizeof(pre_server) / sizeof(pre_server[0]); i++)
            {
                if (strcmp( stage, pre_server[i] )) continue;
                dprintf(STDERR_FILENO, "[child-boot-fail] boot failed at '%s' before the server knew the "
                        "process: closing its server socket so waiters see it exit\n", stage);
                close( args->socketfd );
                args->socketfd = -1;
                break;
            }
        }
        /* ml-erE041: the list above has only the stages before the server knew the
         * process. A failure after server_init_process_child (unix_init_startup_info,
         * init_thread_stack, load_wow64_ntdll, load_apiset, load_child_ec_ntdll) left the
         * socket open, so the parent's NtCreateUserProcess polled its 50 ms loop forever.
         * Such a child now ends as an exit does (process_exit_wrapper: socket closed, slot,
         * pool and window released), which longjmps back to the setjmp above.
         * virtual_alloc_thread_data is also before the server and is missing from the list:
         * its socket is closed here. env.MADEIRA_CHILD_FAIL_EXIT = 0: the old behaviour. */
        if (args->socketfd != -1 && ios_child_fail_exit_on())
        {
            extern void ios_unix_fatal_exit( int status, const char *why ) __attribute__((noreturn));
            const char *stage = ios_child_boot_stage ? ios_child_boot_stage : "?";

            if (!strcmp( stage, "virtual_alloc_thread_data" ))
            {
                dprintf(STDERR_FILENO, "[child-boot-fail] ml-erE041 boot failed at '%s' before the server "
                        "knew the process: closing its server socket so waiters see it exit\n", stage);
                close( args->socketfd );
                args->socketfd = -1;
            }
            else
            {
                dprintf(STDERR_FILENO, "[child-boot-fail] ml-erE041 boot failed at '%s' after the server knew "
                        "the process: ending it as an exit so its parent's CreateProcess returns\n", stage);
                ios_unix_fatal_exit( (int)0xC0000142 /* STATUS_DLL_INIT_FAILED */, "child boot failed" );
            }
        }
    } else {
        dprintf(STDERR_FILENO, "[Wine child thread] child exited with code %d\n", wine_ios_exit_code);
    }
    {   /* ml1213: never leave the child-boot lock held by a dead boot */
        extern void ios_child_boot_unlock( void );
        ios_child_boot_unlock();
    }

    dprintf(STDERR_FILENO, "[Wine child thread] thread exiting cleanly\n");
    /* the pseudo-process is over — give its guest window
     * back so the next 32-bit pseudo-process can adopt the slot (a launcher
     * starting the real program is the normal shape of a 32-bit title).  Must
     * run while this thread still resolves to that process (before the TEB TLS
     * slot is cleared below).
     *
     * The ORDINARY exit already did this from process_exit_wrapper, keyed by
     * the dying PEB; this call is the FALLBACK for a child that never got far
     * enough to bind its window to a PEB — a boot failure, where the only way
     * back to the slot is the owner-thread match in ios_wow_slot_current().
     * It is a no-op once the window has been released. */
    ios_wow_window_release_current();
    ios_child_slot_release( args->slot );
    free( args->argv );
    free( args );

    /* Drop our TEB reference before the implicit pthread_exit. This used to
     * zero raw slot 275, which we squatted without owning: its real owner is
     * a foreign Apple key whose ObjC destructor would have run on our TEB and
     * crashed in objc_release (S0 bugs 3+7). We now only publish through our
     * own key, whose destructor is NULL, so clearing it is all that is left. */
    {
        extern pthread_key_t ios_teb_tls_key;
        pthread_setspecific( ios_teb_tls_key, NULL );
    }
    return NULL;
}
#endif

static NTSTATUS spawn_process( const RTL_USER_PROCESS_PARAMETERS *params, int socketfd,
                               int unixdir, char *winedebug, const struct pe_image_info *pe_info )
{
#ifdef WINE_IOS
    /* iOS: create a thread instead of fork+exec */
    char **argv;
    struct ios_child_args *args;
    pthread_t child_thread;
    int ret, argc;

    argv = build_argv( &params->CommandLine, 2 );
    if (!argv) return STATUS_NO_MEMORY;

    /* argv[0] and argv[1] are reserved for preloader/loader — set them */
    argv[0] = (char *)"wine";
    argv[1] = (char *)"wine";

    /* Count argc */
    for (argc = 0; argv[argc]; argc++);

    args = calloc( 1, sizeof(*args) );
    if (!args) { free( argv ); return STATUS_NO_MEMORY; }

    /* dup the socketfd — parent will close the original after we return */
    args->socketfd = dup( socketfd );
    /* dup the unixdir — parent will also close the original (iOS shares fd table) */
    args->unixdir = (unixdir != -1) ? dup( unixdir ) : -1;
    args->argv = argv;
    args->argc = argc;
    args->pe_info = *pe_info;
    args->slot = ios_child_slot_take( &params->ImagePathName );

    /* Madeira: the child is a thread in THIS process, so putenv() would put the
     * caller's malloc'd winedebug string itself into the app's shared environment,
     * and create_process frees it as soon as we return: every later getenv() in
     * the app (ImageIO, libxml2, ...) would then walk freed memory.  setenv()
     * copies.  (Upstream does putenv in the forked child just before exec, where
     * that is fine.) */
    if (winedebug)
    {
        const char *val = strchr( winedebug, '=' );
        if (val) setenv( "WINEDEBUG", val + 1, 1 );
    }

    /* Madeira (log only): the Windows current directory the child is given. A game that looks up its data
     * relative to the current directory ended on its own "Asset could not be found" box, and no line of any
     * log said what directory a Steam-launched child has; this one does. */
    ERR("spawn_process: creating child thread for %s (fd=%d, unixdir=%d, dup_unixdir=%d) cwd=%s\n",
        madeira_debugstr_cmdline_us(&params->CommandLine), socketfd, unixdir, args->unixdir,
        debugstr_us(&params->CurrentDirectory.DosPath));

    ret = pthread_create( &child_thread, NULL, ios_child_thread_entry, args );
    if (ret) {
        ERR("spawn_process: pthread_create failed: %d\n", ret);
        ios_child_slot_release( args->slot );
        free( argv );
        free( args );
        return STATUS_NO_MEMORY;
    }
    pthread_detach( child_thread );

    return STATUS_SUCCESS;
#else
    NTSTATUS status = STATUS_SUCCESS;
    int stdin_fd = -1, stdout_fd = -1;
    pid_t pid;
    char **argv;

    if (wine_server_handle_to_fd( params->hStdInput, FILE_READ_DATA, &stdin_fd, NULL ) &&
        isatty(0) && is_unix_console_handle( params->hStdInput ))
        stdin_fd = 0;

    if (wine_server_handle_to_fd( params->hStdOutput, FILE_WRITE_DATA, &stdout_fd, NULL ) &&
        isatty(1) && is_unix_console_handle( params->hStdOutput ))
        stdout_fd = 1;

    if (!(pid = fork()))  /* child */
    {
        if (!(pid = fork()))  /* grandchild */
        {
            if ((peb && peb->ProcessParameters &&
                 params->ProcessGroupId != peb->ProcessParameters->ProcessGroupId) ||
                params->ConsoleHandle == CONSOLE_HANDLE_ALLOC ||
                params->ConsoleHandle == CONSOLE_HANDLE_ALLOC_NO_WINDOW ||
                params->ConsoleHandle == NULL)
            {
                setsid();
                set_stdio_fd( -1, -1 );  /* close stdin and stdout */
            }
            else set_stdio_fd( stdin_fd, stdout_fd );

            if (stdin_fd != -1 && stdin_fd != 0) close( stdin_fd );
            if (stdout_fd != -1 && stdout_fd != 1) close( stdout_fd );

            if (winedebug) putenv( winedebug );
            if (unixdir != -1)
            {
                fchdir( unixdir );
                close( unixdir );
            }
            argv = build_argv( &params->CommandLine, 2 );

            exec_wineloader( argv, socketfd, pe_info );
            _exit(1);
        }

        _exit(pid == -1);
    }

    if (pid != -1)
    {
        /* reap child */
        pid_t wret;
        do {
            wret = waitpid(pid, NULL, 0);
        } while (wret < 0 && errno == EINTR);
    }
    else status = STATUS_NO_MEMORY;

    if (stdin_fd != -1 && stdin_fd != 0) close( stdin_fd );
    if (stdout_fd != -1 && stdout_fd != 1) close( stdout_fd );
    return status;
#endif
}


/***********************************************************************
 *           __wine_unix_spawnvp
 */
NTSTATUS WINAPI __wine_unix_spawnvp( char * const argv[], int wait )
{
#ifdef WINE_IOS
    /* No fork/exec on iOS */
    return STATUS_NOT_SUPPORTED;
#else
    pid_t pid, wret;
    int fd[2], status, err;

#ifdef HAVE_PIPE2
    if (pipe2( fd, O_CLOEXEC ) == -1)
#endif
    {
        if (pipe(fd) == -1) return STATUS_TOO_MANY_OPENED_FILES;
        fcntl( fd[0], F_SETFD, FD_CLOEXEC );
        fcntl( fd[1], F_SETFD, FD_CLOEXEC );
    }

    if (!(pid = fork()))
    {
        /* in child */
        close( fd[0] );
        signal( SIGPIPE, SIG_DFL );
        if (!wait)
        {
            if (!(pid = fork())) execvp( argv[0], argv ); /* in grandchild */
            if (pid > 0) _exit(0); /* exit child if fork succeeded */
        }
        else execvp( argv[0], argv );

        err = errno_to_status( errno );
        write( fd[1], &err, sizeof(err) );
        _exit(1);
    }
    close( fd[1] );

    if (pid != -1)
    {
        while (pid != (wret = waitpid( pid, &status, 0 )))
            if (wret == -1 && errno != EINTR) break;

        if (read( fd[0], &err, sizeof(err) ) <= 0)  /* if we read something, exec or second fork failed */
        {
            if (pid == wret && WIFEXITED(status)) err = WEXITSTATUS(status);
            else err = 255;  /* abnormal exit with an abort or an interrupt */
        }
    }
    else err = errno_to_status( errno );

    close( fd[0] );
    return err;
#endif
}


/***********************************************************************
 *           unixcall_wine_spawnvp
 */
NTSTATUS unixcall_wine_spawnvp( void *args )
{
    struct wine_spawnvp_params *params = args;

    return __wine_unix_spawnvp( params->argv, params->wait );
}


#ifdef _WIN64
/***********************************************************************
 *		wow64_wine_spawnvp
 */
NTSTATUS wow64_wine_spawnvp( void *args )
{
    struct
    {
        ULONG argv;
        int   wait;
    } const *params32 = args;

    /* the argv ARRAY is an embedded guest pointer, and so
     * is every string in it — both need +B (the outer args block is the only
     * pointer the WoW64 module converts). */
    ULONG *argv32 = ios_wow_host_ptr( params32->argv );
    unsigned int i, count = 0;
    char **argv;
    NTSTATUS ret;

    if (!argv32) return STATUS_INVALID_PARAMETER;
    while (argv32[count]) count++;
    argv = malloc( (count + 1) * sizeof(*argv) );
    if (!argv) return STATUS_NO_MEMORY;
    for (i = 0; i < count; i++) argv[i] = ios_wow_host_ptr( argv32[i] );
    argv[count] = NULL;
    ret = __wine_unix_spawnvp( argv, params32->wait );
    free( argv );
    return ret;
}
#endif

/***********************************************************************
 *           fork_and_exec
 *
 * Fork and exec a new Unix binary, checking for errors.
 */
static NTSTATUS fork_and_exec( OBJECT_ATTRIBUTES *attr, const char *unix_name, int unixdir,
                               const RTL_USER_PROCESS_PARAMETERS *params )
{
#ifdef WINE_IOS
    /* No fork on iOS */
    return STATUS_NOT_SUPPORTED;
#else
    pid_t pid;
    int fd[2], stdin_fd = -1, stdout_fd = -1;
    char **argv;
    NTSTATUS status = STATUS_SUCCESS;

#ifdef HAVE_PIPE2
    if (pipe2( fd, O_CLOEXEC ) == -1)
#endif
    {
        if (pipe(fd) == -1) return STATUS_TOO_MANY_OPENED_FILES;
        fcntl( fd[0], F_SETFD, FD_CLOEXEC );
        fcntl( fd[1], F_SETFD, FD_CLOEXEC );
    }

    if (wine_server_handle_to_fd( params->hStdInput, FILE_READ_DATA, &stdin_fd, NULL ) &&
        isatty(0) && is_unix_console_handle( params->hStdInput ))
        stdin_fd = 0;

    if (wine_server_handle_to_fd( params->hStdOutput, FILE_WRITE_DATA, &stdout_fd, NULL ) &&
        isatty(1) && is_unix_console_handle( params->hStdOutput ))
        stdout_fd = 1;

    if (!(pid = fork()))  /* child */
    {
        if (!(pid = fork()))  /* grandchild */
        {
            close( fd[0] );

            if ((peb && peb->ProcessParameters &&
                 params->ProcessGroupId != peb->ProcessParameters->ProcessGroupId) ||
                params->ConsoleHandle == CONSOLE_HANDLE_ALLOC ||
                params->ConsoleHandle == CONSOLE_HANDLE_ALLOC_NO_WINDOW ||
                params->ConsoleHandle == NULL)
            {
                setsid();
                set_stdio_fd( -1, -1 );  /* close stdin and stdout */
            }
            else set_stdio_fd( stdin_fd, stdout_fd );

            if (stdin_fd != -1 && stdin_fd != 0) close( stdin_fd );
            if (stdout_fd != -1 && stdout_fd != 1) close( stdout_fd );

            /* Reset signals that we previously set to SIG_IGN */
            signal( SIGPIPE, SIG_DFL );

            argv = build_argv( &params->CommandLine, 0 );
            if (unixdir != -1)
            {
                fchdir( unixdir );
                close( unixdir );
            }
            execv( unix_name, argv );
        }

        if (pid <= 0)  /* grandchild if exec failed or child if fork failed */
        {
            switch (errno)
            {
            case EPERM:
            case EACCES: status = STATUS_ACCESS_DENIED; break;
            case ENOENT: status = STATUS_OBJECT_NAME_NOT_FOUND; break;
            case EMFILE:
            case ENFILE: status = STATUS_TOO_MANY_OPENED_FILES; break;
            case ENOEXEC:
            case EINVAL: status = STATUS_INVALID_IMAGE_FORMAT; break;
            default:     status = STATUS_NO_MEMORY; break;
            }
            write( fd[1], &status, sizeof(status) );
            _exit(1);
        }
        _exit(0); /* child if fork succeeded */
    }
    close( fd[1] );

    if (pid != -1)
    {
        /* reap child */
        pid_t wret;
        do {
            wret = waitpid(pid, NULL, 0);
        } while (wret < 0 && errno == EINTR);
        read( fd[0], &status, sizeof(status) );  /* if we read something, exec or second fork failed */
    }
    else status = STATUS_NO_MEMORY;

    close( fd[0] );
    if (stdin_fd != -1 && stdin_fd != 0) close( stdin_fd );
    if (stdout_fd != -1 && stdout_fd != 1) close( stdout_fd );
    return status;
#endif
}

static NTSTATUS alloc_handle_list( const PS_ATTRIBUTE *handles_attr, obj_handle_t **handles, data_size_t *handles_len )
{
    SIZE_T count, i;
    HANDLE *src;

    *handles = NULL;
    *handles_len = 0;

    if (!handles_attr) return STATUS_SUCCESS;

    count = handles_attr->Size / sizeof(HANDLE);

    if (!(*handles = calloc( sizeof(**handles), count ))) return STATUS_NO_MEMORY;

    src = handles_attr->ValuePtr;
    for (i = 0; i < count; ++i)
        (*handles)[i] = wine_server_obj_handle( src[i] );

    *handles_len = count * sizeof(**handles);

    return STATUS_SUCCESS;
}

#ifdef WINE_IOS
/* Is the file name of `image` (any directory) `name`, a lower-case ASCII name? */
static int ios_image_name_is( const WCHAR *image, int image_len, const char *name )
{
    int n = (int)strlen( name ), base = 0, k;

    if (!image || image_len <= 0) return 0;
    for (k = 0; k < image_len; k++) if (image[k] == '\\' || image[k] == '/') base = k + 1;
    if (image_len - base != n) return 0;
    for (k = 0; k < n; k++)
    {
        WCHAR c = image[base + k];
        if (c >= 'A' && c <= 'Z') c += 32;
        if (c != (WCHAR)name[k]) return 0;
    }
    return 1;
}

/* conhost.exe in an ARM64EC session. Wine's conhost.exe is a native aarch64
 * image, but the session's ARM64EC ntdll loads the emulator into it all the
 * same, while its threads get no CHPE CPU area (init_thread_stack: "NOT
 * setting cpu_area"). The emulator's memory notifications read through that
 * area, so conhost's first executable allocation faults at 0x38, and its
 * exception path faults again forever, taking the whole app down. GTA V
 * Enhanced: SocialClubHelper.exe's AllocConsole (Chromium routing stdio to a
 * console) killed the app 33 s in. Refused, AllocConsole just fails and the
 * caller goes on without a console. aarch64 sessions are not affected.
 * MADEIRA_EC_CONHOST=1 starts it anyway. */
static int ec_conhost_refuse( int arm64ec_session, const char *env, const WCHAR *image, int image_len )
{
    return arm64ec_session && !(env && env[0] == '1') && ios_image_name_is( image, image_len, "conhost.exe" );
}

/* ml2280 (testers' log, 2026-10-28): every aarch64 program in an ARM64EC session, for
 * the reason conhost is refused above. A launcher installer's service helper made
 * sechost start services.exe (aarch64) on demand; it faulted at 0x38 at its first
 * executable allocation, its exception path faulted 2000 times until the storm
 * handler ended it, twice, and the installer waited 20 s for its pipe each time.
 * Refused, CreateProcess fails at once. A program that needs one (a launcher that
 * registers a service) starts in the Wine desktop, an aarch64 session, where its
 * aarch64 children run on the session's ntdll. MADEIRA_EC_NATIVE_CHILD=1 starts
 * them anyway (and MADEIRA_EC_CONHOST=1 still lets conhost.exe through). */
static int ec_native_child_refuse( int arm64ec_session, const char *env, USHORT machine )
{
    return arm64ec_session && machine == IMAGE_FILE_MACHINE_ARM64 && !(env && env[0] == '1');
}

/* madeira-bcd: the JIT pool's variables in every child's environment. The app
 * exports WINE_IOS_JIT_RX/SIZE/RW (ContentView.swift) before Wine starts; the
 * first process imports the Unix environment and children inherit it. The
 * emulators read them from the Windows environment (xtajit64's and the WOW64
 * FEX's ProcessInit: DualMap::WriteOffset = RW - RX). A service does not
 * inherit: services.exe builds its environment from the registry
 * (CreateEnvironmentBlock), so GTA V Enhanced's RockstarService.exe service ran
 * without them (`[atomic-alias] LIVE: WINE_IOS_JIT_RX=<unset>`,
 * `[DUAL_MAP_SANITY] ... WriteOffset=0x0`, in every 442 and 447 log) and its
 * emulator wrote every translated block through the RX view of its code
 * buffer: each store a Mach fault that the exception thread emulated. Build 447
 * (2026-10-08 10:41 log): 1.09M emulated stores in 3.5 minutes, 99.8% into
 * that service's 16 MB FEXMemJIT ([fault-class] blockRIP = its entry point),
 * 45k/s at start and 3.5k/s during play, the exception thread ~20% of a core.
 * Returns `env` (a WCHAR multi-sz) with NAME=value appended for each of
 * `names` (ASCII, matched in any case) that it lacks and `get` (getenv) has,
 * as a new block, its length in WCHARs (with the final NUL) in *len and the
 * names added as bits in *added; NULL when nothing is missing or on failure. */
static WCHAR *ios_env_with( const WCHAR *env, const char *const *names, int count,
                            char *(*get)( const char * ), SIZE_T *len, unsigned int *added )
{
    const char *values[8];
    SIZE_T used, extra = 0, o;
    const WCHAR *p;
    WCHAR *out;
    int i, k;

    *added = 0;
    for (i = 0; i < count && i < 8; i++)
    {
        int n = (int)strlen( names[i] ), found = 0;

        if (!(values[i] = get( names[i] ))) continue;
        for (p = env; p && *p && !found; p++)
        {
            for (k = 0; k < n; k++)
            {
                WCHAR c = p[k];
                if (c >= 'a' && c <= 'z') c -= 32;
                if (c != (WCHAR)names[i][k]) break;   /* also stops at the entry's NUL */
            }
            found = (k == n && p[n] == '=');
            while (*p) p++;   /* to this entry's NUL; the loop steps past it */
        }
        if (found) continue;
        *added |= 1u << i;
        extra += n + 1 + strlen( values[i] ) + 1;
    }
    if (!*added) return NULL;
    for (p = env; p && *p; p++) while (*p) p++;
    used = env ? (SIZE_T)(p - env) : 0;   /* every entry with its NUL, not the final NUL */
    if (!(out = malloc( (used + extra + 1) * sizeof(WCHAR) ))) { *added = 0; return NULL; }
    if (used) memcpy( out, env, used * sizeof(WCHAR) );
    o = used;
    for (i = 0; i < count && i < 8; i++)
    {
        const char *s;

        if (!(*added & (1u << i))) continue;
        for (s = names[i]; *s; s++) out[o++] = (WCHAR)(unsigned char)*s;
        out[o++] = '=';
        for (s = values[i]; *s; s++) out[o++] = (WCHAR)(unsigned char)*s;
        out[o++] = 0;
    }
    out[o++] = 0;
    *len = o;
    return out;
}

/* A Steam game's session log under its own name.
 *
 * The app keeps each run's log as Documents/logs/<exe>-<yyyy-MM-dd_HH-mm-ss>.txt
 * (LogStore.startSessionLog, a hard link to madeira-log.txt), but only knows
 * the exe when it starts the program itself. A Steam game started through
 * Madeira Dock runs explorer.exe first and Valve's client starts the game's
 * program later, so its runs had no such file. When a process whose image lies
 * under steamapps\common\ starts, link the log under that exe's name too, once
 * per exe name. */
static void madeira_steam_session_log( const UNICODE_STRING *image )
{
    static const char marker[] = "\\steamapps\\common\\";
    static pthread_mutex_t done_lock = PTHREAD_MUTEX_INITIALIZER;
    static char done[8][64];
    static unsigned ndone;
    const WCHAR *ip = image->Buffer;
    int len = image->Length / sizeof(WCHAR), ml = sizeof(marker) - 1, k, j, base = 0, found = 0, seen = 0;
    const char *docs = getenv( "MADEIRA_DOCS_DIR" );
    char name[64], src[1024], dir[1024], dst[1200], stamp[32];
    unsigned n = 0, i;
    time_t now;
    struct tm tmv;

    if (!ip || !docs || !*docs) return;
    for (k = 0; k + ml <= len && !found; k++)
    {
        for (j = 0; j < ml; j++)
        {
            WCHAR c = ip[k + j];
            if (c >= 'A' && c <= 'Z') c += 32;
            if (c != (WCHAR)marker[j]) break;
        }
        if (j == ml) found = 1;
    }
    if (!found) return;
    for (k = 0; k < len; k++) if (ip[k] == '\\' || ip[k] == '/') base = k + 1;
    for (k = base; k < len && n < sizeof(name) - 1; k++)
    {
        WCHAR c = ip[k];
        name[n++] = (c < 0x20 || c > 0x7e || strchr( "/\\:*?\"<>|", (char)c )) ? '_' : (char)c;
    }
    name[n] = 0;
    if (!n) return;
    /* Helpers a game spawns (a shader compiler such as fxc.exe, installers,
     * crash reporters such as Nixxes' crs-handler.exe) are not the game. */
    {
        static const char * const helpers[] = { "fxc", "redist", "dxsetup", "crash", "crs-handler", "crs-video", "setup", "install" };
        char lower[64];
        for (i = 0; i <= n; i++) lower[i] = (name[i] >= 'A' && name[i] <= 'Z') ? name[i] + 32 : name[i];
        for (i = 0; i < sizeof(helpers) / sizeof(helpers[0]); i++) if (strstr( lower, helpers[i] )) return;
    }
    pthread_mutex_lock( &done_lock );
    for (i = 0; i < ndone && !seen; i++) if (!strcmp( done[i], name )) seen = 1;
    /* A full table counts as seen: otherwise every later spawn would link again. */
    if (!seen) { if (ndone < sizeof(done) / sizeof(done[0])) strcpy( done[ndone++], name ); else seen = 1; }
    pthread_mutex_unlock( &done_lock );
    if (seen) return;

    now = time( NULL );
    localtime_r( &now, &tmv );
    strftime( stamp, sizeof(stamp), "%Y-%m-%d_%H-%M-%S", &tmv );
    snprintf( src, sizeof(src), "%s/madeira-log.txt", docs );
    snprintf( dir, sizeof(dir), "%s/logs", docs );
    mkdir( dir, 0755 );
    snprintf( dst, sizeof(dst), "%s/%s-%s.txt", dir, name, stamp );
    if (link( src, dst ) == 0)
        dprintf( 2, "[session-log] Steam game %s: logs/%s-%s.txt\n", name, name, stamp );
    else
        dprintf( 2, "[session-log] Steam game %s: could not link logs/%s-%s.txt (errno %d)\n",
                 name, name, stamp, errno );
}

/* madeira-bcd: Social Club's Chromium (SocialClubHelper.exe).
 *
 * GTA V Enhanced's socialclub.dll starts SocialClubHelper.exe as CEF's BROWSER
 * process (no --type=) and connects to it over \\.\pipe\chrome.rgsc_gameinst_0.
 * On Windows that browser then starts its renderer, GPU and utility children
 * (nine SocialClubHelper.exe processes in a Proton log of a PC run). Here all
 * pseudo-processes share one address space and one JIT pool, and every CEF
 * process needs its own 240 MB pool copy of libcef.dll and its own 32 GB
 * PartitionAlloc reservation on a 32 GB boundary, of which the address space
 * has at most one (with env.MADEIRA_SC_PA_POOLS = 1, virtual_ios.c
 * ios_sc_glued_pools). So, as for Steam's webhelper (task #34 above):
 *   - the browser gets --single-process: renderer and GPU become its threads;
 *   - a --type= child it still starts is refused;
 *   - PartitionAllocBackupRefPtr is disabled where the switch is honoured: only
 *     the first 4 GB of the BackupRefPtr pool are real memory (virtual_ios.c
 *     ios_sc_glued_pools), and Steam's CEF died on BRP's refcount check (ml297;
 *     ml616 saw it run with the switch set, so nothing relies on it);
 *   - V8 gets --js-flags=--jitless unless MADEIRA_JITLESS=0 (as for Steam);
 *   - --no-proxy-server unless it names its own proxy (as for Steam, ml287):
 *     GTA log 2026-10-02 22:25, the browser connected to the game's IPC
 *     channel, started its in-process V8 "PAC thread"s and never created a
 *     renderer -- proxy resolution is where Steam's webhelper stalled too;
 *   - env.MADEIRA_SC_CEF_FLAGS (madeira.cfg) is appended verbatim, for tests;
 *     when it carries a --js-flags= of its own (V8 heap limits such as
 *     --max-semi-space-size), --jitless goes into that value instead of a
 *     second switch: Chromium keeps only the LAST --js-flags=, so the appended
 *     one would silently turn V8's JIT back on (see sc_extra_js_flags).
 * env.MADEIRA_SC_CEF = 0 turns this off, together with virtual_ios.c's parts. */
enum { SC_NOT_HELPER = 0, SC_BROWSER = 1, SC_CHILD = 2 };
enum { SC_BRP_SPLICED = 1, SC_BRP_NEW = 2, SC_SINGLE_ADDED = 4, SC_JITLESS_ADDED = 8,
       SC_OWN_JS_FLAGS = 16, SC_EXTRA_ADDED = 32, SC_NOPROXY_ADDED = 64, SC_JITLESS_MERGED = 128 };

/* Index of the first character after the LAST `sw` (an ASCII switch such as
 * "--disable-features=") in `cl` that starts an argument, or -1. A switch
 * without '=' only matches a whole argument. */
static int sc_switch_end( const WCHAR *cl, int cl_len, const char *sw )
{
    int n = (int)strlen( sw ), k, j, last = -1;

    for (k = 0; cl && k + n <= cl_len; k++)
    {
        if (k && cl[k - 1] != ' ' && cl[k - 1] != '\t' && cl[k - 1] != '"') continue;
        for (j = 0; j < n; j++) if (cl[k + j] != (WCHAR)sw[j]) break;
        if (j < n) continue;
        if (sw[n - 1] != '=' && k + n < cl_len && cl[k + n] != ' ' && cl[k + n] != '\t' &&
            cl[k + n] != '"' && cl[k + n] != '=') continue;
        last = k + n;
    }
    return last;
}

/* 1 when the one --type= switch of a Chromium command line is exactly crashpad-handler. */
static int ios_cmdline_is_crashpad( const WCHAR *cl, int len )
{
    static const char prefix[] = "--type=", type[] = "crashpad-handler";
    int found = 0, value = -1, k, j;
    if (!cl) return 0;
    for (k = 0; k + 7 <= len; k++)
    {
        if (k && cl[k - 1] != ' ' && cl[k - 1] != '\t' && cl[k - 1] != '"') continue;
        for (j = 0; j < 7; j++) if (cl[k + j] != (WCHAR)prefix[j]) break;
        if (j == 7) { found++; value = k + 7; }
    }
    if (found != 1 || value + (int)sizeof(type) - 1 > len) return 0;
    for (j = 0; type[j]; j++) if (cl[value + j] != (WCHAR)type[j]) return 0;
    return value + j == len || cl[value + j] == ' ' || cl[value + j] == '\t' || cl[value + j] == '"';
}

/* ml2210: with env.MADEIRA_STEAM_ALLOW_CRASHPAD=1 (the Big Picture list), a web helper
 * command line whose one --type= switch is exactly crashpad-handler may start. */
static int ios_webhelper_crashpad_allowed( const WCHAR *cl, int len )
{
    const char *e = getenv( "MADEIRA_STEAM_ALLOW_CRASHPAD" );
    return e && !strcmp( e, "1" ) && ios_cmdline_is_crashpad( cl, len );
}

/* chromium-lean: env.MADEIRA_CHROMIUM_LEAN = 1 (a game's own config) refuses the crash reporter of a
 * Chromium game (NW.js, Electron). Every process gets its own pool copy of each system DLL, so the two
 * crashpad-handlers NW.js starts take 57 MB of the JIT pool each and 16 MB of code buffer each: Tunnel
 * Escape (0.2.221, iPhone16,1) then ran out of pool in its page process ("[jit-pool] EXHAUSTED ...
 * bump=0x1c7f0000/0x30e9c000"). Chromium goes on without crash uploads when the handler cannot start, as
 * Steam's web helper does here (task #34). The app adds --in-process-gpu for the same switch (Library.swift). */
static int chromium_lean_refuses( const char *env, const WCHAR *cl, int len )
{
    return env && !strcmp( env, "1" ) && ios_cmdline_is_crashpad( cl, len );
}

/* What kind of Social Club process `image` with command line `cl` is. */
static int sc_helper_kind( const WCHAR *image, int image_len, const WCHAR *cl, int cl_len )
{
    if (!ios_image_name_is( image, image_len, "socialclubhelper.exe" )) return SC_NOT_HELPER;
    return sc_switch_end( cl, cl_len, "--type=" ) >= 0 ? SC_CHILD : SC_BROWSER;
}

/* Madeira: the EA app's Chromium (opt-in: env.MADEIRA_EA_CEF = 1, in the EA app's own configuration lines).
 *
 * EADesktop.exe is CEF's browser process (CEF 109); it starts EACefSubProcess.exe --type=gpu-process (and, for
 * the pages, renderers and utility processes). Every CEF process of this Chromium needs four 16 GB
 * PartitionAlloc pools and the band has four slots (virtual_ios.c, "the EA app's Chromium"), so, as for Social
 * Club's helper and Steam's webhelper:
 *   - the browser gets --single-process: renderer and GPU become its threads;
 *   - a --type= child of EADesktop.exe or EACefSubProcess.exe it still starts is refused;
 *   - the rest of the command line is Social Club's (sc_browser_cmdline): PartitionAllocBackupRefPtr off where the
 *     switch is honoured, V8 --jitless unless MADEIRA_JITLESS=0, --no-proxy-server unless it names a proxy,
 *     and env.MADEIRA_EA_CEF_FLAGS appended verbatim.
 * env.MADEIRA_EA_CEF_CMDLINE = 0 leaves the browser's command line alone (the children are still refused): the
 * EA app parses its own command line before CEF sees it and may not take a switch it does not know. */
enum { EA_NOT_CEF = 0, EA_BROWSER = 1, EA_CHILD = 2 };

static int ea_cef_kind( const WCHAR *image, int image_len, const WCHAR *cl, int cl_len )
{
    int browser = ios_image_name_is( image, image_len, "eadesktop.exe" );

    if (!browser && !ios_image_name_is( image, image_len, "eacefsubprocess.exe" )) return EA_NOT_CEF;
    if (sc_switch_end( cl, cl_len, "--type=" ) >= 0) return EA_CHILD;
    return browser ? EA_BROWSER : EA_NOT_CEF;
}

/* madeira-bcd steam-webhelper-flags: env.MADEIRA_STEAM_CEF_FLAGS = <switches>
 * appends the switches to the command line of Steam's web helper browser
 * process (steamwebhelper.exe without --type=), after the --single-process set
 * NtCreateUserProcess already adds. Unset, empty or 0 = nothing is added (the
 * default). It exists so the GPU-off set two macOS Wine wrappers start the
 * helper with (--disable-gpu --disable-gpu-compositing; RobbOliver/crossbottle
 * and xSeraphic/Sili PR 5, read 2026-12-11) can be tried from a config without
 * taking the one env.MADEIRA_CHILD_ARGS slot. Returns the switches, or NULL. */
static const char *steam_webhelper_extra_flags( const char *env, const WCHAR *image, int image_len,
                                                const WCHAR *cl, int cl_len )
{
    if (!env) return NULL;
    while (*env == ' ' || *env == '\t') env++;
    if (!*env || (env[0] == '0' && !env[1])) return NULL;
    if (!ios_image_name_is( image, image_len, "steamwebhelper.exe" )) return NULL;
    if (sc_switch_end( cl, cl_len, "--type=" ) >= 0) return NULL;
    return env;
}

/* child-exe-swap: env.MADEIRA_CHILD_SWAP = "<path end> > <path end>" starts another program of the same game
 * when the first one is asked for. BeamNG.drive's 32-bit launcher starts BinArm64\BeamNG.drive.arm64.exe on an
 * ARM64 Windows, with the same arguments it gives Bin64\BeamNG.drive.x64.exe; the settings the game needs here
 * (MADEIRA_CHILD_ARGS, MADEIRA_CEF_PA_EXES) are written for the x64 one. Both sides are ASCII and matched at a
 * path component, ASCII case ignored; / stands for \ too. Splits `spec` into its two sides; 0 when it is unset, 0 or malformed. */
static int child_swap_spec( const char *spec, const char **from, int *from_len, const char **to, int *to_len )
{
    const char *gt, *end;

    if (!spec || !(gt = strchr( spec, '>' ))) return 0;
    while (*spec == ' ') spec++;
    for (end = gt; end > spec && end[-1] == ' '; end--) {}
    *from = spec;
    *from_len = (int)(end - spec);
    for (gt++; *gt == ' '; gt++) {}
    for (end = gt + strlen( gt ); end > gt && end[-1] == ' '; end--) {}
    *to = gt;
    *to_len = (int)(end - gt);
    return *from_len > 0 && *to_len > 0 && !memchr( *to, '>', *to_len );
}

/* Where `name` sits in `str`: at its end (at_end) or the first time, always a whole path component; -1 if not. */
static int child_swap_find( const WCHAR *str, int len, const char *name, int name_len, int at_end )
{
    int i, k;

    if (!str) return -1;
    for (i = at_end ? len - name_len : 0; i >= 0 && i + name_len <= len; i++)
    {
        if (i && str[i - 1] != '\\' && str[i - 1] != '/' && str[i - 1] != '"' && str[i - 1] != ' ') continue;
        for (k = 0; k < name_len; k++)
        {
            WCHAR c = str[i + k];
            char n = name[k];
            if (c >= 'A' && c <= 'Z') c += 32;
            if (c == '/') c = '\\';
            if (n >= 'A' && n <= 'Z') n += 32;
            if (n == '/') n = '\\';
            if (c != (WCHAR)(unsigned char)n) break;
        }
        if (k == name_len) return i;
    }
    return -1;
}

/* `str` with the `old_len` characters at `pos` replaced by `to`; malloc'd, NUL-terminated, length in *out_len. */
static WCHAR *child_swap_replace( const WCHAR *str, int len, int pos, int old_len, const char *to, int to_len, int *out_len )
{
    int k, n = len - old_len + to_len;
    WCHAR *buf = (n + 1) * sizeof(WCHAR) > 0xfffe ? NULL : malloc( (n + 1) * sizeof(WCHAR) );

    if (!buf) return NULL;
    memcpy( buf, str, pos * sizeof(WCHAR) );
    for (k = 0; k < to_len; k++) buf[pos + k] = to[k] == '/' ? '\\' : (WCHAR)(unsigned char)to[k];
    memcpy( buf + pos + to_len, str + pos + old_len, (len - pos - old_len) * sizeof(WCHAR) );
    buf[n] = 0;
    *out_len = n;
    return buf;
}

/* madeira-bcd: env.MADEIRA_CHILD_ARGS = "<exe name> <arguments>" appends the
 * arguments to the command line of every started process whose image file is
 * <exe name> (any directory, ASCII case ignored). GTA V's PlayGTAV.exe starts
 * GTA5_Enhanced.exe with its own fixed arguments and there is no
 * commandline.txt to edit easily on the device, so this is how a game file
 * passes e.g. "GTA5_Enhanced.exe -scDebugLogging". A name with spaces goes in
 * double quotes: "Buckshot Roulette.exe" <arguments>
 * (env.MADEIRA_CHILD_ARGS_QUOTED = 0 turns the quotes off). Returns the arguments to
 * append, or NULL when `spec` does not name this image. */
static const char *child_extra_args( const char *spec, const WCHAR *image, int image_len )
{
    const char *quoted = getenv( "MADEIRA_CHILD_ARGS_QUOTED" );   /* 0: no quotes, the name ends at the first space */
    char name[64], end = ' ';
    int n = 0;

    if (!spec) return NULL;
    while (*spec == ' ') spec++;
    if (*spec == '"' && !(quoted && quoted[0] == '0'))   /* child-args-quoted: a name with spaces, "Buckshot Roulette.exe" <arguments> */
    {
        end = '"';
        spec++;
    }
    while (spec[n] && spec[n] != end && n < (int)sizeof(name) - 1)
    {
        char c = spec[n];
        name[n++] = (c >= 'A' && c <= 'Z') ? c + 32 : c;
    }
    if (!n || (spec[n] && spec[n] != end)) return NULL;
    name[n] = 0;
    spec += n;
    if (end == '"' && *spec++ != '"') return NULL;   /* no closing quote */
    while (*spec == ' ') spec++;
    if (!*spec || !ios_image_name_is( image, image_len, name )) return NULL;
    return spec;
}

/* madeira-bcd webview2-no-sandbox: with env.MADEIRA_WEBVIEW2_NO_SANDBOX=1,
 * every msedgewebview2.exe start gets --no-sandbox unless it has it. Off by
 * default. Valve's Wine does this unconditionally on ARM64/ARM64EC builds
 * (dlls/kernelbase/process.c, {L"msedgewebview2.exe", L" --no-sandbox"},
 * ValveSoftware/wine bleeding-edge 7f082c6, read 2026-12-11); Bottles' recipe
 * says Battle.net's login popup is WebView2. Returns 1 when the switch is to
 * be appended. */
static int webview2_wants_no_sandbox( const char *env, const WCHAR *image, int image_len,
                                      const WCHAR *cl, int cl_len )
{
    if (!env || env[0] != '1' || env[1]) return 0;
    if (!ios_image_name_is( image, image_len, "msedgewebview2.exe" )) return 0;
    return sc_switch_end( cl, cl_len, "--no-sandbox" ) < 0;
}

/* madeira-bcd: consoles without a window. kernelbase's alloc_console starts
 * conhost.exe with a window unless the program asked for none
 * (CREATE_NO_WINDOW appends --headless). In a Dock session explorer's desktop
 * starts dockhost.exe, a console program, without a console, so it gets one
 * with a window: build 442 (2026-10-08, both runs) had exactly one conhost,
 * `conhost.exe --server 0x34` from dockhost's main thread at t+4 s, window
 * 0x20056 shown at {0,0,505,434}, the "DOS window" left of the game, showing
 * what dockhost, Valve's client in it and console children print. Social
 * Club's helper opened one the same way when --enable-logging made Chromium
 * call AllocConsole. On the phone it only covers the game, and painting what
 * is written to it costs CPU, so a conhost.exe started for a console
 * (--server) without --headless or --unix gets --headless: the console works
 * as before (WriteConsole, modes, Ctrl handlers), only GetConsoleWindow() is
 * NULL, as with CREATE_NO_WINDOW. Pseudo-consoles already start headless.
 * env.MADEIRA_CONSOLE_WINDOW=1 keeps the window. Writes the new command line
 * to `out` (`cap` WCHARs with the NUL) and returns its length, or -1 when it
 * stays as it is. */
static int console_headless_cmdline( const char *env, const WCHAR *image, int image_len,
                                     const WCHAR *cl, int cl_len, WCHAR *out, int cap )
{
    static const char headless[] = " --headless";
    int n = (int)sizeof(headless) - 1, k;

    if ((env && env[0] == '1') || !ios_image_name_is( image, image_len, "conhost.exe" )) return -1;
    if (sc_switch_end( cl, cl_len, "--server" ) < 0 || sc_switch_end( cl, cl_len, "--headless" ) >= 0 ||
        sc_switch_end( cl, cl_len, "--unix" ) >= 0 || cl_len + n + 1 > cap) return -1;
    memcpy( out, cl, cl_len * sizeof(WCHAR) );
    for (k = 0; k < n; k++) out[cl_len + k] = (WCHAR)headless[k];
    out[cl_len + n] = 0;
    return cl_len + n;
}

/* madeira-bcd: index of the first character after the LAST "--js-flags=" in
 * `extra` (env.MADEIRA_SC_CEF_FLAGS) that starts an argument, or -1. The memory
 * study of 2026-10-09 (467 log: V8's cage 167 MB dirty when RDR2.exe started)
 * suggests V8 heap flags through env.MADEIRA_SC_CEF_FLAGS, and a bare
 * --js-flags=--max-semi-space-size=1 there would replace --jitless. */
static int sc_extra_js_flags( const char *extra )
{
    static const char sw[] = "--js-flags=";
    int n = sizeof(sw) - 1, k, last = -1;

    for (k = 0; extra && extra[k]; k++)
    {
        if (k && extra[k - 1] != ' ' && extra[k - 1] != '\t' && extra[k - 1] != '"') continue;
        if (!strncmp( extra + k, sw, n )) last = k + n;
    }
    return last;
}

/* The browser's new command line, written to `out` (`cap` WCHARs with the
 * NUL): `cl` with PartitionAllocBackupRefPtr put first in its last
 * --disable-features= list (Chromium uses only the last one; a second switch
 * would drop the app's own list), or a new --disable-features= when it has
 * none; then --single-process unless present, --js-flags=--jitless when
 * `jitless` and neither `cl` nor `extra` has a --js-flags= of its own, and
 * ` extra` when non-empty. With `jitless` and a --js-flags= in `extra`,
 * "--jitless" becomes the first flag of extra's last one, the same argument
 * however Windows splits it: --js-flags="--a --b" -> --js-flags="--jitless --a
 * --b", and --js-flags=--a -> --js-flags=--jitless" "--a (CommandLineToArgvW
 * reads "--jitless --a"). Returns the length and the SC_* bits in *how, or -1
 * when `cap` is too small. */
static int sc_browser_cmdline( const WCHAR *cl, int cl_len, int jitless, const char *extra,
                               WCHAR *out, int cap, int *how )
{
    static const char brp[] = "PartitionAllocBackupRefPtr";
    int df = sc_switch_end( cl, cl_len, "--disable-features=" ), o = 0, k;
    int need = cl_len + 1 + 64 + 24 + 24 + 20 + (extra ? 1 + (int)strlen( extra ) : 0);
    int xj = (jitless && extra) ? sc_extra_js_flags( extra ) : -1;   /* madeira-bcd: see sc_extra_js_flags */
    const char *add;

    *how = 0;
    if (cap < need || cl_len < 0) return -1;
    if (df >= 0)
    {
        for (k = 0; k < df; k++) out[o++] = cl[k];
        for (add = brp; *add; add++) out[o++] = (WCHAR)*add;
        out[o++] = ',';
        for (k = df; k < cl_len; k++) out[o++] = cl[k];
        *how |= SC_BRP_SPLICED;
    }
    else
    {
        for (k = 0; k < cl_len; k++) out[o++] = cl[k];
        for (add = " --disable-features="; *add; add++) out[o++] = (WCHAR)*add;
        for (add = brp; *add; add++) out[o++] = (WCHAR)*add;
        *how |= SC_BRP_NEW;
    }
    if (sc_switch_end( cl, cl_len, "--single-process" ) < 0)
    {
        for (add = " --single-process"; *add; add++) out[o++] = (WCHAR)*add;
        *how |= SC_SINGLE_ADDED;
    }
    if (sc_switch_end( cl, cl_len, "--js-flags=" ) >= 0) *how |= SC_OWN_JS_FLAGS;
    else if (jitless && xj < 0)
    {
        for (add = " --js-flags=--jitless"; *add; add++) out[o++] = (WCHAR)*add;
        *how |= SC_JITLESS_ADDED;
    }
    if (sc_switch_end( cl, cl_len, "--no-proxy-server" ) < 0 && sc_switch_end( cl, cl_len, "--proxy-server=" ) < 0 &&
        sc_switch_end( cl, cl_len, "--proxy-pac-url=" ) < 0)
    {
        for (add = " --no-proxy-server"; *add; add++) out[o++] = (WCHAR)*add;
        *how |= SC_NOPROXY_ADDED;
    }
    if (extra && *extra)
    {
        out[o++] = ' ';
        for (k = 0; extra[k]; k++)
        {
            if (k == xj)   /* madeira-bcd: --jitless first in extra's last --js-flags= */
            {
                int quoted = extra[k] == '"';
                for (add = quoted ? "\"--jitless " : "--jitless\" \""; *add; add++) out[o++] = (WCHAR)*add;
                *how |= SC_JITLESS_MERGED;
                if (quoted) continue;   /* its opening quote is the one just written */
            }
            out[o++] = (WCHAR)(unsigned char)extra[k];
        }
        if (xj == k)   /* "--js-flags=" ends extra: the value is --jitless alone */
        {
            for (add = "--jitless"; *add; add++) out[o++] = (WCHAR)*add;
            *how |= SC_JITLESS_MERGED;
        }
        *how |= SC_EXTRA_ADDED;
    }
    out[o] = 0;
    return o;
}
#endif

#ifdef WINE_IOS
/* exe-window end-parent: a program that starts a copy of itself and keeps running.
 *
 * ios_exe_win_wait_for_handoff (virtual_ios.c) lets a new process whose main image has
 * stripped relocations wait for the process holding the fixed base to exit, and the block
 * in NtCreateUserProcess returns to that parent at once so it can exit. That covers a
 * bootstrapper that starts its copy and quits. A GameMaker launcher does not quit at once:
 * DELTARUNE's chapter select starts "DELTARUNE.exe -game data.win ..." in a chapter folder
 * and keeps running its own frame loop (2026-11-04 player log: the launcher thread spun on
 * GetCurrentThreadId/GetTickCount64 for 2+ minutes after the spawn). On Windows the two
 * run side by side in their own address spaces; here they share one, so the chapter gave
 * up after MADEIRA_EXE_WINDOW_WAIT_MS and failed c0000018, and the launcher sat on screen.
 *
 * So when the parent is still running some time after the spawn, and the child is still
 * waiting for its base, the parent ends itself (exit code 0), on the thread that started
 * the child, at its next server request made outside every uninterrupted section (no ntdll
 * lock held). Ending it from another thread is not safe for the fixed-base owner (see
 * ios_end_child_process_async in server_ios.c): only the owner's own thread can hand the
 * image back. A parent that exits by itself within the grace time is not touched, and a
 * child that already gave up disarms it.
 *
 * env.MADEIRA_EXE_WINDOW_END_PARENT_MS: grace time in ms after the spawn (default 2000);
 * 0 never ends the parent (the behaviour before). Keep it below MADEIRA_EXE_WINDOW_WAIT_MS
 * (default 10000), or the child gives up first. */
volatile int ios_exewin_end_parent_armed;
static void * volatile ios_exewin_end_parent_peb;
static volatile DWORD ios_exewin_end_parent_tid;
static volatile double ios_exewin_end_parent_at;

static void ios_exe_win_arm_end_parent(void)
{
    static int grace_ms = -1;

    if (grace_ms < 0)
    {
        /* how long a program that started a copy of itself may keep running while the copy waits
         * for its fixed base, in milliseconds, before it is ended so the copy can start; 0 never ends it */
        const char *e = getenv( "MADEIRA_EXE_WINDOW_END_PARENT_MS" );
        grace_ms = e && *e ? atoi( e ) : 2000;
        if (grace_ms < 0) grace_ms = 0;
    }
    if (!grace_ms) return;
    ios_exewin_end_parent_peb = NtCurrentTeb()->Peb;
    ios_exewin_end_parent_tid = HandleToULong( NtCurrentTeb()->ClientId.UniqueThread );
    ios_exewin_end_parent_at = ios_child_now() + grace_ms / 1000.0;
    __atomic_store_n( &ios_exewin_end_parent_armed, 1, __ATOMIC_RELEASE );
    dprintf( 2, "[exe-window] end-parent armed: if this process (peb=%p tid=%04x) is still running "
             "in %d ms while the new process waits, it ends itself so the new process gets the fixed "
             "base (MADEIRA_EXE_WINDOW_END_PARENT_MS=0 turns this off)\n",
             ios_exewin_end_parent_peb, (unsigned int)ios_exewin_end_parent_tid, grace_ms );
}

/* exe-window-end-parent-wait (Dec 21 2026): the check above runs only when the arming thread
 * starts a server call. A launcher that starts the game and then WAITS for it (one blocking
 * NtWaitForSingleObject on the child's handle, entered before the grace time is over) makes no
 * further call, so it is never ended and the game gives up after MADEIRA_EXE_WINDOW_WAIT_MS with
 * c0000018 (Yakuza Kiwami R, 216 iPad16,3: startup.exe "end-parent armed" ... YakuzaKiwami_R.exe
 * "gave up waiting for the fixed base after 10000 ms (state=OWNED)", then "failed to create main
 * module ... status c0000018"; "end-parent disarmed" only after the game had given up).
 * Returns the ms left in the grace time when the calling thread is the armed one and
 * env.MADEIRA_EXE_WINDOW_END_PARENT_IN_WAIT = 1 (off by default; per game), else -1.
 * server_wait (server_ios.c) then caps an endless wait at that point and runs the check. */
int ios_exe_win_end_parent_wait_ms(void)
{
    static int on = -1;
    double left;

    if (!__atomic_load_n( &ios_exewin_end_parent_armed, __ATOMIC_ACQUIRE )) return -1;
    if (on < 0)
    {
        const char *e = getenv( "MADEIRA_EXE_WINDOW_END_PARENT_IN_WAIT" );
        on = e && e[0] == '1';
    }
    if (!on) return -1;
    if (NtCurrentTeb()->Peb != ios_exewin_end_parent_peb) return -1;
    if (HandleToULong( NtCurrentTeb()->ClientId.UniqueThread ) != ios_exewin_end_parent_tid) return -1;
    left = ios_exewin_end_parent_at - ios_child_now();
    return left <= 0 ? 0 : (int)(left * 1000.0) + 1;
}

/* Called by wine_server_call (server_ios.c) while armed, only outside every uninterrupted
 * section. Returns when nothing is to be done; does not return when it ends the process. */
void ios_exe_win_end_parent_check(void)
{
    extern int ios_exe_win_handoff_waits_on( void *peb );
    void *peb = NtCurrentTeb()->Peb;

    if (peb != ios_exewin_end_parent_peb) return;
    if (HandleToULong( NtCurrentTeb()->ClientId.UniqueThread ) != ios_exewin_end_parent_tid) return;
    if (ios_child_now() < ios_exewin_end_parent_at) return;
    if (!__atomic_exchange_n( &ios_exewin_end_parent_armed, 0, __ATOMIC_ACQ_REL )) return;
    if (!ios_exe_win_handoff_waits_on( peb ))
    {
        dprintf( 2, "[exe-window] end-parent disarmed: no new process is waiting for this "
                 "process's fixed base any more\n" );
        return;
    }
    dprintf( 2, "[exe-window] end-parent: this process (peb=%p) is still running after the grace "
             "time and its new copy is waiting for the fixed base; ending it with code 0 "
             "(MADEIRA_EXE_WINDOW_END_PARENT_MS=0 turns this off)\n", peb );
    NtTerminateProcess( NtCurrentProcess(), 0 );
}
#endif

/**********************************************************************
 *           NtCreateUserProcess  (NTDLL.@)
 */
NTSTATUS WINAPI NtCreateUserProcess( HANDLE *process_handle_ptr, HANDLE *thread_handle_ptr,
                                     ACCESS_MASK process_access, ACCESS_MASK thread_access,
                                     OBJECT_ATTRIBUTES *process_attr, OBJECT_ATTRIBUTES *thread_attr,
                                     ULONG process_flags, ULONG thread_flags,
                                     RTL_USER_PROCESS_PARAMETERS *params, PS_CREATE_INFO *info,
                                     PS_ATTRIBUTE_LIST *ps_attr )
{
    unsigned int status;
    BOOL success = FALSE;
    HANDLE file_handle, process_info = 0, process_handle = 0, thread_handle = 0;
    struct object_attributes *objattr;
    data_size_t attr_len;
    char *winedebug = NULL;
    char *unix_name = NULL;
    struct startup_info_data *startup_info = NULL;
    ULONG startup_info_size, env_size;
    int unixdir, socketfd[2] = { -1, -1 };
    struct pe_image_info pe_info;
    ULONG process_id, thread_id;
    USHORT machine = 0;
    HANDLE parent = 0, debug = 0, token = 0;
    UNICODE_STRING nt_name, path = {0};
    OBJECT_ATTRIBUTES attr, empty_attr = { sizeof(empty_attr) };
    SIZE_T i, attr_count = (ps_attr->TotalLength - sizeof(ps_attr->TotalLength)) / sizeof(PS_ATTRIBUTE);
    const PS_ATTRIBUTE *handles_attr = NULL, *jobs_attr = NULL;
    data_size_t handles_size, jobs_size;
    obj_handle_t *handles, *jobs;

    if (thread_flags & THREAD_CREATE_FLAGS_HIDE_FROM_DEBUGGER)
    {
        WARN( "Invalid thread flags %#x.\n", thread_flags );

        return STATUS_INVALID_PARAMETER;
    }

    if (thread_flags & ~THREAD_CREATE_FLAGS_CREATE_SUSPENDED)
        FIXME( "Unsupported thread flags %#x.\n", thread_flags );

    for (i = 0; i < attr_count; i++)
    {
        switch (ps_attr->Attributes[i].Attribute)
        {
        case PS_ATTRIBUTE_PARENT_PROCESS:
            parent = ps_attr->Attributes[i].ValuePtr;
            break;
        case PS_ATTRIBUTE_DEBUG_PORT:
            debug = ps_attr->Attributes[i].ValuePtr;
            break;
        case PS_ATTRIBUTE_IMAGE_NAME:
            path.Length = ps_attr->Attributes[i].Size;
            path.Buffer = ps_attr->Attributes[i].ValuePtr;
            break;
        case PS_ATTRIBUTE_TOKEN:
            token = ps_attr->Attributes[i].ValuePtr;
            break;
        case PS_ATTRIBUTE_HANDLE_LIST:
            if (process_flags & PROCESS_CREATE_FLAGS_INHERIT_HANDLES)
                handles_attr = &ps_attr->Attributes[i];
            break;
        case PS_ATTRIBUTE_JOB_LIST:
            jobs_attr = &ps_attr->Attributes[i];
            break;
        case PS_ATTRIBUTE_MACHINE_TYPE:
            machine = ps_attr->Attributes[i].Value;
            break;
        default:
            if (ps_attr->Attributes[i].Attribute & PS_ATTRIBUTE_INPUT)
                FIXME( "unhandled input attribute %lx\n", ps_attr->Attributes[i].Attribute );
            break;
        }
    }
    if (!process_attr) process_attr = &empty_attr;

    TRACE( "%s image %s cmdline %s parent %p machine %x\n", debugstr_us( &path ),
           debugstr_us( &params->ImagePathName ), madeira_debugstr_cmdline_us( &params->CommandLine ), parent, machine );
#ifdef WINE_IOS
    ERR("NtCreateUserProcess: image=%s cmdline=%s\n",
        debugstr_us( &params->ImagePathName ), madeira_debugstr_cmdline_us( &params->CommandLine ));
    if (ios_respawn_guard_stop( &params->ImagePathName, &params->CommandLine )) return STATUS_ACCESS_DENIED;   /* respawn-guard */

    /* TEMP HACK (Steam S3 2026-07-10, task #29): refuse to spawn Steam's
     * minidump reporter. The reporter child hits the deep guest-exception-
     * DISPATCH wall ("exception frame is not in stack limits") and — worse —
     * its NtTerminateProcess currently takes the whole app down (open bug).
     * Steam explicitly tolerates a failed spawn ("Failed spawning steam
     * error reporter process." → continues), verified run 9. Remove once
     * (a) exception dispatch at guest faults works and (b) the pseudo-proc
     * terminate path no longer kills the session. */
    /* ml178: gldriverquery64 joins the gate for a DIFFERENT and more permanent
     * reason. It is Steam's OpenGL driver probe, and this device has no GL driver
     * at all — we render through DXMT/Metal. With MSVCR120.dll now shipped it
     * loads and resolves its whole import chain (verified ml178), gets as far as
     * querying, finds nothing, and dies on a NULL read:
     *   "Unhandled page fault on read access to 0000000000000000 ... thread 010c"
     * There is no result it could ever return here, and Steam treats a missing
     * GL probe as "no GL" and carries on — the same tolerance it shows for a
     * failed error-reporter spawn. Refusing the spawn is strictly better than
     * letting it fault. */
    /* ml410: vulkandriverquery joins for a THIRD reason. Steam ships it as a
     * 32-BIT x86 exe (vulkandriverquery64 is the 64-bit sibling); a 32-bit
     * child needs build_wow64_parameters, whose NtAllocateVirtualMemory below
     * 2GB can never succeed on iOS (4GB page zero) — assert-abort in the
     * child's init thread, then garbage execution near the TEB band (the
     * deterministic 0x73ffd65f40 crash of ml407/ml410). No 32-bit child can
     * ever work under this port; there is no Vulkan driver here anyway, and
     * Steam tolerates the refusal exactly like gldriverquery. */
    /* ml497: steamsysinfo.exe joins the gate. It faulted (c0000005 inside
     * steamsysinfo.exe+0xcb78c → crashhandler64) and, because every Windows
     * "process" here is a pseudo-process inside ONE Mach process, that fault
     * took the whole app down — NtTerminateProcess(0xffff7001) — killing the
     * login window after only its 5 blank full-window paints. That is the
     * "pure black window then crash" run shape. steamsysinfo only gathers the
     * hardware-survey blob (-query 1 -out-file <tmp>); Steam needs none of it
     * to reach or use the login UI, and tolerates a failed spawn exactly like
     * gldriverquery. Refusing it is strictly better than letting it fault. */
    {
        /* ml601: hardwareupdater joins the gate. Steam spawns
         *   bin\hardwareupdater\hardwareupdater.exe --check-for-updates
         * at ~t+94s. It is a PyInstaller binary: it unpacks _MEI6362 and drags in
         * python314.dll plus a COM init, which cost JIT-pool space (712MB/896MB
         * live when combase mapped) and pulled combase in and out of the address
         * space. Nothing about reaching or using Steam's UI needs a hardware
         * survey update check, and Steam tolerates a refused spawn exactly like
         * gldriverquery. (The db 7244 crash that this coincided with was OUR
         * ec-recheck probe reading combase's IAT after it unloaded — fixed
         * separately in loader.c; gating this simply removes the churn and the
         * pool pressure from the consistency baseline.) */
        /* iOS-Madeira ml628: UnityCrashHandler64.exe — same class as steamerrorreporter.
         *
         * It is Unity's OPTIONAL crash-reporting helper; the game runs fine without it.
         * In the ml627 run it started failing, called NtTerminateProcess(0xfffffc85), and
         * its dying primary thread (tid 0084) then entered FEX with a FEX host-arena
         * address (0x7d200006e0, band [0x7c,0x80)) as its supposed x64 target. FEX tried
         * to compile that ~786 MILLION times (real_compiles=785,940,296, cache_hits=184,
         * hit_rate 0%), pinning a core forever.
         *
         * ⚠️ That spin was in the HELPER, not the game: ULTRAKILL's own process (007c)
         * kept going and reached d3d11.dll + DXGI.DLL afterwards. So gating the helper
         * removes a broken, non-essential process that is protecting nothing, and leaves
         * the game untouched.
         *
         * ⛔ This is containment, NOT the fix for the host-RIP leak. A host address
         * reaching CompileBlock is a real defect (see [iOS-bogusrip] / tasks #42, #69) and
         * "EnterEC wrote it" does NOT name the origin — Core.cpp says so explicitly:
         * EnterEC storing an x64 target in State.rip is its job. The upstream producer
         * still needs finding via x9 at DispatchJump/RetToEntryThunk/ExitToX64. */
        /* A game in a Madeira Dock session asks Steam to start another game: it
         * runs steam.exe with steam://run/<App ID> (or steam://rungameid/<App ID>)
         * and exits. Black Ops II's campaign does this when the player chooses
         * Zombies (build 30, 2026-10-27). In a Dock session Valve's client runs
         * inside dockhost.exe, so steam.exe found no client, began a 229 MB
         * self-update and stopped at a black window. The request goes to the app
         * instead (wine_steam_run_requested, WineProcessBridge.m), which starts
         * that game in its next run; steam.exe is not started.
         * env.MADEIRA_DOCK_STEAM_RUN=0 lets steam.exe start as before. */
        {
            extern void wine_steam_run_requested( unsigned int appid ) __attribute__((weak));
            const char *dock = getenv( "MADEIRA_DOCK_SESSION" ), *sr = getenv( "MADEIRA_DOCK_STEAM_RUN" );
            const WCHAR *cl = params->CommandLine.Buffer;
            int cl_len = params->CommandLine.Length / sizeof(WCHAR);

            if (dock && dock[0] == '1' && !(sr && sr[0] == '0' && !sr[1]) && cl &&
                ios_image_name_is( params->ImagePathName.Buffer, params->ImagePathName.Length / sizeof(WCHAR),
                                   "steam.exe" ))
            {
                static const char * const prefixes[] = { "steam://rungameid/", "steam://run/" };
                unsigned int appid = 0;
                unsigned p;
                int k, j, found = 0;

                for (p = 0; p < 2 && !found; p++)
                {
                    int pl = (int)strlen( prefixes[p] );
                    for (k = 0; k + pl <= cl_len && !found; k++)
                    {
                        if (k && cl[k - 1] != ' ' && cl[k - 1] != '\t' && cl[k - 1] != '"') continue;
                        for (j = 0; j < pl; j++)
                        {
                            WCHAR c = cl[k + j];
                            if (c >= 'A' && c <= 'Z') c += 32;
                            if (c != (WCHAR)prefixes[p][j]) break;
                        }
                        if (j < pl) continue;
                        appid = 0;
                        for (j = k + pl; j < cl_len && cl[j] >= '0' && cl[j] <= '9'; j++)
                        {
                            unsigned int digit = cl[j] - '0';
                            if (appid > (UINT32_MAX - digit) / 10) { appid = 0; break; }
                            appid = appid * 10 + digit;
                        }
                        found = appid && (j == cl_len || cl[j] == ' ' || cl[j] == '\t' ||
                                          cl[j] == '"' || cl[j] == '/');
                    }
                }
                if (found && wine_steam_run_requested)
                {
                    dprintf( 2, "[dock-steam-run] %s asks Steam to start app %u: steam.exe not started, "
                             "the app starts it in its next run (env.MADEIRA_DOCK_STEAM_RUN=0 starts steam.exe)\n",
                             madeira_debugstr_cmdline_us( &params->CommandLine ), appid );
                    wine_steam_run_requested( appid );
                    return STATUS_ACCESS_DENIED;
                }
            }
        }

        /* A game asks Windows to open a web page (ShellExecute starts winebrowser.exe <address>), for
         * example DREDGE's Epic sign-in, https://www.epicgames.com/activate?userCode=... (Sentry
         * GET-HELP-LOGS-133, 0.2.26): winebrowser found no browser here and ended with code 1 ("could not
         * find a suitable app to open"), so the page was never shown. The address now also goes to the app
         * (wine_open_link_requested, WineProcessBridge.m), which opens it in Safari. winebrowser.exe is
         * still started exactly as before, so the game sees the same result it saw. Only http:// and
         * https:// addresses. env.MADEIRA_OPEN_LINKS=0 does not hand the address to the app. */
        {
            extern void wine_open_link_requested( const char *url ) __attribute__((weak));
            const char *ol = getenv( "MADEIRA_OPEN_LINKS" );
            const WCHAR *cl = params->CommandLine.Buffer;
            int cl_len = params->CommandLine.Length / sizeof(WCHAR);

            const char *sb = getenv( "MADEIRA_SPAWN_BLOCK" );

            if (wine_open_link_requested && cl && !(ol && ol[0] == '0' && !ol[1]) &&
                !(sb && strcasestr( sb, "winebrowser" )) &&
                ios_image_name_is( params->ImagePathName.Buffer, params->ImagePathName.Length / sizeof(WCHAR),
                                   "winebrowser.exe" ))
            {
                static const char * const schemes[] = { "https://", "http://" };
                /* roblox-browser-signin: a sign-in page's address carries its whole request; 1023 characters
                 * were the limit here and a longer address was dropped without a word.
                 * env.MADEIRA_SIGNIN_LINK = 0 brings the old 1023 back. */
                const char *sl = getenv( "MADEIRA_SIGNIN_LINK" );
                const int url_max = (sl && sl[0] == '0' && !sl[1]) ? 1023 : 8192;
                char *url = malloc( url_max );
                int k, j, n = 0, found = 0;
                unsigned p;

                for (p = 0; url && p < 2 && !found; p++)
                {
                    int pl = (int)strlen( schemes[p] );
                    for (k = 0; k + pl <= cl_len && !found; k++)
                    {
                        if (k && cl[k - 1] != ' ' && cl[k - 1] != '\t' && cl[k - 1] != '"') continue;
                        for (j = 0; j < pl; j++)
                        {
                            WCHAR c = cl[k + j];
                            if (c >= 'A' && c <= 'Z') c += 32;
                            if (c != (WCHAR)schemes[p][j]) break;
                        }
                        if (j < pl) continue;
                        /* the address ends at a quote, a blank or the end; any character outside printable
                         * ASCII ends the search for this one (the app would not open it anyway) */
                        for (n = 0, j = k; j < cl_len && n < url_max - 1; j++, n++)
                        {
                            if (cl[j] <= ' ' || cl[j] > '~' || cl[j] == '"') break;
                            url[n] = (char)cl[j];
                        }
                        url[n] = 0;
                        found = n > pl && (j == cl_len || cl[j] <= ' ' || cl[j] == '"');
                    }
                }
                if (found)
                {
                    char shown[96];
                    int q = 0;

                    /* the log keeps only the host and path: a sign-in code after '?' stays out of it */
                    while (url[q] && url[q] != '?' && url[q] != '#' && q < (int)sizeof(shown) - 1)
                    {
                        shown[q] = url[q];
                        q++;
                    }
                    shown[q] = 0;
                    dprintf( 2, "[open-link] winebrowser.exe asks to open %s (%d characters): handed to the app, "
                             "which opens it in Safari (env.MADEIRA_OPEN_LINKS=0 does not hand it over)\n",
                             shown, n );
                    wine_open_link_requested( url );
                }
                free( url );
            }
        }

        static const char * const blocked_names[] = { "steamerrorreporter", "gldriverquery", "vulkandriverquery",
                                                      "steamsysinfo", "hardwareupdater",
                                                      "unitycrashhandler64" };
        const WCHAR *ip = params->ImagePathName.Buffer;
        int ip_len = params->ImagePathName.Length / sizeof(WCHAR);
        unsigned b;
        /* ml1357: the full Windows Steam client (steam.exe, started by the in-session
         * launcher or a library entry) runs its own crash reporter, hardware survey and
         * GPU probes. These names were refused because, before ml937, a helper's crash or
         * self-terminate took the whole app down; now each ends only its own
         * pseudo-process. When the PARENT is steam.exe they may start (Dock sessions
         * host Valve's client in dockhost.exe, so their spawns keep the gate).
         * hardwareupdater (pool churn) and the web helper's --type= children (a second
         * CEF instance, see below) stay refused. env.MADEIRA_PROC_GATE_STEAM=0 refuses
         * them all as before. */
        int full_client_parent = 0;
        {
            const char *g = getenv( "MADEIRA_PROC_GATE_STEAM" );
            const RTL_USER_PROCESS_PARAMETERS *cur = NtCurrentTeb()->Peb->ProcessParameters;
            if (!(g && g[0] == '0') && cur && cur->ImagePathName.Buffer &&
                ios_image_name_is( cur->ImagePathName.Buffer, cur->ImagePathName.Length / sizeof(WCHAR),
                                   "steam.exe" ))
                full_client_parent = 1;
        }

        for (b = 0; b < sizeof(blocked_names)/sizeof(blocked_names[0]); b++)
        {
            const char *blocked = blocked_names[b];
            int bl = (int)strlen( blocked ), k, j;

            if (full_client_parent && b < 4)
            {
                /* the first four names: steamerrorreporter, gldriverquery,
                 * vulkandriverquery, steamsysinfo (keep that order above) */
                int hit = 0;
                for (k = 0; k + bl <= ip_len && !hit; k++)
                {
                    for (j = 0; j < bl; j++)
                    {
                        WCHAR c = ip[k + j];
                        if (c >= 'A' && c <= 'Z') c += 32;
                        if (c != (WCHAR)blocked[j]) break;
                    }
                    if (j == bl) hit = 1;
                }
                if (hit)
                    dprintf( 2, "[proc-gate] ml1357 allowing %s: started by the full Steam client "
                             "(steam.exe), whose own helpers run in this session "
                             "(env.MADEIRA_PROC_GATE_STEAM=0 refuses them as before)\n",
                             debugstr_us( &params->ImagePathName ) );
                continue;
            }

            for (k = 0; k + bl <= ip_len; k++)
            {
                for (j = 0; j < bl; j++)
                {
                    WCHAR c = ip[k + j];
                    if (c >= 'A' && c <= 'Z') c += 32;
                    if (c != (WCHAR)blocked[j]) break;
                }
                if (j == bl)
                {
                    dprintf(2, "[proc-gate] REFUSING spawn of %s (%s gate)\n",
                            debugstr_us( &params->ImagePathName ), blocked );
                    return STATUS_ACCESS_DENIED;
                }
            }
        }

        /* madeira-bcd: more optional helpers, named per game. Every x64 pseudo-
         * process copies its own system DLLs into the JIT pool and gets a 16 MB
         * code buffer. GTA V Enhanced build 374 (2026-10-04 09:25): with
         * SocialClubHelper.exe's 240 MB libcef.dll in the big-image slot, the
         * run below the hole was 557 of 560 MB full and its D3DCompiler_47.dll
         * (4.5 MB) failed -- "The CEF browser ... crashed and could not
         * restart" -- while the launcher's crashpad handler,
         * RockstarErrorHandler.exe, held 17 MB of copies and a code buffer.
         * MADEIRA_SPAWN_BLOCK = <name>;<name>;... refuses a spawn whose image
         * path contains one of the names (case-insensitive), like the gate
         * above; empty by default. */
        {
            const char *list = getenv( "MADEIRA_SPAWN_BLOCK" );

            while (list && *list)
            {
                const char *end = strchr( list, ';' );
                int bl = end ? (int)(end - list) : (int)strlen( list ), k, j;

                for (k = 0; bl > 0 && k + bl <= ip_len; k++)
                {
                    for (j = 0; j < bl; j++)
                    {
                        WCHAR c = ip[k + j], w = (WCHAR)(unsigned char)list[j];
                        if (c >= 'A' && c <= 'Z') c += 32;
                        if (w >= 'A' && w <= 'Z') w += 32;
                        if (c != w) break;
                    }
                    if (j == bl)
                    {
                        dprintf(2, "[proc-gate] madeira-cmp REFUSING spawn of %s (MADEIRA_SPAWN_BLOCK %.*s)\n",
                                debugstr_us( &params->ImagePathName ), bl, list );
                        return STATUS_ACCESS_DENIED;
                    }
                }
                list = end ? end + 1 : NULL;
            }
        }
    }

    /* conhost.exe is refused in an ARM64EC session, where it would crash the app (see
     * ec_conhost_refuse); MADEIRA_EC_CONHOST=1 starts it anyway. */
    if (ec_conhost_refuse( is_arm64ec(), getenv( "MADEIRA_EC_CONHOST" ), params->ImagePathName.Buffer,
                           params->ImagePathName.Length / sizeof(WCHAR) ))
    {
        dprintf(2, "[proc-gate] REFUSING spawn of %s (conhost in an ARM64EC session: it is aarch64 and "
                "its threads have no CPU area for the emulator loaded into it; env.MADEIRA_EC_CONHOST=1 "
                "starts it)\n", debugstr_us( &params->ImagePathName ));
        return STATUS_ACCESS_DENIED;
    }

    /* madeira-conhost-headless: a pipe cannot be a --unix console's tty (the server
     * calls tcgetattr on it); --headless takes the same standard handles and needs no
     * terminal device. env.MADEIRA_CONHOST_HEADLESS = 1. */
    {
        const char *hl = getenv( "MADEIRA_CONHOST_HEADLESS" );
        const WCHAR *cl = params->CommandLine.Buffer;
        int cl_len = params->CommandLine.Length / sizeof(WCHAR), k, at = -1;
        static const char from[] = "--unix", to[] = "--headless";

        if (hl && hl[0] == '1' && cl &&
            ios_image_name_is( params->ImagePathName.Buffer, params->ImagePathName.Length / sizeof(WCHAR),
                               "conhost.exe" ))
        {
            for (k = 0; k + (int)sizeof(from) - 1 <= cl_len && at < 0; k++)
            {
                int j;
                for (j = 0; j < (int)sizeof(from) - 1; j++) if (cl[k + j] != (WCHAR)from[j]) break;
                if (j == (int)sizeof(from) - 1) at = k;
            }
            if (at >= 0)
            {
                int add = (int)sizeof(to) - (int)sizeof(from), o = 0;
                WCHAR *nbuf = malloc( (cl_len + add + 1) * sizeof(WCHAR) );   /* leaks once per console, as the other rewrites */

                if (nbuf)
                {
                    for (k = 0; k < at; k++) nbuf[o++] = cl[k];
                    for (k = 0; k < (int)sizeof(to) - 1; k++) nbuf[o++] = (WCHAR)to[k];
                    for (k = at + (int)sizeof(from) - 1; k < cl_len; k++) nbuf[o++] = cl[k];
                    nbuf[o] = 0;
                    params->CommandLine.Buffer = nbuf;
                    params->CommandLine.Length = o * sizeof(WCHAR);
                    params->CommandLine.MaximumLength = params->CommandLine.Length + sizeof(WCHAR);
                    dprintf( 2, "[console] conhost --unix -> --headless (a pipe is not a terminal device; "
                                "MADEIRA_CONHOST_HEADLESS)\n" );
                }
            }
        }
    }

    /* ml526: stamp every accepted spawn on the startup timeline. This is the
     * boundary the coarse phase accounting could not see — steam.exe -> the
     * webhelper spawn was a ~16s block with no internal detail. */
    {
        extern void winios_phase( const char *name );
        char pbuf[160];
        snprintf( pbuf, sizeof(pbuf), "spawn:%s", debugstr_us( &params->ImagePathName ) );
        winios_phase( pbuf );
    }
    madeira_steam_session_log( &params->ImagePathName );

    /* chromium-lean -- see chromium_lean_refuses. The web helper's own rules (below) come first for Steam. */
    if (!ios_image_name_is( params->ImagePathName.Buffer, params->ImagePathName.Length / sizeof(WCHAR), "steamwebhelper.exe" ) &&
        chromium_lean_refuses( getenv( "MADEIRA_CHROMIUM_LEAN" ),   /* 1: a Chromium game starts without its crash reporter processes; unset/0: unchanged */
                               params->CommandLine.Buffer, params->CommandLine.Length / sizeof(WCHAR) ))
    {
        dprintf( 2, "[chromium-lean] crash reporter not started (env.MADEIRA_CHROMIUM_LEAN = 0 starts it)\n" );
        return STATUS_ACCESS_DENIED;
    }

    /* task #34 single-process CEF: the 64GB VA window above the GPU carveout
     * can hold exactly ONE CEF instance's PartitionAlloc pools + one V8
     * sandbox (see virtual_ios.c slot allocator). Force steamwebhelper into
     * Chromium single-process mode so browser/gpu/renderer/utility all run
     * as threads of one pseudo-process, and refuse any --type= child it
     * still tries to spawn (e.g. crashpad-handler) — a second instance
     * would re-init both static PA copies and exhaust the slots. Chromium
     * tolerates a failed crashpad spawn (continues without crash upload). */
    {
        static const char helper[] = "steamwebhelper.exe";
        static const char typesw[] = "--type=";
        const WCHAR *ip = params->ImagePathName.Buffer;
        int ip_len = params->ImagePathName.Length / sizeof(WCHAR);
        int hl = sizeof(helper) - 1, k, j;
        int is_helper = 0;
        for (k = 0; k + hl <= ip_len && !is_helper; k++)
        {
            for (j = 0; j < hl; j++)
            {
                WCHAR c = ip[k + j];
                if (c >= 'A' && c <= 'Z') c += 32;
                if (c != (WCHAR)helper[j]) break;
            }
            if (j == hl) is_helper = 1;
        }
        if (is_helper && ios_webhelper_crashpad_allowed( params->CommandLine.Buffer,
                                                         params->CommandLine.Length / sizeof(WCHAR) ))
        {
            /* ml2210: a 32-bit web helper (cef.win7) ends itself at start when its crash
             * reporter cannot launch ("crash server failed to launch, self-terminating").
             * The handler is a small process in a guest window of its own and never holds
             * the browser's pools. Only exactly --type=crashpad-handler, command line unchanged. */
            dprintf(2, "[proc-gate] ml2210 allowing steamwebhelper --type=crashpad-handler (env.MADEIRA_STEAM_ALLOW_CRASHPAD=1)\n");
            is_helper = 0;
        }
        if (is_helper)
        {
            const WCHAR *cl = params->CommandLine.Buffer;
            int cl_len = params->CommandLine.Length / sizeof(WCHAR);
            int tl = sizeof(typesw) - 1, has_type = 0;
            for (k = 0; k + tl <= cl_len && !has_type; k++)
            {
                for (j = 0; j < tl; j++)
                    if (cl[k + j] != (WCHAR)typesw[j]) break;
                if (j == tl) has_type = 1;
            }
            if (has_type)
            {
                dprintf(2, "[proc-gate] REFUSING steamwebhelper --type= child (single-process mode; task #34)\n");
                return STATUS_ACCESS_DENIED;
            }
            /* Append --single-process to the browser instance's command line.
             * The new buffer intentionally leaks (once per helper launch);
             * RtlDestroyProcessParameters only frees the params block itself. */
            {
                /* ml279: also raise CEF's OWN verbosity.
                 *
                 * Across every run that reached CEF init, cef_log.txt ends on the SAME four
                 * lines -- chrome_main_delegate / process_singleton_win / os_crypt_win /
                 * network_change_notifier_win -- and then goes silent. A consistent stopping
                 * point (not scattered crash sites) says CEF is getting somewhere specific
                 * and dying there, but Chromium's default verbosity only emits WARNING and
                 * ERROR, so whatever it attempts next is simply never written down.
                 *
                 * --enable-logging routes Chromium's logging to the --log-file it already
                 * has, and --v=1 turns on VLOG(1) across the codebase, which covers browser
                 * startup, CefBrowserHost creation and the compositor bring-up -- exactly
                 * the stretch after network_change_notifier that we cannot currently see.
                 * Cheap: one command-line append, no code paths changed, and if CEF dies at
                 * the same place the log now says what it was doing. */
                /* ml281: it must be --enable-logging=FILE, not bare --enable-logging.
                 *
                 * Bare --enable-logging makes Chromium log to STDERR and ignore --log-file.
                 * The verbose output WAS produced -- the user saw it filling a rendered
                 * conhost window in the virtual desktop -- but cef_log.txt received only
                 * the usual 4 WARNING/ERROR lines, so none of it was readable by us. (The
                 * 58 INFO/VERBOSE lines already in that file are all stamped 0428/, from
                 * whatever Windows box this Steam install was copied off.)
                 * --enable-logging=file routes the same output through the --log-file the
                 * command line already carries, which we can pull. */
                /* ml282: add --log-severity=verbose.
                 *
                 * --enable-logging=file --v=1 still produced ONLY 2 WARNING + 2 ERROR lines.
                 * That severity profile is itself the diagnosis: it is exactly
                 * LOGSEVERITY_WARNING, which is a CefSettings field the HOST APP sets, and
                 * CefSettings overrides Chromium's --v. So Steam is capping CEF's logging.
                 *
                 * CEF reads the --log-severity switch when the app leaves log_severity at
                 * LOGSEVERITY_DEFAULT, and Steam's own webhelper command line does NOT pass
                 * one (checked in webhelper.txt), so this may be honoured. If the next run
                 * still shows only WARNING/ERROR then Steam sets log_severity explicitly and
                 * no command line can raise it -- at which point the answer is to capture
                 * the webhelper's STDERR instead, which we know carries the output because it
                 * was visibly filling a rendered conhost window. */
                /* ml287: steer proxy resolution AWAY from the in-process V8 PAC resolver.
                 *
                 * CEF's own verbose trace dies immediately after
                 *   pref_proxy_config_tracker_impl.cc(191) set chrome proxy config service
                 * and the fault is libcef.dll+0x59ef805 calling a pointer into a private
                 * PAGE_READWRITE PartitionAlloc region -- memory nothing ever requested
                 * execute on ([exec-req]: 5 requests, all succeeded, none in that band).
                 *
                 * On Windows Chromium resolves proxies either through WinHTTP or through a
                 * V8-based PAC resolver, and under --single-process that resolver runs
                 * IN-PROCESS. Starting V8 means JIT, which needs executable memory we cannot
                 * grant on iOS -- so a call into a non-executable region right after proxy
                 * setup is exactly what that would look like.
                 *
                 * --no-proxy-server disables proxy resolution outright (Steam connects
                 * directly here), and --winhttp-proxy-resolver forces the WinHTTP path
                 * instead of the V8 one if anything still resolves. Two flags, no code
                 * change: if the webhelper now survives past proxy setup, the diagnosis is
                 * confirmed and V8 is the wall; if it dies identically, V8/PAC is ruled out
                 * and the bad pointer is unrelated to proxying. */
                /* ml297 CORRECTION to the block above: the "private PAGE_READWRITE
                 * PartitionAlloc region" attribution was WRONG. ml293/294 showed those 512MB
                 * regions are FEX's OWN host reservations (all 23 [bigres] requests carry guest
                 * rsp=0/rip=0, two per thread at FEX thread init), and ml294's [vname] map proves
                 * FEXMem_ThreadState is the only NAMED region in that band. The V8/PAC theory was
                 * also refuted: the fault fired 23 times with --no-proxy-server already active.
                 * The flags stay (harmless, and they do force the WinHTTP path), but they are not
                 * the fix and the comment above should not be read as a live diagnosis.
                 *
                 * ml297 NEW TEST -- PartitionAlloc BackupRefPtr.
                 *
                 * ml296 got the deepest run yet (8,616 lines, 230 modules, ZERO 0xc0000005) and
                 * died instead with 0xc000001d = STATUS_ILLEGAL_INSTRUCTION at chrome_elf.dll
                 * +0xd7d70 -- which offline disassembly had already identified as a bare `ud2`,
                 * i.e. Chromium's IMMEDIATE_CRASH(), reached from a CHECK site that loads 0xAA
                 * poison and the string "refcount". That is PartitionAlloc's BackupRefPtr refcount
                 * integrity check. It never appears in cef_log.txt because IMMEDIATE_CRASH traps
                 * without logging, so Chromium's own log can never explain it.
                 *
                 * BRP is a security hardening feature, not a functional requirement, and it is
                 * runtime-gated by the PartitionAllocBackupRefPtr base::Feature. Disabling it
                 * removes the DETECTOR, not whatever corrupts the refcount -- so this is a
                 * diagnostic, not a fix, and if it works the underlying corruption (most likely a
                 * mis-emulated atomic RMW on PA's pool at 0x78xxxxxxxx -- note our atomic probes
                 * only ever fire on faults, so a silently-wrong-but-successful atomic would be
                 * invisible) still has to be found. Both outcomes are informative: surviving past
                 * the ud2 confirms refcount integrity is the wall, while dying identically means
                 * the ud2 is not BRP and the CHECK must be re-identified.
                 *
                 * HAZARD this must avoid: Steam ALREADY passes --disable-features=...,DcheckIsFatal,
                 * ... and Chromium's CommandLine takes the LAST occurrence of a switch. Appending a
                 * second --disable-features= would silently override Steam's whole list and make
                 * DCHECKs fatal, inventing new crashes and corrupting the experiment. So splice
                 * into the existing value instead of adding a switch. */
                /* ml427 (#70 experiment 2): --js-flags=--jitless. Segmentation-
                 * disable (ml426) took effect (cascade absent from cef_log) and
                 * the overflow recurred byte-identical ⇒ segmentation exonerated.
                 * Remaining prime suspect = in-proc renderer/Shared-JS-Context
                 * bring-up. Jitless V8 interprets without runtime codegen: if the
                 * recursion involves V8's JIT under FEX, this bypasses it; if the
                 * overflow persists, V8 codegen is exonerated too. Steam passes
                 * no --js-flags of its own (webhelper.txt cmdline verified), so
                 * appending the switch is collision-free. */
                /* ml437 (#74): --js-flags=--jitless DROPPED. It was an #70-era
                 * experiment variable (ml427/ml429 exonerated it; "drop
                 * whenever"), and ml436 showed the cost: the steamui shared-JS
                 * -context boot sat pre-GetDesiredSteamUIWindows for 15+ min on
                 * an otherwise healthy run — interpreted V8 under emulation is
                 * the prime suspect. Full V8 JIT emits runtime x86 (heavier FEX
                 * compile + tracker traffic, the normal game path) but runs JS
                 * 5-20x faster. Deploy proof = [proc-gate] cmdline-tail echo no
                 * longer showing the flag. */
                /* ml476: --js-flags=--jitless RESTORED — jitless-off is now
                 * HONESTLY CONVICTED by the criterion ml456 set ("if the JS
                 * boot stalls again on a park-free run").  Both jitless-off
                 * runs parked CrBrowserMain in NtWaitForAlertByThreadId
                 * shortly after BrowserReady and stopped writing cef_log
                 * (ml474b +104s, ml475 +4s), while the process stayed alive.
                 * ml475 was park-free in every sense we can currently
                 * measure — zero [bp-lock] timeouts (#80), zero threads
                 * frozen in the JIT pool, and the #81 SEH storm eliminated
                 * (786k faults -> 0) — so the storm was NOT the freeze cause
                 * and V8 JIT itself is the remaining differentiator: every
                 * jitless-ON run kept CEF logging for many minutes and two of
                 * them dialed.  Restoring it also restores the known-good
                 * pool tail budget (the ml455 exhaustion shape).  The #81 fix
                 * stays regardless — it is a real bug worth ~786k kernel
                 * round-trips per run. */
                /* ml509 EXPERIMENT — --num-raster-threads=1 (DIAGNOSTIC, one
                 * variable, revert after verdict). The login surface shows
                 * per-draw-op destination errors: a panel written at a
                 * constant wrong offset (~-550,-97) with its true location
                 * left black, the QR halo displaced independently of the QR
                 * it surrounds, duplicated tile content. Chromium plainly is
                 * NOT COMPUTING what it computes on real Windows, and the
                 * prime suspect class is x86-TSO memory ordering under FEX:
                 * cc's raster->compositor handoff assumes TSO, this port's
                 * FEX history is a string of atomic/ordering bugs (#37 CASPAL,
                 * #49 RX-alias atomics, #71 misaligned CS), and a stale read
                 * of a layer origin produces exactly a coherent constant
                 * offset. Single-threaded raster removes the cross-thread
                 * handoff: corruption gone => concurrency/ordering class
                 * confirmed, hunt moves to FEX TSO; corruption unchanged =>
                 * deterministic miscomputation, --disable-partial-raster is
                 * the next single-variable test. Steam passes no
                 * --num-raster-threads of its own; append is collision-free.
                 * Deploy proof = the [proc-gate] cmdline-tail echo below. */
                /* ml510 EXPERIMENT — --num-raster-threads=1 REVERTED (ml509
                 * verdict: deploy proven by the cmdline echo, corruption
                 * UNCHANGED — worker-vs-worker raster races exonerated; note
                 * the compositor thread still consumed raster output
                 * cross-thread, so ordering was only narrowed, not cleared).
                 * ml509 also closed the pixel-path question for good:
                 * [put-image] caught 11 full 700x440 paints, every one
                 * SRC{0,0,700,440}->DST{0,0,700,440} — GDI transport is sane
                 * and the corruption is already INSIDE the bitmap Chromium
                 * hands us. --disable-threaded-compositing is the strongest
                 * remaining concurrency discriminator: SingleThreadProxy
                 * collapses cc onto one thread. Corruption gone => TSO
                 * ordering convicted, fix moves into FEX. Corruption stays =>
                 * cross-thread ordering essentially out; deterministic
                 * Skia/cc miscomputation under FEX becomes the hunt. */
                /* ml511: --disable-threaded-compositing VOID and reverted —
                 * it did not test ordering, it broke frame production
                 * outright (ONE 700x440 paint all run vs 11, login window
                 * fully black, 3 presents). SingleThreadProxy's composite
                 * scheduling never fires in this environment; CEF windowed
                 * mode effectively requires threaded compositing. No verdict.
                 * ml511 EXPERIMENT = --disable-partial-raster: tiles are
                 * always fully re-rastered instead of reusing previous
                 * content + rastering the changed part. Targets the
                 * stale/duplicated-tile signature directly. Corruption gone
                 * => tile-reuse readback is where stale data enters (memory
                 * ordering on the reuse path). Unchanged => reuse exonerated,
                 * offline FEX TSO audit carries the hunt. */
                /* ml512: --disable-partial-raster REVERTED (ml511 verdict:
                 * deploy proven, corruption unchanged — tile reuse
                 * exonerated). All cheap Chromium-switch discriminators are
                 * now SPENT, each deploy-proven and inert: raster-threads=1
                 * (ml509), threaded-compositing (ml510 VOID — breaks frame
                 * production), partial-raster (ml511). The hunt moved into
                 * FEX: ml512 flips VectorTSOEnabled + MemcpySetTSOEnabled
                 * defaults in the fork (unordered vector/memcpy accesses are
                 * the audited accuracy gap; x86 orders them, FEX did not). */
                /* ml526 (#82 RETEST): jitless is now A/B-able at runtime.
                 *
                 * ml476 restored --jitless because BOTH jitless-off runs parked
                 * CrBrowserMain in NtWaitForAlertByThreadId shortly after
                 * BrowserReady (ml474b +104s, ml475 +4s) and stopped writing
                 * cef_log. ⚠️ Every one of those runs had StikDebug attached and
                 * spinning, which we now know made each trap a round-trip to a
                 * starved debugger — the same overhead that made webhelper
                 * bring-up 89s instead of 9s (b439be6). V8's JIT emits runtime
                 * x86, i.e. MORE trap/compile traffic than anything else in the
                 * process, so it is exactly the workload that overhead punished
                 * hardest. The #82 verdict may not survive its removal.
                 *
                 * Interpreted V8 costs 5-20x on all of Steam's UI JavaScript, so
                 * this is the largest single startup lever we have.
                 * MADEIRA_JITLESS=0 turns it off; default stays ON (unchanged). */
                /* ml2230 (device logs 111-112, Big Picture): CEF's verbose file log (--v=1) writes a line for most
                 * of what the UI does, from the threads that draw it. env.MADEIRA_CEF_VERBOSE=0 leaves Steam's own
                 * logging level (WARNING); default 1 keeps the verbose log, as before. */
                static const char sp_jitless[] = " --single-process --enable-logging=file --v=1 --log-severity=verbose"
                                                 " --no-proxy-server --winhttp-proxy-resolver --js-flags=--jitless";
                static const char sp_jit[]     = " --single-process --enable-logging=file --v=1 --log-severity=verbose"
                                                 " --no-proxy-server --winhttp-proxy-resolver";
                static const char sp_quiet_jitless[] = " --single-process --no-proxy-server --winhttp-proxy-resolver"
                                                       " --js-flags=--jitless";
                static const char sp_quiet_jit[]     = " --single-process --no-proxy-server --winhttp-proxy-resolver";
                const char *jl = getenv( "MADEIRA_JITLESS" );
                const char *cv = getenv( "MADEIRA_CEF_VERBOSE" );   /* 0: Steam's web helper keeps its own log level, no verbose CEF file log */
                int jitless_on = !(jl && jl[0] == '0');
                int verbose_on = !(cv && cv[0] == '0');
                const char *sp = verbose_on ? (jitless_on ? sp_jitless : sp_jit)
                                            : (jitless_on ? sp_quiet_jitless : sp_quiet_jit);
                dprintf(2, "[proc-gate] V8 %s (MADEIRA_JITLESS=%s) rev=ml526\n",
                        jitless_on ? "JITLESS (interpreted)" : "JIT ENABLED — #82 retest",
                        jl ? jl : "unset");
                if (!verbose_on)
                    dprintf(2, "[proc-gate] ml2230 CEF verbose log off (env.MADEIRA_CEF_VERBOSE=0)\n");
                static const char dfs[] = "--disable-features=";
                /* ml426 (#70): + segmentation-platform features. Four CreateBrowser
                 * runs died C00000FD in the CreateResponse→BrowserReady gap, and
                 * cef_log ends mid-segmentation-cascade (segment_result_provider
                 * fail-spiral: no ML models/signals in our env) at the fault
                 * instant every time. The bat-level -cef-disable-features attempt
                 * was IGNORED (Steam only translates known -cef- flags; webhelper
                 * cmdline showed no trace) — this splice is the layer that works.
                 * Feature strings verified present in libcef. One variable per
                 * run: --js-flags=--jitless held in reserve if this fails. */
                static const char brp[] = ",PartitionAllocBackupRefPtr,SegmentationPlatform"
                                          ",OptimizationTargetPrediction,OptimizationHints";
                int sl = (int)strlen( sp );
                int dfl = sizeof(dfs) - 1, bl = sizeof(brp) - 1;
                int df_end = -1;
                {
                    int p, k;
                    for (p = 0; p + dfl <= (int)cl_len; p++)
                    {
                        for (k = 0; k < dfl; k++) if (cl[p + k] != (WCHAR)dfs[k]) break;
                        if (k == dfl)
                        {
                            df_end = p + dfl;
                            while (df_end < (int)cl_len && cl[df_end] != ' ' && cl[df_end] != '"') df_end++;
                            break;
                        }
                    }
                }
                if (df_end < 0) bl = 0;   /* no existing list -> splice nothing, report it */
                WCHAR *nbuf = malloc( (cl_len + bl + sl + 1) * sizeof(WCHAR) );
                if (nbuf)
                {
                    int o = 0;
                    if (bl)
                    {
                        memcpy( nbuf, cl, df_end * sizeof(WCHAR) );
                        o = df_end;
                        for (j = 0; j < bl; j++) nbuf[o++] = (WCHAR)brp[j];
                        memcpy( nbuf + o, cl + df_end, (cl_len - df_end) * sizeof(WCHAR) );
                        o += (int)cl_len - df_end;
                    }
                    else
                    {
                        memcpy( nbuf, cl, cl_len * sizeof(WCHAR) );
                        o = (int)cl_len;
                    }
                    for (j = 0; j < sl; j++) nbuf[o++] = (WCHAR)sp[j];
                    nbuf[o] = 0;
                    params->CommandLine.Buffer = nbuf;
                    params->CommandLine.Length = o * sizeof(WCHAR);
                    params->CommandLine.MaximumLength = params->CommandLine.Length + sizeof(WCHAR);
                    dprintf(2, "[proc-gate] steamwebhelper: injected --single-process + CEF verbosity"
                               " + no-proxy + jitless (switch experiments concluded ml509-ml511);"
                               " BRP+segmentation-disable %s (ml426)\n",
                            bl ? "SPLICED into Steam's existing --disable-features list"
                               : "NOT applied (no --disable-features found -- refusing to add a "
                                 "second one, it would override Steam's list)");
                    /* ml428: ECHO the constructed tail. Two verification channels
                     * failed silently: clang compiles sp[]/brp[] into immediate
                     * stores (invisible to any string search of the binary, old
                     * substrings included), and webhelper.txt truncates the
                     * logged command line right where our appends land. The
                     * jitless experiment's first run was VOIDED by that gap —
                     * every injected-arg experiment from now on is proven by
                     * this line, not by binary greps or Valve's log. */
                    {
                        /* The tail of the redacted line: a value cut by the
                         * tail's start could no longer be recognised. */
                        size_t cap = 2 * (size_t)o + 64, sn = 0;
                        unsigned short *shown = malloc( cap * sizeof(*shown) );
                        char tail[136];
                        int tstart, ti = 0;
                        if (shown)
                        {
                            sn = madeira_redact_line_w( (const unsigned short *)nbuf, (size_t)o, shown, cap );
                            tstart = sn > 128 ? (int)sn - 128 : 0;
                            for (; ti + tstart < (int)sn && ti < 135; ti++)
                                tail[ti] = (char)shown[tstart + ti];
                            free( shown );
                        }
                        tail[ti] = 0;
                        dprintf(2, "[proc-gate] cmdline-tail(ml428): ...%s\n", tail);
                    }
                }
            }
        }
    }

    /* madeira-bcd steam-webhelper-flags: env.MADEIRA_STEAM_CEF_FLAGS -- see steam_webhelper_extra_flags. */
    {
        int cl_len = params->CommandLine.Length / sizeof(WCHAR);
        const char *extra = steam_webhelper_extra_flags( getenv( "MADEIRA_STEAM_CEF_FLAGS" ),   /* switches added to Steam's web helper browser; unset/0: none */
                                                         params->ImagePathName.Buffer, params->ImagePathName.Length / sizeof(WCHAR),
                                                         params->CommandLine.Buffer, cl_len );
        if (extra)
        {
            int n = (int)strlen( extra ), k;
            WCHAR *nbuf = malloc( (cl_len + n + 2) * sizeof(WCHAR) );   /* leaks once per helper start, as below */

            if (nbuf)
            {
                memcpy( nbuf, params->CommandLine.Buffer, cl_len * sizeof(WCHAR) );
                nbuf[cl_len] = ' ';
                for (k = 0; k < n; k++) nbuf[cl_len + 1 + k] = (WCHAR)(unsigned char)extra[k];
                nbuf[cl_len + 1 + n] = 0;
                params->CommandLine.Buffer = nbuf;
                params->CommandLine.Length = (cl_len + 1 + n) * sizeof(WCHAR);
                params->CommandLine.MaximumLength = params->CommandLine.Length + sizeof(WCHAR);
                dprintf( 2, "[steam-cef-flags] env.MADEIRA_STEAM_CEF_FLAGS: appended \"%s\" to steamwebhelper's command line\n", extra );
            }
        }
    }

    /* child-exe-swap: env.MADEIRA_CHILD_SWAP -- see child_swap_spec. Before MADEIRA_CHILD_ARGS, so the
     * arguments and the per-exe settings are those of the program that really starts. */
    {
        const char *from, *to;
        int from_len, to_len, img_len = params->ImagePathName.Length / sizeof(WCHAR), nt_len = path.Length / sizeof(WCHAR);
        int cl_len = params->CommandLine.Length / sizeof(WCHAR), img_at, nt_at, cl_at;

        if (child_swap_spec( getenv( "MADEIRA_CHILD_SWAP" ), &from, &from_len, &to, &to_len ) &&   /* "<path end> > <path end>": start the second program when the first is asked for; unset/0: none */
            (img_at = child_swap_find( params->ImagePathName.Buffer, img_len, from, from_len, 1 )) >= 0 &&
            (nt_at = child_swap_find( path.Buffer, nt_len, from, from_len, 1 )) >= 0)
        {
            int new_img_len = 0, new_nt_len = 0, new_cl_len = 0;
            WCHAR *new_img = child_swap_replace( params->ImagePathName.Buffer, img_len, img_at, from_len, to, to_len, &new_img_len );
            WCHAR *new_nt = child_swap_replace( path.Buffer, nt_len, nt_at, from_len, to, to_len, &new_nt_len );
            WCHAR *new_cl = NULL;
            NTSTATUS found = STATUS_NO_MEMORY;

            cl_at = child_swap_find( params->CommandLine.Buffer, cl_len, from, from_len, 0 );
            if (cl_at >= 0)
                new_cl = child_swap_replace( params->CommandLine.Buffer, cl_len, cl_at, from_len, to, to_len, &new_cl_len );
            if (new_img && new_nt && (new_cl || cl_at < 0))
            {
                FILE_BASIC_INFORMATION basic;
                OBJECT_ATTRIBUTES swap_attr;
                UNICODE_STRING swap_path;

                swap_path.Buffer = new_nt;
                swap_path.Length = new_nt_len * sizeof(WCHAR);
                swap_path.MaximumLength = swap_path.Length + sizeof(WCHAR);
                InitializeObjectAttributes( &swap_attr, &swap_path, OBJ_CASE_INSENSITIVE, 0, 0 );
                found = NtQueryAttributesFile( &swap_attr, &basic );
            }
            if (found)
            {
                dprintf( 2, "[child-swap] %.*s kept: %.*s cannot be started (%08x)\n",
                         from_len, from, to_len, to, (unsigned int)found );
                free( new_img );
                free( new_nt );
                free( new_cl );
            }
            else   /* the three buffers leak once per start, as below */
            {
                params->ImagePathName.Buffer = new_img;
                params->ImagePathName.Length = new_img_len * sizeof(WCHAR);
                params->ImagePathName.MaximumLength = params->ImagePathName.Length + sizeof(WCHAR);
                path.Buffer = new_nt;
                path.Length = new_nt_len * sizeof(WCHAR);
                path.MaximumLength = path.Length + sizeof(WCHAR);
                if (new_cl)
                {
                    params->CommandLine.Buffer = new_cl;
                    params->CommandLine.Length = new_cl_len * sizeof(WCHAR);
                    params->CommandLine.MaximumLength = params->CommandLine.Length + sizeof(WCHAR);
                }
                machine = 0;   /* a machine asked for belonged to the other program: take the new file's */
                dprintf( 2, "[child-swap] env.MADEIRA_CHILD_SWAP: starting %.*s instead of %.*s (= 0 turns it off)\n",
                         to_len, to, from_len, from );
            }
        }
    }

    /* madeira-bcd: env.MADEIRA_CHILD_ARGS -- see child_extra_args. */
    {
        const char *extra = child_extra_args( getenv( "MADEIRA_CHILD_ARGS" ), params->ImagePathName.Buffer,
                                              params->ImagePathName.Length / sizeof(WCHAR) );
        if (extra)
        {
            int cl_len = params->CommandLine.Length / sizeof(WCHAR), n = (int)strlen( extra ), k;
            WCHAR *nbuf = malloc( (cl_len + n + 2) * sizeof(WCHAR) );   /* leaks once per start, as below */

            if (nbuf)
            {
                memcpy( nbuf, params->CommandLine.Buffer, cl_len * sizeof(WCHAR) );
                nbuf[cl_len] = ' ';
                for (k = 0; k < n; k++) nbuf[cl_len + 1 + k] = (WCHAR)(unsigned char)extra[k];
                nbuf[cl_len + 1 + n] = 0;
                params->CommandLine.Buffer = nbuf;
                params->CommandLine.Length = (cl_len + 1 + n) * sizeof(WCHAR);
                params->CommandLine.MaximumLength = params->CommandLine.Length + sizeof(WCHAR);
                dprintf( 2, "[child-args] env.MADEIRA_CHILD_ARGS: appended \"%s\" to the command line\n", extra );
            }
        }
    }


    /* madeira-bcd webview2-no-sandbox: env.MADEIRA_WEBVIEW2_NO_SANDBOX=1 -- see webview2_wants_no_sandbox. */
    {
        static const char nosb[] = " --no-sandbox";
        int cl_len = params->CommandLine.Length / sizeof(WCHAR), n = (int)sizeof(nosb) - 1, k;

        if (webview2_wants_no_sandbox( getenv( "MADEIRA_WEBVIEW2_NO_SANDBOX" ),   /* 1: msedgewebview2.exe starts with --no-sandbox (default: unchanged) */
                                       params->ImagePathName.Buffer, params->ImagePathName.Length / sizeof(WCHAR),
                                       params->CommandLine.Buffer, cl_len ))
        {
            WCHAR *nbuf = malloc( (cl_len + n + 1) * sizeof(WCHAR) );   /* leaks once per start, as above */

            if (nbuf)
            {
                memcpy( nbuf, params->CommandLine.Buffer, cl_len * sizeof(WCHAR) );
                for (k = 0; k < n; k++) nbuf[cl_len + k] = (WCHAR)nosb[k];
                nbuf[cl_len + n] = 0;
                params->CommandLine.Buffer = nbuf;
                params->CommandLine.Length = (cl_len + n) * sizeof(WCHAR);
                params->CommandLine.MaximumLength = params->CommandLine.Length + sizeof(WCHAR);
                dprintf( 2, "[webview2-no-sandbox] env.MADEIRA_WEBVIEW2_NO_SANDBOX=1: appended --no-sandbox to msedgewebview2.exe\n" );
            }
        }
    }

    /* madeira-bcd: a console's conhost.exe starts without a window (see
     * console_headless_cmdline); env.MADEIRA_CONSOLE_WINDOW=1 keeps it. */
    {
        int cl_len = params->CommandLine.Length / sizeof(WCHAR), o = -1;
        WCHAR *nbuf = malloc( (cl_len + 16) * sizeof(WCHAR) );   /* kept when used: leaks once per console, as above */
        const char *window = getenv( "MADEIRA_CONSOLE_WINDOW" );   /* 1: consoles keep their conhost window (default: none, as with CREATE_NO_WINDOW) */

        if (nbuf)
            o = console_headless_cmdline( window, params->ImagePathName.Buffer, params->ImagePathName.Length / sizeof(WCHAR),
                                          params->CommandLine.Buffer, cl_len, nbuf, cl_len + 16 );
        if (o < 0) free( nbuf );
        else
        {
            const RTL_USER_PROCESS_PARAMETERS *own = NtCurrentTeb()->Peb->ProcessParameters;
            static int console_n;

            params->CommandLine.Buffer = nbuf;
            params->CommandLine.Length = o * sizeof(WCHAR);
            params->CommandLine.MaximumLength = params->CommandLine.Length + sizeof(WCHAR);
            if (console_n++ < 16)
                dprintf( 2, "[console] the console of %s starts without a window (conhost --headless, as with "
                            "CREATE_NO_WINDOW; env.MADEIRA_CONSOLE_WINDOW=1 shows it)\n",
                         own ? debugstr_us( &own->ImagePathName ) : "?" );
        }
    }

    /* madeira-bcd: Social Club's Chromium -- see sc_helper_kind. */
    {
        const char *sc = getenv( "MADEIRA_SC_CEF" );
        int kind = (sc && sc[0] == '0') ? SC_NOT_HELPER
                 : sc_helper_kind( params->ImagePathName.Buffer, params->ImagePathName.Length / sizeof(WCHAR),
                                   params->CommandLine.Buffer, params->CommandLine.Length / sizeof(WCHAR) );
        if (kind == SC_CHILD)
        {
            dprintf( 2, "[sc-cef] REFUSING a SocialClubHelper.exe --type= child: its browser runs "
                        "--single-process, one CEF process is all the address space holds "
                        "(env.MADEIRA_SC_CEF=0 allows it)\n" );
            return STATUS_ACCESS_DENIED;
        }
        if (kind == SC_BROWSER)
        {
            const char *jl = getenv( "MADEIRA_JITLESS" );
            const char *extra = getenv( "MADEIRA_SC_CEF_FLAGS" );
            int cl_len = params->CommandLine.Length / sizeof(WCHAR), how = 0, o = -1;
            int cap = cl_len + 160 + (extra ? (int)strlen( extra ) : 0);
            WCHAR *nbuf = malloc( cap * sizeof(WCHAR) );   /* leaks once per launch, as above */

            if (nbuf)
                o = sc_browser_cmdline( params->CommandLine.Buffer, cl_len, !(jl && jl[0] == '0'), extra,
                                        nbuf, cap, &how );
            if (o >= 0)
            {
                char tail[136];
                int tstart = o > 128 ? o - 128 : 0, ti;

                params->CommandLine.Buffer = nbuf;
                params->CommandLine.Length = o * sizeof(WCHAR);
                params->CommandLine.MaximumLength = params->CommandLine.Length + sizeof(WCHAR);
                dprintf( 2, "[sc-cef] SocialClubHelper.exe browser: %s; BackupRefPtr off (%s); V8 %s; %s; "
                            "MADEIRA_SC_CEF_FLAGS %s\n",
                         (how & SC_SINGLE_ADDED) ? "--single-process added" : "already --single-process",
                         (how & SC_BRP_SPLICED) ? "spliced into its --disable-features list"
                                                : "new --disable-features switch",
                         (how & SC_JITLESS_ADDED) ? "--jitless (MADEIRA_JITLESS=0 turns it off)"
                         : (how & SC_JITLESS_MERGED) ? "--jitless put first in MADEIRA_SC_CEF_FLAGS' --js-flags "
                                                       "(Chromium keeps only the last one)"
                         : (how & SC_OWN_JS_FLAGS) ? "flags left as the app set them"
                                                   : "JIT (MADEIRA_JITLESS=0)",
                         (how & SC_NOPROXY_ADDED) ? "--no-proxy-server added" : "its own proxy switch kept",
                         (how & SC_EXTRA_ADDED) ? "appended" : "unset" );
                for (ti = 0; ti + tstart < o && ti < 135; ti++)
                {
                    WCHAR c = nbuf[tstart + ti];
                    tail[ti] = (c >= 0x20 && c < 0x7f) ? (char)c : '?';
                }
                tail[ti] = 0;
                dprintf( 2, "[sc-cef] cmdline-tail: ...%s\n", tail );
            }
            else
            {
                free( nbuf );
                dprintf( 2, "[sc-cef] SocialClubHelper.exe browser: command line NOT rewritten "
                            "(no memory) -- it runs multi-process\n" );
            }
        }
    }

    /* Madeira: the EA app's Chromium -- see ea_cef_kind. Nothing below is read unless env.MADEIRA_EA_CEF is 1. */
    {
        const char *ea = getenv( "MADEIRA_EA_CEF" );
        int kind = (ea && ea[0] == '1' && !ea[1])
                 ? ea_cef_kind( params->ImagePathName.Buffer, params->ImagePathName.Length / sizeof(WCHAR),
                                params->CommandLine.Buffer, params->CommandLine.Length / sizeof(WCHAR) )
                 : EA_NOT_CEF;
        if (kind == EA_CHILD)
        {
            dprintf( 2, "[ea-cef] REFUSING a --type= child of the EA app's Chromium (%s): its browser runs "
                        "--single-process, one CEF process is all the address space holds "
                        "(env.MADEIRA_EA_CEF=0 allows it)\n", debugstr_us( &params->ImagePathName ) );
            return STATUS_ACCESS_DENIED;
        }
        if (kind == EA_BROWSER)
        {
            const char *cmd = getenv( "MADEIRA_EA_CEF_CMDLINE" );
            if (cmd && cmd[0] == '0' && !cmd[1])
                dprintf( 2, "[ea-cef] EADesktop.exe browser: command line left as it is (env.MADEIRA_EA_CEF_CMDLINE=0)\n" );
            else
            {
                const char *jl = getenv( "MADEIRA_JITLESS" );
                const char *extra = getenv( "MADEIRA_EA_CEF_FLAGS" );
                int cl_len = params->CommandLine.Length / sizeof(WCHAR), how = 0, o = -1;
                int cap = cl_len + 160 + (extra ? (int)strlen( extra ) : 0);
                WCHAR *nbuf = malloc( cap * sizeof(WCHAR) );   /* leaks once per launch, as above */

                if (nbuf)
                    o = sc_browser_cmdline( params->CommandLine.Buffer, cl_len, !(jl && jl[0] == '0'), extra,
                                            nbuf, cap, &how );
                if (o >= 0)
                {
                    char tail[136];
                    int tstart = o > 128 ? o - 128 : 0, ti;

                    params->CommandLine.Buffer = nbuf;
                    params->CommandLine.Length = o * sizeof(WCHAR);
                    params->CommandLine.MaximumLength = params->CommandLine.Length + sizeof(WCHAR);
                    for (ti = 0; ti + tstart < o && ti < 135; ti++)
                    {
                        WCHAR c = nbuf[tstart + ti];
                        tail[ti] = (c >= 0x20 && c < 0x7f) ? (char)c : '?';
                    }
                    tail[ti] = 0;
                    dprintf( 2, "[ea-cef] EADesktop.exe browser: %s; BackupRefPtr off (%s); V8 %s; %s; "
                                "MADEIRA_EA_CEF_FLAGS %s\n",
                             (how & SC_SINGLE_ADDED) ? "--single-process added" : "already --single-process",
                             (how & SC_BRP_SPLICED) ? "spliced into its --disable-features list"
                                                    : "new --disable-features switch",
                             (how & SC_JITLESS_ADDED) ? "--jitless (MADEIRA_JITLESS=0 turns it off)"
                             : (how & SC_JITLESS_MERGED) ? "--jitless put first in MADEIRA_EA_CEF_FLAGS' --js-flags "
                                                           "(Chromium keeps only the last one)"
                             : (how & SC_OWN_JS_FLAGS) ? "flags left as the app set them"
                                                       : "JIT (MADEIRA_JITLESS=0)",
                             (how & SC_NOPROXY_ADDED) ? "--no-proxy-server added" : "its own proxy switch kept",
                             (how & SC_EXTRA_ADDED) ? "appended" : "unset" );
                    dprintf( 2, "[ea-cef] cmdline-tail: ...%s\n", tail );
                }
                else
                {
                    free( nbuf );
                    dprintf( 2, "[ea-cef] EADesktop.exe browser: command line NOT rewritten "
                                "(no memory) -- it runs multi-process\n" );
                }
            }
        }
    }
#endif

#ifdef WINE_IOS
    /* madeira-bcd: a child without the JIT pool's variables gets the app's (see
     * ios_env_with); env.MADEIRA_JIT_ENV_INHERIT=0 leaves its environment alone. */
    {
        static const char *const jit_names[] = { "WINE_IOS_JIT_RX", "WINE_IOS_JIT_SIZE", "WINE_IOS_JIT_RW" };
        const char *keep = getenv( "MADEIRA_JIT_ENV_INHERIT" );   /* 0: a child's environment stays as its creator built it */
        unsigned int added = 0;
        SIZE_T len = 0;
        WCHAR *env = (keep && keep[0] == '0') ? NULL
                   : ios_env_with( params->Environment, jit_names, 3, getenv, &len, &added );   /* leaks once per start, as above */

        if (env)
        {
            static int jit_env_n;

            params->Environment = env;
            params->EnvironmentSize = len * sizeof(WCHAR);
            if (jit_env_n++ < 16)
                dprintf( 2, "[jit-env] %s starts without the JIT pool's variables (a service gets its "
                            "environment from the registry): added%s%s%s so its emulator writes code "
                            "through the RW alias (env.MADEIRA_JIT_ENV_INHERIT=0 leaves it)\n",
                         debugstr_us( &params->ImagePathName ), (added & 1) ? " WINE_IOS_JIT_RX" : "",
                         (added & 2) ? " WINE_IOS_JIT_SIZE" : "", (added & 4) ? " WINE_IOS_JIT_RW" : "" );
        }
    }
#endif

    unixdir = get_unix_curdir( params );

    InitializeObjectAttributes( &attr, &path, OBJ_CASE_INSENSITIVE, 0, 0 );
    if ((status = get_pe_file_info( &attr, &nt_name, &unix_name, &file_handle, &pe_info )))
    {
        if (status == STATUS_INVALID_IMAGE_NOT_MZ && !fork_and_exec( &attr, unix_name, unixdir, params ))
        {
            *process_handle_ptr = *thread_handle_ptr = 0;
            memset( info, 0, sizeof(*info) );
            free( unix_name );
            free( nt_name.Buffer );
            return STATUS_SUCCESS;
        }
        goto done;
    }
    if (!machine)
    {
        /* Owner-aware (X3): the SPAWNER's identity decides hybrid-image
         * machine promotion — an x64 child spawning from an aarch64
         * session must not consult the session's main exe. */
        extern int ios_is_arm64ec_cur(void);
        extern const SECTION_IMAGE_INFORMATION *ios_cur_image_info(void);
        machine = pe_info.machine;
        if (ios_is_arm64ec_cur() && pe_info.is_hybrid && machine == IMAGE_FILE_MACHINE_ARM64)
            machine = ios_cur_image_info()->Machine;
    }
#ifdef WINE_IOS
    /* an aarch64 program is refused in an ARM64EC session (see ec_native_child_refuse) */
    {
        const char *ec_conhost = getenv( "MADEIRA_EC_CONHOST" );
        int conhost_on = ec_conhost && ec_conhost[0] == '1' &&
                         ios_image_name_is( params->ImagePathName.Buffer,
                                            params->ImagePathName.Length / sizeof(WCHAR), "conhost.exe" );

        if (!conhost_on && ec_native_child_refuse( is_arm64ec(), getenv( "MADEIRA_EC_NATIVE_CHILD" ), machine ))
        {
            dprintf(2, "[proc-gate] ml2280 REFUSING spawn of %s (an aarch64 program in an ARM64EC session: "
                    "the session's ntdll loads the emulator into it and its threads have no CPU area, so it "
                    "would crash; start this game in the Wine desktop; env.MADEIRA_EC_NATIVE_CHILD=1 starts it)\n",
                    debugstr_us( &params->ImagePathName ));
            status = STATUS_ACCESS_DENIED;
            goto done;
        }
    }
#endif
#ifdef WINE_IOS
    /* a 32-bit child is about to need a guest window (see ios_wow_session_arm) */
    if (machine == IMAGE_FILE_MACHINE_I386 && !(pe_info.image_flags & IMAGE_FLAGS_ComPlusNativeReady))
        ios_wow_session_arm();
#endif
    if (!(startup_info = create_startup_info( attr.ObjectName, process_flags, params, &pe_info, &startup_info_size )))
        goto done;
    env_size = get_env_size( params, &winedebug );

    if ((status = wine_server_alloc_object_attributes( process_attr, &objattr, &attr_len ))) goto done;

    if ((status = alloc_handle_list( handles_attr, &handles, &handles_size )))
    {
        free( objattr );
        goto done;
    }

    if ((status = alloc_handle_list( jobs_attr, &jobs, &jobs_size )))
    {
        free( objattr );
        free( handles );
        goto done;
    }

    /* create the socket for the new process */

    if (socketpair( PF_UNIX, SOCK_STREAM, 0, socketfd ) == -1)
    {
        status = STATUS_TOO_MANY_OPENED_FILES;
        free( objattr );
        free( handles );
        free( jobs );
        goto done;
    }
#ifdef SO_PASSCRED
    else
    {
        int enable = 1;
        setsockopt( socketfd[0], SOL_SOCKET, SO_PASSCRED, &enable, sizeof(enable) );
    }
#endif

    wine_server_send_fd( socketfd[1] );

    /* create the process on the server side */

    SERVER_START_REQ( new_process )
    {
        req->token          = wine_server_obj_handle( token );
        req->debug          = wine_server_obj_handle( debug );
        req->parent_process = wine_server_obj_handle( parent );
        req->flags          = process_flags;
        req->socket_fd      = socketfd[1];
        req->access         = process_access;
        req->machine        = machine;
        req->info_size      = startup_info_size;
        req->handles_size   = handles_size;
        req->jobs_size      = jobs_size;
        wine_server_add_data( req, objattr, attr_len );
        wine_server_add_data( req, handles, handles_size );
        wine_server_add_data( req, jobs, jobs_size );
        wine_server_add_data( req, startup_info, startup_info_size );
        wine_server_add_data( req, params->Environment, env_size );
        if (!(status = wine_server_call( req )))
        {
            process_handle = wine_server_ptr_handle( reply->handle );
            process_id     = reply->pid;
        }
        process_info = wine_server_ptr_handle( reply->info );
    }
    SERVER_END_REQ;
    close( socketfd[1] );
    free( objattr );
    free( handles );
    free( jobs );

    if (status)
    {
        switch (status)
        {
        case STATUS_INVALID_IMAGE_WIN_64:
            ERR( "64-bit application %s not supported in 32-bit prefix\n", debugstr_us(&path) );
            break;
        case STATUS_INVALID_IMAGE_FORMAT:
            ERR( "%s not supported on this installation (machine %04x)\n",
                 debugstr_us(&path), pe_info.machine );
            break;
        }
        goto done;
    }

    if ((status = wine_server_alloc_object_attributes( thread_attr, &objattr, &attr_len ))) goto done;

    SERVER_START_REQ( new_thread )
    {
        req->process    = wine_server_obj_handle( process_handle );
        req->access     = thread_access;
        req->flags      = thread_flags;
        req->request_fd = -1;
        wine_server_add_data( req, objattr, attr_len );
        if (!(status = wine_server_call( req )))
        {
            thread_handle = wine_server_ptr_handle( reply->handle );
            thread_id     = reply->tid;
        }
    }
    SERVER_END_REQ;
    free( objattr );
    if (status) goto done;

    /* create the child process */

    if ((status = spawn_process( params, socketfd[0], unixdir, winedebug, &pe_info ))) goto done;

    close( socketfd[0] );
    socketfd[0] = -1;

    /* wait for the new process info to be ready */

#ifdef WINE_IOS
    {
        /* All pseudo-processes share one address space. A child whose main image can
         * only run at the fixed base this process holds waits for this process to exit
         * (ios_exe_win_wait_for_handoff), so its start-up cannot complete while we
         * block here. Return to the caller instead: the usual next step for such a
         * program is to exit, which hands the base over. */
        extern int ios_exe_win_handoff_waits_on( void *peb );
        LARGE_INTEGER poll;
        BOOL handed_off = FALSE;

        poll.QuadPart = -50 * 10000;   /* 50 ms */
        while (NtWaitForSingleObject( process_info, FALSE, &poll ) == STATUS_TIMEOUT)
        {
            if (ios_exe_win_handoff_waits_on( NtCurrentTeb()->Peb ))
            {
                handed_off = TRUE;
                break;
            }
        }
        if (handed_off)
        {
            dprintf( 2, "[exe-window] the new process is waiting for this process's fixed base; "
                     "returning from process creation without waiting for its start-up\n" );
            success = TRUE;
            status = STATUS_SUCCESS;
            ios_exe_win_arm_end_parent();
        }
        else
        {
            SERVER_START_REQ( get_new_process_info )
            {
                req->info = wine_server_obj_handle( process_info );
                wine_server_call( req );
                success = reply->success;
                status = reply->exit_code;
            }
            SERVER_END_REQ;
        }
    }
#else
    NtWaitForSingleObject( process_info, FALSE, NULL );
    SERVER_START_REQ( get_new_process_info )
    {
        req->info = wine_server_obj_handle( process_info );
        wine_server_call( req );
        success = reply->success;
        status = reply->exit_code;
    }
    SERVER_END_REQ;
#endif

    if (!success)
    {
        if (!status) status = STATUS_INTERNAL_ERROR;
        goto done;
    }

    TRACE( "%s pid %04x tid %04x handles %p/%p\n", debugstr_us(&path),
           process_id, thread_id, process_handle, thread_handle );

    /* update output attributes */

    for (i = 0; i < attr_count; i++)
    {
        switch (ps_attr->Attributes[i].Attribute)
        {
        case PS_ATTRIBUTE_CLIENT_ID:
        {
            CLIENT_ID id = make_client_id( process_id, thread_id );
            SIZE_T size = min( ps_attr->Attributes[i].Size, sizeof(id) );
            memcpy( ps_attr->Attributes[i].ValuePtr, &id, size );
            if (ps_attr->Attributes[i].ReturnLength) *ps_attr->Attributes[i].ReturnLength = size;
            break;
        }
        case PS_ATTRIBUTE_IMAGE_INFO:
        {
            SECTION_IMAGE_INFORMATION info;
            SIZE_T size = min( ps_attr->Attributes[i].Size, sizeof(info) );
            virtual_fill_image_information( &pe_info, &info );
            memcpy( ps_attr->Attributes[i].ValuePtr, &info, size );
            if (ps_attr->Attributes[i].ReturnLength) *ps_attr->Attributes[i].ReturnLength = size;
            break;
        }
        case PS_ATTRIBUTE_TEB_ADDRESS:
        default:
            if (!(ps_attr->Attributes[i].Attribute & PS_ATTRIBUTE_INPUT))
                FIXME( "unhandled output attribute %lx\n", ps_attr->Attributes[i].Attribute );
            break;
        }
    }
    *process_handle_ptr = process_handle;
    *thread_handle_ptr = thread_handle;
    process_handle = thread_handle = 0;
    status = STATUS_SUCCESS;

done:
    if (file_handle) NtClose( file_handle );
    if (process_info) NtClose( process_info );
    if (process_handle) NtClose( process_handle );
    if (thread_handle) NtClose( thread_handle );
    if (socketfd[0] != -1) close( socketfd[0] );
    if (unixdir != -1) close( unixdir );
    free( startup_info );
    free( winedebug );
    free( unix_name );
    free( nt_name.Buffer );
    return status;
}


#ifdef WINE_IOS
/******************************************************************************
 * iOS-Madeira ml661: REAL BOUNDED x64 UNWIND (.pdata / UNWIND_INFO)
 *
 * WHY THIS REPLACES THE TWO THINGS WE HAD.
 *
 * 1. ml660's stack scan is a CALL-validated *heuristic*. It walks raw qwords and
 *    keeps the ones with a CALL in front. That turns address soup into something
 *    readable, but it cannot separate a live frame from a dead one, so it can
 *    never name "the caller".
 *
 * 2. FEX's callret buffer is NOT an unwind stack. It is a return-address
 *    PREDICTOR, and its "used=N entries" is occupancy/history, not N live
 *    frames. Proof from the Book of the Dead ml660 run: its top entry was
 *    UnityPlayer+0x1162463 — the return address of the `call
 *    IsProcessorFeaturePresent` that had ALREADY COMPLETED two instructions
 *    before the fatal `int 0x29`. Guest calls and returns are not guaranteed to
 *    balance there. Anything read out of it is a lead, never a frame.
 *
 * So: walk the real x64 unwind metadata instead. Diagnostic only — this never
 * changes control flow, it only prints.
 *
 * BOUNDS (every one of these exists because an unwinder that runs away inside a
 * dying process turns a diagnosable crash into a hang or a second fault):
 *   - at most IOS_UNW_MAX frames
 *   - RSP must strictly INCREASE every frame (x64 stacks grow down)
 *   - RSP must stay inside the window we started in
 *   - every read goes through mach_vm_read_overwrite, so unmapped metadata ends
 *     the walk instead of faulting us
 *   - a repeated PC or a repeated RSP ends the walk
 *
 * ⚠️ The stack window is derived from the entry RSP plus a fixed span, not from
 * the guest TEB — a pseudo-process does not give us a trustworthy stack base
 * here. It bounds the walk; it is not a claim about the real stack extent.
 */
#define IOS_UNW_MAX 32
#define IOS_UNW_STACK_SPAN (8ULL * 1024 * 1024)

static int ios_unw_read( uint64_t addr, void *buf, unsigned int len )
{
    mach_vm_size_t got = 0;
    if (!addr || addr < 0x10000ULL || addr >= 0x800000000000ULL) return 0;
    if (mach_vm_read_overwrite( mach_task_self(), (mach_vm_address_t)addr,
                                len, (mach_vm_address_t)buf, &got ) != KERN_SUCCESS)
        return 0;
    return got == len;
}

static int ios_unw_rd32( uint64_t a, unsigned int *v ) { return ios_unw_read( a, v, 4 ); }
static int ios_unw_rd64( uint64_t a, uint64_t *v )     { return ios_unw_read( a, v, 8 ); }

/* Locate the RUNTIME_FUNCTION covering `rva` in module `base`. Returns 1 and
 * fills *rf (3 dwords) on success; 0 means "no entry" == leaf function. */
static int ios_unw_find_rf( uint64_t base, unsigned int rva, unsigned int rf[3] )
{
    unsigned int e_lfanew = 0, pdata_rva = 0, pdata_size = 0;
    unsigned short magic = 0;
    int lo, hi;

    if (!ios_unw_rd32( base + 0x3c, &e_lfanew ) || e_lfanew < 0x40 || e_lfanew > 0x1000) return 0;
    if (!ios_unw_read( base + e_lfanew + 0x18, &magic, 2 ) || magic != 0x20b) return 0; /* PE32+ only */
    /* data directory 3 = IMAGE_DIRECTORY_ENTRY_EXCEPTION; dir[0] sits at +0x88 */
    if (!ios_unw_rd32( base + e_lfanew + 0x88 + 3 * 8,     &pdata_rva  )) return 0;
    if (!ios_unw_rd32( base + e_lfanew + 0x88 + 3 * 8 + 4, &pdata_size )) return 0;
    if (!pdata_rva || pdata_size < 12) return 0;

    lo = 0; hi = (int)(pdata_size / 12) - 1;
    while (lo <= hi)
    {
        int mid = lo + (hi - lo) / 2;
        unsigned int e[3];
        if (!ios_unw_read( base + pdata_rva + (unsigned int)mid * 12, e, 12 )) return 0;
        if (rva < e[0])      hi = mid - 1;
        else if (rva >= e[1]) lo = mid + 1;
        else { rf[0] = e[0]; rf[1] = e[1]; rf[2] = e[2]; return 1; }
    }
    return 0;
}

/* Undo one frame. On entry *rsp/regs describe the frame at `pc`; on success they
 * describe the caller and *ret_pc is its PC. Returns 0 if the frame cannot be
 * decoded (caller should stop). */
static int ios_unw_step( uint64_t base, uint64_t pc, uint64_t *rsp, uint64_t regs[16], uint64_t *ret_pc,
                         uint64_t *fn_start, uint64_t *fn_end )
{
    unsigned int rf[3];
    unsigned int rva = (unsigned int)(pc - base);
    unsigned int off_in_func;
    uint64_t frame_base;
    int chain_guard = 0;

    if (fn_start) *fn_start = 0;
    if (fn_end)   *fn_end   = 0;
    if (!ios_unw_find_rf( base, rva, rf ))
    {
        /* Leaf: nothing pushed, return address sits at [rsp]. */
        if (!ios_unw_rd64( *rsp, ret_pc )) return 0;
        *rsp += 8;
        return 1;
    }

    off_in_func = rva - rf[0];
    if (fn_start) *fn_start = base + rf[0];
    if (fn_end)   *fn_end   = base + rf[1];
again:
    {
        unsigned char ui[4];
        unsigned char codes[2 * 256];
        unsigned short u16 = 0;
        unsigned int u32 = 0;
        int n, i;

        if (!ios_unw_read( base + rf[2], ui, 4 )) return 0;
        if ((ui[0] & 0x7) != 1) return 0;                 /* version must be 1 */
        n = ui[2];                                         /* CountOfCodes */
        if (n > 256) return 0;
        if (n && !ios_unw_read( base + rf[2] + 4, codes, (unsigned int)n * 2 )) return 0;

        /* Frame base: with a frame register the prologue has already established
         * it, so it is authoritative; without one, RSP past the prologue IS it. */
        if (ui[3] & 0xf) frame_base = regs[ui[3] & 0xf] - (uint64_t)((ui[3] >> 4) & 0xf) * 16;
        else             frame_base = *rsp;

        for (i = 0; i < n; )
        {
            unsigned char coff = codes[i * 2];
            unsigned char op   = codes[i * 2 + 1] & 0xf;
            unsigned char info = (codes[i * 2 + 1] >> 4) & 0xf;
            int adv = 1;

            /* Codes are sorted by descending prologue offset. Anything the CPU
             * has not executed yet must not be undone. */
            if (op == 1) adv = (info == 0) ? 2 : 3;
            else if (op == 4 || op == 8) adv = 2;
            else if (op == 5 || op == 9) adv = 3;

            /* An operand slot we never read is a truncated/garbage UNWIND_INFO.
             * Stop rather than read past the codes we actually fetched. */
            if (i + adv > n) return 0;

            /* Codes are sorted by descending prologue offset. Anything the CPU
             * has not executed yet must not be undone. */
            if (coff > off_in_func) { i += adv; continue; }

            memcpy( &u16, &codes[(i + 1) * 2], 2 );
            if (adv >= 3) memcpy( &u32, &codes[(i + 1) * 2], 4 );

            switch (op)
            {
            case 0: /* UWOP_PUSH_NONVOL */
                if (!ios_unw_rd64( *rsp, &regs[info] )) return 0;
                *rsp += 8;
                break;
            case 1: /* UWOP_ALLOC_LARGE */
                if (info == 0) *rsp += (uint64_t)u16 * 8;
                else           *rsp += (uint64_t)u32;
                break;
            case 2: /* UWOP_ALLOC_SMALL */
                *rsp += (uint64_t)info * 8 + 8;
                break;
            case 3: /* UWOP_SET_FPREG */
                *rsp = frame_base;
                break;
            case 4: /* UWOP_SAVE_NONVOL */
                ios_unw_rd64( frame_base + (uint64_t)u16 * 8, &regs[info] );
                break;
            case 5: /* UWOP_SAVE_NONVOL_FAR */
                ios_unw_rd64( frame_base + (uint64_t)u32, &regs[info] );
                break;
            case 8: case 9: break;                         /* XMM saves: no RSP effect */
            case 10:                                       /* UWOP_PUSH_MACHFRAME  */
                if (info) *rsp += 8;
                if (!ios_unw_rd64( *rsp, ret_pc )) return 0;
                if (!ios_unw_rd64( *rsp + 24, rsp )) return 0;
                return 1;
            default: break;                                /* 6/7 carry no RSP effect here */
            }
            i += adv;
        }

        /* UNW_FLAG_CHAININFO: the real unwind data continues in a parent entry. */
        if ((ui[0] >> 3) & 0x4)
        {
            unsigned int pad = (unsigned int)((n + 1) & ~1);
            unsigned int par[3];
            if (++chain_guard > 8) return 0;
            if (!ios_unw_read( base + rf[2] + 4 + pad * 2, par, 12 )) return 0;
            rf[0] = par[0]; rf[1] = par[1]; rf[2] = par[2];
            if (rva < rf[0] || rva >= rf[1]) off_in_func = 0xffffffffu; /* apply all parent codes */
            goto again;
        }
    }

    if (!ios_unw_rd64( *rsp, ret_pc )) return 0;
    *rsp += 8;
    return 1;
}

/* iOS-Madeira ml663: [runtime-info] — the MSVCRT inherited-fd blob.
 *
 * Layout (x64):  DWORD count; BYTE flags[count]; HANDLE handles[count];
 * UCRT's lowio init consumes this BEFORE it consults GetStdHandle. If it finds
 * entries here it stores their handles into __pioinfo[fd].osfhnd, and the
 * std-handle loop then takes its "already inherited" branch, which ORs FTEXT
 * and NEVER sets FOPEN. A stream whose fd lacks FOPEN is invalidated to
 * _file = -1 at stdio init -- which is exactly the state Book of the Dead dies
 * on. So a malformed blob here reproduces the failure precisely.
 *
 * Logged at BOTH ends of the handoff so a good-parent/bad-child result
 * separates "the producer is wrong" from "our serialisation is wrong". */
void ios_dump_runtime_info( const char *when, const void *buf, unsigned int len )
{
    const unsigned char *b = buf;
    unsigned int count = 0, need, hash = 2166136261u, i, n;

    if (!b || !len)
    {
        dprintf( 2, "[runtime-info] ml663 %s EMPTY (len=%u) -> UCRT takes the GetStdHandle path\n",
                 when, len );
        return;
    }
    n = len > 4096 ? 4096 : len;
    for (i = 0; i < n; i++) { hash ^= b[i]; hash *= 16777619u; }
    if (len >= 4) memcpy( &count, b, 4 );
    need = 4 + count + count * 8;
    dprintf( 2, "[runtime-info] ml663 %s len=%u count=%u needs=%u %s hash=0x%08x\n",
             when, len, count, need,
             (need <= len) ? "OK" : "*** TOO SHORT FOR ITS OWN CLAIM ***", hash );
    if (count > 1024 || need > len) return;
    for (i = 0; i < 3 && i < count; i++)
    {
        unsigned char fl = b[4 + i];
        uint64_t h = 0;
        memcpy( &h, b + 4 + count + i * 8, 8 );
        dprintf( 2, "[runtime-info] ml663 %s   fd%u flags=0x%02x FOPEN=%d handle=%llx\n",
                 when, i, fl, !!(fl & 0x01), (unsigned long long)h );
    }
}

/* iOS-Madeira ml662: [std-handles] — the thing we have NEVER logged.
 *
 * Book of the Dead dies inside UCRT `_isatty(fd)` on a descriptor that is
 * neither valid nor -2. `_isatty` TOLERATES -2 (the documented "no handle"
 * sentinel) and returns quietly; it only fast-fails on fd<0 (other than -2) or
 * fd >= _nhandle. So the guest CRT is holding a stream fd we gave it no way to
 * form correctly — and we have no visibility at all into what standard handles
 * a pseudo-process actually receives. Every process gets this line now.
 *
 * Deliberately NOT a fix: converting a bad fd to -2 would satisfy the CRT
 * invariant while leaving initialisation broken and hiding the real defect. */
void ios_dump_std_handles_ex( const char *when, void *peb, HANDLE hin, HANDLE hout,
                              HANDLE herr, HANDLE console )
{
    static const struct { DWORD access; const char *nm; } S[] = {
        { FILE_READ_DATA,  "stdin " }, { FILE_WRITE_DATA, "stdout" },
        { FILE_WRITE_DATA, "stderr" } };
    int i;

    dprintf( 2, "[std-handles] ml662 %s peb=%p console=%p\n", when, peb, (void *)console );
    for (i = 0; i < 3; i++)
    {
        HANDLE h = (i == 0) ? hin : (i == 1) ? hout : herr;
        int fd = -1;
        NTSTATUS st = STATUS_INVALID_HANDLE;

        if (h) st = wine_server_handle_to_fd( h, S[i].access, &fd, NULL );
        dprintf( 2, "[std-handles] ml662 %s   %s handle=%p%s%s -> %s fd=%d\n",
                 when, S[i].nm, (void *)h,
                 h ? "" : " (NULL => CRT should store -2, which _isatty tolerates)",
                 (h && ((UINT_PTR)h & 1)) ? " CONSOLE-marked" : "",
                 st ? "FAILED" : "ok", fd );
        if (!st && fd != -1) close( fd );
    }
}

void ios_dump_std_handles( const char *when )
{
    PEB *peb = NtCurrentTeb() ? NtCurrentTeb()->Peb : NULL;
    RTL_USER_PROCESS_PARAMETERS *pp = peb ? peb->ProcessParameters : NULL;
    if (!pp) { dprintf( 2, "[std-handles] ml662 %s peb=%p NO ProcessParameters\n", when, (void *)peb ); return; }
    ios_dump_std_handles_ex( when, peb, pp->hStdInput, pp->hStdOutput, pp->hStdError, pp->ConsoleHandle );
}

/* ml662: dump a small window at a recovered pointer. Bounded + mach-read, so a
 * garbage register costs a line of output, never a fault. */
static void ios_unw_peek( const char *tag, const char *what, uint64_t addr )
{
    unsigned char b[32];
    if (!ios_unw_read( addr, b, sizeof(b) )) return;
    dprintf( 2, "[unwind] %s ml662   %s=%llx: "
             "%02x%02x%02x%02x %02x%02x%02x%02x %02x%02x%02x%02x %02x%02x%02x%02x "
             "%02x%02x%02x%02x %02x%02x%02x%02x %02x%02x%02x%02x %02x%02x%02x%02x\n",
             tag, what, (unsigned long long)addr,
             b[0],b[1],b[2],b[3],    b[4],b[5],b[6],b[7],
             b[8],b[9],b[10],b[11],  b[12],b[13],b[14],b[15],
             b[16],b[17],b[18],b[19],b[20],b[21],b[22],b[23],
             b[24],b[25],b[26],b[27],b[28],b[29],b[30],b[31] );
}

/* ml662: resolve the RIP-relative GLOBALS a small function reads.
 *
 * Why this is general and not a per-app hack: `cmp/mov r32, [rip+disp32]` is a
 * fixed 6-byte encoding (opcode, modrm with mod=00 rm=101, disp32), so the
 * target resolves exactly with no length decoder. Any bounds/limit global a
 * validating CRT routine compares against shows up this way. In the Book of the
 * Dead chain this is what exposes UCRT's `_nhandle` — an ordinary fd=1 still
 * fast-fails inside _isatty if `_nhandle` is wrongly 0, and nothing else we
 * print can tell those two worlds apart. */
static void ios_unw_globals( const char *tag, uint64_t fn_start, uint64_t fn_end, int *budget )
{
    unsigned char code[192];
    unsigned int len = (unsigned int)(fn_end - fn_start);
    unsigned int i;
    int per_frame = 0;

    if (fn_end <= fn_start) return;
    if (len > sizeof(code)) len = sizeof(code);
    if (len < 6 || !ios_unw_read( fn_start, code, len )) return;

    for (i = 0; i + 7 <= len && per_frame < 4 && *budget > 0; i++)
    {
        unsigned char op = code[i], modrm = code[i + 1];
        int disp, ilen;
        uint64_t tgt;
        unsigned int v = 0;
        uint64_t pv = 0;

        if (op == 0x48 && code[i + 1] == 0x8D)          /* ml663: REX.W LEA r64,[rip+d32] */
        {
            modrm = code[i + 2];
            if ((modrm & 0xC7) != 0x05) continue;
            memcpy( &disp, &code[i + 3], 4 );
            ilen = 7;
        }
        else if (op == 0x39 || op == 0x3B || op == 0x8B || op == 0x89)
        {
            if ((modrm & 0xC7) != 0x05) continue;       /* mod=00 rm=101 => RIP-relative */
            memcpy( &disp, &code[i + 2], 4 );
            ilen = 6;
        }
        else continue;

        tgt = fn_start + i + ilen + (int64_t)disp;
        if (!ios_unw_read( tgt, &v, 4 )) continue;
        dprintf( 2, "[unwind] %s ml662   global @+0x%02x -> %llx = 0x%08x (%d)\n",
                 tag, i, (unsigned long long)tgt, v, (int)v );
        per_frame++; (*budget)--;

        /* ml663: follow ONE pointer level. A validating routine's bounds live in
         * a scalar; its TABLE lives behind a pointer. UCRT's __pioinfo is the
         * case that matters here — _isatty indexes it to read the FOPEN bit,
         * and that bit is the difference between a usable stream and the -1 we
         * are dying on. */
        if (ios_unw_rd64( tgt, &pv ) && pv >= 0x10000ULL && pv < 0x800000000000ULL && !(pv & 7))
        {
            int e;
            unsigned char blk[0xC0];
            if (!ios_unw_read( pv, blk, sizeof(blk) )) continue;
            /* ml664: print the RAW bytes too. Last run this block was printed
             * ONLY through the lowio interpretation, so when the followed
             * pointer was __piob[1] (-> the stdout FILE) the real contents were
             * discarded and shown as nonsense lowio fields. Raw first, then the
             * interpretation: 0xC0 bytes covers two 0x58-stride UCRT streams,
             * i.e. _iob[1] AND _iob[2] in one dump. */
            {
                int rw;
                for (rw = 0; rw < 0xC0; rw += 32)
                    dprintf( 2, "[unwind] %s ml664     raw +0x%02x: "
                             "%02x%02x%02x%02x %02x%02x%02x%02x %02x%02x%02x%02x %02x%02x%02x%02x "
                             "%02x%02x%02x%02x %02x%02x%02x%02x %02x%02x%02x%02x %02x%02x%02x%02x\n",
                             tag, rw,
                             blk[rw+0],blk[rw+1],blk[rw+2],blk[rw+3],     blk[rw+4],blk[rw+5],blk[rw+6],blk[rw+7],
                             blk[rw+8],blk[rw+9],blk[rw+10],blk[rw+11],   blk[rw+12],blk[rw+13],blk[rw+14],blk[rw+15],
                             blk[rw+16],blk[rw+17],blk[rw+18],blk[rw+19], blk[rw+20],blk[rw+21],blk[rw+22],blk[rw+23],
                             blk[rw+24],blk[rw+25],blk[rw+26],blk[rw+27], blk[rw+28],blk[rw+29],blk[rw+30],blk[rw+31] );
                /* If this pointer is a UCRT __piob entry, these are streams. */
                for (rw = 0; rw + 0x58 <= 0xC0; rw += 0x58)
                {
                    int fl, fi;
                    memcpy( &fl, &blk[rw + 0x14], 4 );
                    memcpy( &fi, &blk[rw + 0x18], 4 );
                    dprintf( 2, "[unwind] %s ml664     if-stream @+0x%02x: _flags=0x%08x _file=%d%s\n",
                             tag, rw, fl, fi,
                             fi == -2 ? "  (-2 = UCRT 'no handle', _isatty TOLERATES)" :
                             fi == -1 ? "  (-1 = CLOSED/invalid, _isatty FAST-FAILS)" : "" );
                }
            }
            /* Interpreted with the UCRT lowio layout: 0x40 stride, osfhnd@+0x28,
             * osfile@+0x38. That layout is an MSVC ABI constant shared by every
             * statically-linked-UCRT binary, not a fact about this game. If the
             * pointer is not __pioinfo the numbers are meaningless -- hence the
             * explicit "if lowio" label. */
            for (e = 0; e < 3; e++)
            {
                uint64_t osfhnd;
                unsigned char osfile;
                memcpy( &osfhnd, &blk[e * 0x40 + 0x28], 8 );
                osfile = blk[e * 0x40 + 0x38];
                dprintf( 2, "[unwind] %s ml663     if-lowio fd%d: osfhnd=%llx osfile=0x%02x "
                         "FOPEN=%d FDEV=%d FPIPE=%d FTEXT=%d\n", tag, e,
                         (unsigned long long)osfhnd, osfile,
                         !!(osfile & 0x01), !!(osfile & 0x40), !!(osfile & 0x08), !!(osfile & 0x80) );
            }
        }
        i += ilen - 1;
    }
}

/* Print the bounded unwind. `regs` is FEX's greg file (RAX,RCX,RDX,RBX,RSP,RBP,RSI,RDI,R8..R15). */
static void ios_unwind_dump( uint64_t rip, const uint64_t *gregs, const char *tag )
{
    extern unsigned long long ios_jit_module_base_for_va( unsigned long long va, unsigned long long *size_out );
    uint64_t regs[16], rsp, pc, lo, hi, prev_pc = 0, prev_rsp = 0;
    int frame, glob_budget = 8, peek_budget = 10;
    static const struct { int idx; const char *nm; } NV[] = {
        { 3, "rbx" }, { 5, "rbp" }, { 6, "rsi" }, { 7, "rdi" },
        { 12, "r12" }, { 13, "r13" }, { 14, "r14" }, { 15, "r15" } };

    for (frame = 0; frame < 16; frame++) regs[frame] = gregs[frame];
    rsp = regs[4];
    pc  = rip;
    lo  = rsp;
    hi  = rsp + IOS_UNW_STACK_SPAN;

    dprintf( 2, "[unwind] %s ml661 begin rip=%llx rsp=%llx window=[%llx..%llx) max=%d\n",
             tag, (unsigned long long)pc, (unsigned long long)rsp,
             (unsigned long long)lo, (unsigned long long)hi, IOS_UNW_MAX );

    for (frame = 0; frame < IOS_UNW_MAX; frame++)
    {
        unsigned long long msz = 0;
        unsigned long long mbase = ios_jit_module_base_for_va( pc, &msz );
        const char *mname = "?";
        uint64_t next_pc = 0, fn_start = 0, fn_end = 0;

        if (mbase)
        {
            unsigned char hdr[2];
            unsigned int e_lf = 0, exp_rva = 0, name_rva = 0;
            static char nb[64];
            if (ios_unw_read( mbase, hdr, 2 ) && hdr[0] == 'M' && hdr[1] == 'Z')
            {
                mname = "(exe)";
                if (ios_unw_rd32( mbase + 0x3c, &e_lf ) && e_lf < 0x1000 &&
                    ios_unw_rd32( mbase + e_lf + 0x88, &exp_rva ) && exp_rva && exp_rva < msz &&
                    ios_unw_rd32( mbase + exp_rva + 0x0c, &name_rva ) && name_rva && name_rva < msz &&
                    ios_unw_read( mbase + name_rva, nb, sizeof(nb) - 1 ))
                { nb[sizeof(nb) - 1] = 0; mname = nb; }
            }
            dprintf( 2, "[unwind] %s ml661 #%02d pc=%llx rsp=%llx  %.40s+0x%llx\n",
                     tag, frame, (unsigned long long)pc, (unsigned long long)rsp,
                     mname, (unsigned long long)(pc - mbase) );
        }
        else
        {
            dprintf( 2, "[unwind] %s ml661 #%02d pc=%llx rsp=%llx  <no module — STOP>\n",
                     tag, frame, (unsigned long long)pc, (unsigned long long)rsp );
            break;
        }

        if (!ios_unw_step( mbase, pc, &rsp, regs, &next_pc, &fn_start, &fn_end ))
        { dprintf( 2, "[unwind] %s ml661 stop: frame not decodable\n", tag ); break; }

        /* ml662: the nonvolatiles the unwind just RECOVERED belong to this
         * frame's caller-visible state — that is where a validating routine's
         * subject object lives (in the Book of the Dead chain, the FILE* is in
         * rbx). Volatile registers are gone by the time we fault, so these are
         * the only object pointers we can ever name. */
        {
            int k, shown = 0;
            dprintf( 2, "[unwind] %s ml662 #%02d nv: rbx=%llx rbp=%llx rsi=%llx rdi=%llx "
                     "r12=%llx r13=%llx r14=%llx r15=%llx\n", tag, frame,
                     regs[3], regs[5], regs[6], regs[7], regs[12], regs[13], regs[14], regs[15] );
            for (k = 0; k < 8 && shown < 2 && peek_budget > 0; k++)
            {
                uint64_t v = regs[NV[k].idx];
                if (v < 0x10000ULL || v >= 0x800000000000ULL || (v & 3)) continue;
                ios_unw_peek( tag, NV[k].nm, v );
                shown++; peek_budget--;
            }
            if (fn_start) ios_unw_globals( tag, fn_start, fn_end, &glob_budget );
        }

        if (rsp <= prev_rsp && frame)
        { dprintf( 2, "[unwind] %s ml661 stop: rsp did not increase (%llx)\n", tag, (unsigned long long)rsp ); break; }
        if (rsp < lo || rsp >= hi)
        { dprintf( 2, "[unwind] %s ml661 stop: rsp %llx left the window\n", tag, (unsigned long long)rsp ); break; }
        if (!next_pc || next_pc == prev_pc)
        { dprintf( 2, "[unwind] %s ml661 stop: ret pc %llx repeats or is null\n", tag, (unsigned long long)next_pc ); break; }

        prev_pc = pc; prev_rsp = rsp;
        pc = next_pc;
        regs[4] = rsp;
    }
    dprintf( 2, "[unwind] %s ml661 end\n", tag );
}

/* madeira-bcd: Chromium's out-of-memory exit, seen from NtTerminateProcess.
 * SocialClubHelper.exe raised 0xE0000008 after 24 minutes of GTA V Enhanced
 * (log 2026-10-08 13:39:08, build 451, 14:01:51) and the game quit with it.
 * RaiseException is dispatched in the PE ntdll and the unhandled-exception
 * filter calls NtTerminateProcess, so the [chromium-oom] line in
 * NtRaiseException never ran and the failed request's size was lost. The
 * EXCEPTION_RECORD is still on the thread's stack, in RaiseException's frame:
 * look for it in the top 256 KB (code 0xE0000008, EXCEPTION_NONCONTINUABLE, no
 * nested record, 1-15 parameters) and print the parameters; PartitionAlloc
 * passes the request's size and two page file figures. */
static void ios_term_oom_record( TEB *teb )
{
    static uint64_t buf[8192];
    static LONG lines;
    uint64_t lo, hi, at;
    int found = 0;

    if (!teb || InterlockedIncrement( &lines ) > 8) return;
    lo = (uint64_t)(ULONG_PTR)teb->Tib.StackLimit;
    hi = (uint64_t)(ULONG_PTR)teb->Tib.StackBase;
    if (!hi || hi <= lo) { dprintf( 2, "[chromium-oom] at exit: no stack bounds in the TEB\n" ); return; }
    if (hi - lo > 0x40000) lo = hi - 0x40000;
    lo &= ~(uint64_t)7;
    for (at = lo; at < hi && !found; at += sizeof(buf) - 20 * 8)   /* chunks overlap by more than a record */
    {
        mach_vm_size_t got = 0;
        uint64_t want = hi - at < sizeof(buf) ? hi - at : sizeof(buf);
        size_t i, n;
        if (mach_vm_read_overwrite( mach_task_self(), (mach_vm_address_t)at, want,
                                    (mach_vm_address_t)buf, &got ) != KERN_SUCCESS || got < 64)
            continue;
        n = (size_t)(got / 8);
        for (i = 0; i + 4 < n; i++)
        {
            uint64_t np = buf[i + 3] & 0xffffffffULL, k;
            if ((uint32_t)buf[i] != 0xE0000008u || !((buf[i] >> 32) & 1) || buf[i + 1] || !np || np > 15
                || i + 4 + np > n)
                continue;
            dprintf( 2, "[chromium-oom] at exit: record at %#llx (thread stack [%#llx,%#llx)), raised at %#llx, "
                        "%llu parameter(s): request %#llx bytes (%llu MB)",
                     (unsigned long long)(at + i * 8), (unsigned long long)lo, (unsigned long long)hi,
                     (unsigned long long)buf[i + 2], (unsigned long long)np,
                     (unsigned long long)buf[i + 4], (unsigned long long)(buf[i + 4] >> 20) );
            for (k = 1; k < np && k < 4; k++)
                dprintf( 2, ", %llu MB", (unsigned long long)(buf[i + 4 + k] >> 20) );
            dprintf( 2, "\n" );
            found = 1;
            break;
        }
    }
    if (!found)
        dprintf( 2, "[chromium-oom] at exit: no 0xE0000008 record in the top of the thread's stack [%#llx,%#llx)\n",
                 (unsigned long long)lo, (unsigned long long)hi );
}
#endif /* WINE_IOS */


#ifdef WINE_IOS
/* Fatal x64 instructions can differ from the file after self-modification.
 * Read only registered code, never dereference guest pointers or alter SEH. */
static uint64_t ios_guest_instruction_read( const char *view, uint64_t address, size_t length,
                                           unsigned char bytes[48] )
{
    uint64_t valid = 0;
    char line[48 * 3 + 1];
    size_t i;

    if (!length || length > 48 || address > UINT64_MAX - length) return 0;
    for (i = 0; i < length; i++)
    {
        mach_vm_size_t got = 0;
        unsigned char byte = 0;
        if (mach_vm_read_overwrite( mach_task_self(), address + i, 1,
                                    (mach_vm_address_t)&byte, &got ) == KERN_SUCCESS && got == 1)
        {
            bytes[i] = byte;
            valid |= (uint64_t)1 << i;
            snprintf( line + i * 3, 4, "%02x ", byte );
        }
        else memcpy( line + i * 3, "?? ", 3 );
    }
    line[length * 3] = 0;
    dprintf( 2, "[guest-insn] %s address=%#llx valid=%#llx bytes=%s\n", view,
             (unsigned long long)address, (unsigned long long)valid, line );
    return valid;
}

static void ios_guest_code_pair( const char *tag, uint64_t rip, void *owner )
{
    extern int ios_jit_guest_code_window( uint64_t, uint64_t *, uint64_t *, size_t * );
    extern void *ios_jit_translate_addr_for_owner( void *, void * );
    uint64_t image = 0, start = 0, copy, a, b, full;
    size_t length = 0;
    unsigned char pe[48] = {0}, pool[48] = {0};
    char view[32];

    if (!ios_jit_guest_code_window( rip, &image, &start, &length ) ||
        !length || length > 48 || start > rip || rip - start >= length) return;
    dprintf( 2, "[guest-path] %s rip=%#llx image=%#llx rva=%#llx window=%#llx length=%zu\n",
             tag, (unsigned long long)rip, (unsigned long long)image,
             (unsigned long long)(rip - image), (unsigned long long)start, length );
    snprintf( view, sizeof(view), "%s-PE", tag );
    a = ios_guest_instruction_read( view, start, length, pe );
    copy = (uint64_t)(uintptr_t)ios_jit_translate_addr_for_owner( (void *)(uintptr_t)start, owner );
    if (!copy || copy == start) return;
    snprintf( view, sizeof(view), "%s-COPY", tag );
    b = ios_guest_instruction_read( view, copy, length, pool );
    full = ((uint64_t)1 << length) - 1;
    dprintf( 2, "[guest-path] %s snapshot=%s\n", tag,
             a != full || b != full ? "INCOMPLETE" : memcmp( pe, pool, length ) ? "DIFFER" : "MATCH" );
}

/* CALL-shape evidence only, not an unwind or proof that a stack word is live.
 * Check the complete FF /2 encoding, including SIB/disp32; never read cb[8]. */
static int ios_guest_call_decode( const unsigned char cb[8], unsigned *length, int32_t *relative )
{
    unsigned k;
    if (cb[3] == 0xe8)
    {
        *length = 5;
        memcpy( relative, cb + 4, 4 );
        return 1;
    }
    for (k = 2; k <= 7; k++)
    {
        unsigned pos = 8 - k, modrm = cb[pos + 1], mod = modrm >> 6, rm = modrm & 7;
        unsigned n = 2;
        if (cb[pos] != 0xff || ((modrm >> 3) & 7) != 2) continue;
        if (mod != 3)
        {
            if (rm == 4)
            {
                if (k < 3) continue;
                n++;
                if (!mod && (cb[pos + 2] & 7) == 5) n += 4;
            }
            else if (!mod && rm == 5) n += 4;
            if (mod == 1) n++;
            else if (mod == 2) n += 4;
        }
        if (n != k) continue;
        *length = k;
        *relative = 0;
        return 2;
    }
    return 0;
}

static const char *ios_guest_return_kind( uint64_t v, unsigned *length, int32_t *relative )
{
    extern int ios_jit_guest_code_window( uint64_t, uint64_t *, uint64_t *, size_t * );
    uint64_t image = 0, start = 0;
    size_t size = 0;
    unsigned char cb[8];
    mach_vm_size_t got = 0;
    int kind;

    if (v < 8 || !ios_jit_guest_code_window( v - 1, &image, &start, &size ) ||
        start > v - 8 || v - start > size) return "  ?";
    if (mach_vm_read_overwrite( mach_task_self(), v - 8, sizeof(cb),
                                (mach_vm_address_t)cb, &got ) != KERN_SUCCESS || got != sizeof(cb)) return "  ?";
    kind = ios_guest_call_decode( cb, length, relative );
    return kind == 1 ? "CALL" : kind == 2 ? "call*" : "  ?";
}

static void ios_guest_call_dump( uint64_t v, unsigned length, int32_t relative, int direct,
                                 unsigned stack_offset, uint64_t fault_rip, void *owner )
{
    uint64_t target;
    if (length < 2 || length > 7 || v < length) return;
    dprintf( 2, "[guest-call] candidate sp+%03x ret=%#llx site=%#llx kind=%s length=%u\n",
             stack_offset, (unsigned long long)v, (unsigned long long)(v - length),
             direct ? "E8" : "FF/2", length );
    ios_guest_code_pair( "call-site", v - length, owner );
    if (!direct) return; /* no guessed register or memory operand */
    if (relative >= 0)
    {
        if (v > UINT64_MAX - (uint32_t)relative) return;
        target = v + (uint32_t)relative;
    }
    else
    {
        uint64_t delta = (uint64_t)-(int64_t)relative;
        if (v < delta) return;
        target = v - delta;
    }
    dprintf( 2, "[guest-call] direct-target=%#llx equals-fault=%u (candidate, not an unwind)\n",
             (unsigned long long)target, target == fault_rip );
    ios_guest_code_pair( "call-target", target, owner );
}

/* Cover a small source block without gaps between the entry/exit windows.
 * Revalidate each chunk as registered x64 code; do not cross a data section.
 * The bytes are current snapshots, not the decoder's original bytes. */
static int ios_guest_block_code_dump( uint64_t rip, uint64_t size, void *owner )
{
    extern int ios_jit_guest_code_window( uint64_t, uint64_t *, uint64_t *, size_t * );
    extern void *ios_jit_translate_addr_for_owner( void *, void * );
    uint64_t image = 0, start = 0, expected_image, copy;
    size_t window = 0, done = 0, limit = size < 256 ? size : 256;
    unsigned char bytes[48];

    if (!size || rip > UINT64_MAX - size ||
        !ios_jit_guest_code_window( rip, &image, &start, &window ) ||
        !window || window > sizeof(bytes) || start > rip || rip - start >= window) return 0;
    expected_image = image;
    dprintf( 2, "[guest-block-code] entry=%#llx guest-size=%llu selected=%zu cap=256 "
             "(current bytes, not compile history)\n",
             (unsigned long long)rip, (unsigned long long)size, limit );
    while (done < limit)
    {
        uint64_t address = rip + done;
        size_t chunk;
        if (!ios_jit_guest_code_window( address, &image, &start, &window ) || image != expected_image ||
            !window || window > sizeof(bytes) || start > address || address - start >= window)
        {
            dprintf( 2, "[guest-block-code] stopped at +%zu (outside registered x64 code)\n", done );
            break;
        }
        chunk = window - (address - start);
        if (chunk > limit - done) chunk = limit - done;
        ios_guest_instruction_read( "block-code-PE", address, chunk, bytes );
        copy = (uint64_t)(uintptr_t)ios_jit_translate_addr_for_owner( (void *)(uintptr_t)address, owner );
        if (copy && copy != address) ios_guest_instruction_read( "block-code-COPY", copy, chunk, bytes );
        done += chunk;
    }
    return 1;
}

/* The generated ARM64 body includes literal data. Read exact bounded rows,
 * excluding the header, tail and RIP table. This does not execute the code. */
static void ios_guest_jit_body_dump( uint64_t block, uint32_t tail_offset )
{
    uint32_t available, limit, done;
    if (!block || (block & 3) || tail_offset < 4 || (tail_offset & 3) ||
        tail_offset > (64u << 20) || block > UINT64_MAX - tail_offset) return;
    available = tail_offset - 4;
    limit = available < 8192 ? available : 8192;
    dprintf( 2, "[guest-jit] block=%#llx begin=%#llx body-bytes=%u selected=%u cap=8192 "
             "(generated ARM64 body, includes literals)\n",
             (unsigned long long)block, (unsigned long long)(block + 4), available, limit );
    for (done = 0; done < limit; )
    {
        uint32_t words[16], chunk = limit - done;
        char line[16 * 9 + 1];
        mach_vm_size_t got = 0;
        unsigned i;
        if (chunk > sizeof(words)) chunk = sizeof(words);
        if (mach_vm_read_overwrite( mach_task_self(), block + 4 + done, chunk,
                (mach_vm_address_t)words, &got ) != KERN_SUCCESS || got != chunk)
        {
            dprintf( 2, "[guest-jit] stopped at +%u (unreadable/short row)\n", done + 4 );
            break;
        }
        for (i = 0; i < chunk / 4; i++) snprintf( line + i * 9, 10, "%08x ", words[i] );
        line[chunk / 4 * 9] = 0;
        dprintf( 2, "[guest-jit] address=%#llx words=%s\n",
                 (unsigned long long)(block + 4 + done), line );
        done += chunk;
    }
}

/* Packed host-PC/guest-RIP deltas accompanying this generated block. The
 * current guest bytes alone cannot identify its compiled instruction map. */
static void ios_guest_jit_map_dump( uint64_t block, uint32_t tail_offset,
                                    uint64_t total, uint32_t entries, uint32_t count )
{
    unsigned char bytes[48];
    uint64_t address, available;
    size_t done = 0, limit;
    if (!block || !count || count > 65536 || total > (64u << 20) ||
        total < tail_offset || entries < 40 || entries >= total - tail_offset ||
        block > UINT64_MAX - total) return;
    address = block + tail_offset + entries;
    available = total - tail_offset - entries;
    limit = available < 256 ? available : 256;
    dprintf( 2, "[guest-jit-map] table=%#llx count=%u available=%llu selected=%zu cap=256 "
             "(packed host-PC/guest-RIP deltas)\n",
             (unsigned long long)address, count, (unsigned long long)available, limit );
    while (done < limit)
    {
        size_t chunk = limit - done;
        if (chunk > sizeof(bytes)) chunk = sizeof(bytes);
        ios_guest_instruction_read( "block-rip-table", address + done, chunk, bytes );
        done += chunk;
    }
}

/* Read the pinned FEX JITCodeHeader/Tail layout through Mach, with no PE call.
 * The guest bytes below are current snapshots, not saved compile-time bytes. */
static void ios_guest_block_dump( uint64_t block, uint64_t fault_rip, void *owner, int source_body )
{
    uint32_t offset = 0;
    struct { uint64_t size, rip, guest_size; uint32_t count, entries, spin;
             uint8_t single, pad[3]; } tail;
    mach_vm_size_t got = 0;
    _Static_assert( sizeof(tail) == 40, "FEX JITCodeTail layout" );

    if (!block || mach_vm_read_overwrite( mach_task_self(), block, sizeof(offset),
            (mach_vm_address_t)&offset, &got ) != KERN_SUCCESS || got != sizeof(offset) ||
        offset < 4 || offset > (64u << 20) || block > UINT64_MAX - offset - sizeof(tail))
    {
        dprintf( 2, "[guest-block] header unavailable/invalid block=%#llx\n", (unsigned long long)block );
        return;
    }
    got = 0;
    if (mach_vm_read_overwrite( mach_task_self(), block + offset, sizeof(tail),
            (mach_vm_address_t)&tail, &got ) != KERN_SUCCESS || got != sizeof(tail) ||
        tail.size < offset + sizeof(tail) || tail.size > (64u << 20) ||
        !tail.guest_size || tail.guest_size > (64u << 20) || !tail.rip ||
        tail.rip > UINT64_MAX - tail.guest_size || tail.count > 65536 || tail.single > 1)
    {
        dprintf( 2, "[guest-block] tail unavailable/invalid block=%#llx\n", (unsigned long long)block );
        return;
    }
    dprintf( 2, "[guest-block] block=%#llx host-size=%llu guest-entry=%#llx guest-size=%llu "
             "rip-entries=%u single=%u contains-fault=%u (current bytes, not compile history)\n",
             (unsigned long long)block, (unsigned long long)tail.size,
             (unsigned long long)tail.rip, (unsigned long long)tail.guest_size,
             tail.count, tail.single, fault_rip >= tail.rip && fault_rip - tail.rip < tail.guest_size );
    ios_guest_code_pair( "block-entry", tail.rip, owner );
    if (source_body && fault_rip >= tail.rip && fault_rip - tail.rip < tail.guest_size &&
        ios_guest_block_code_dump( tail.rip, tail.guest_size, owner ))
    {
        ios_guest_jit_body_dump( block, offset );
        ios_guest_jit_map_dump( block, offset, tail.size, tail.entries, tail.count );
    }
}

/* Only a recognized, last-executed JMP [RSP+disp8]. This reads the current
 * operand after the fault; it is not a saved value from branch execution. */
static void ios_guest_branch_operand_dump( uint64_t source, uint64_t target, const void *frame )
{
    extern int ios_jit_guest_code_window( uint64_t, uint64_t *, uint64_t *, size_t * );
    uint64_t image = 0, start = 0, rsp = 0, address, value = 0;
    uint64_t frame_address = (uint64_t)(uintptr_t)frame;
    size_t length = 0;
    unsigned char code[4];
    mach_vm_size_t got = 0;
    int displacement;

    if (!ios_jit_guest_code_window( source, &image, &start, &length ) || source < start ||
        source - start > length || length - (source - start) < sizeof(code) ||
        mach_vm_read_overwrite( mach_task_self(), source, sizeof(code),
            (mach_vm_address_t)code, &got ) != KERN_SUCCESS || got != sizeof(code) ||
        code[0] != 0xff || code[1] != 0x64 || code[2] != 0x24) return;

    /* CPUState.gregs[RSP] is the pinned architectural prefix, offset0x40.
     * Read via Mach even if the history itself was readable. */
    got = 0;
    if (!frame_address || frame_address > UINT64_MAX - 0x40 - sizeof(rsp) ||
        mach_vm_read_overwrite( mach_task_self(), frame_address + 0x40, sizeof(rsp),
            (mach_vm_address_t)&rsp, &got ) != KERN_SUCCESS || got != sizeof(rsp) ||
        rsp < 0x10000 || rsp >= UINT64_C(0x800000000000)) goto unavailable;
    displacement = (int8_t)code[3];
    if (displacement < 0)
    {
        if (rsp < (uint64_t)-displacement) goto unavailable;
        address = rsp - (uint64_t)-displacement;
    }
    else
    {
        if (rsp > UINT64_MAX - (unsigned)displacement) goto unavailable;
        address = rsp + (unsigned)displacement;
    }
    if (address < 0x10000 || address > UINT64_C(0x800000000000) - sizeof(value)) goto unavailable;
    got = 0;
    if (mach_vm_read_overwrite( mach_task_self(), address, sizeof(value),
            (mach_vm_address_t)&value, &got ) != KERN_SUCCESS || got != sizeof(value)) goto unavailable;
    dprintf( 2, "[guest-operand] source=%#llx current-rsp=%#llx disp=%d address=%#llx value=%#llx "
             "target=%#llx matches-target=%u (current snapshot, not historical)\n",
             (unsigned long long)source, (unsigned long long)rsp, displacement,
             (unsigned long long)address, (unsigned long long)value, (unsigned long long)target, value == target );
    return;
unavailable:
    dprintf( 2, "[guest-operand] recognized JMP [RSP+disp8], current operand unavailable\n" );
}

static void ios_guest_branch_history_dump( const void *frame, uint64_t fault_rip, void *owner )
{
    extern unsigned ios_fex_branch_history_offset( void );
    struct { uint64_t magic, serial; struct { uint64_t source, target, block, hint; } edges[8]; } history;
    uint64_t address = (uint64_t)(uintptr_t)frame;
    unsigned offset = ios_fex_branch_history_offset(), i, count;
    mach_vm_size_t got = 0;
    static const char *const hints[4] = { "branch", "call", "return", "check-tf" };
    _Static_assert( sizeof(history) == 272, "FEX branch history DATA v1" );

    if (!offset || !address || address > UINT64_MAX - offset - sizeof(history) ||
        mach_vm_read_overwrite( mach_task_self(), address + offset, sizeof(history),
            (mach_vm_address_t)&history, &got ) != KERN_SUCCESS || got != sizeof(history) ||
        history.magic != UINT64_C(0x314744454742444d))
    {
        dprintf( 2, "[guest-edge] history unavailable (DATA layout or frame read)\n" );
        return;
    }
    count = history.serial < 8 ? (unsigned)history.serial : 8;
    dprintf( 2, "[guest-edge] serial=%llu count=%u newest-first (executed FEX exits; source=last mapped opcode, current bytes)\n",
             (unsigned long long)history.serial, count );
    for (i = 0; i < count; i++)
    {
        unsigned slot = (unsigned)((history.serial - 1 - i) & 7);
        if (history.edges[slot].hint > 3) break;
        dprintf( 2, "[guest-edge] #%u source=%#llx target=%#llx block=%#llx kind=%s equals-fault=%u\n",
                 i, (unsigned long long)history.edges[slot].source,
                 (unsigned long long)history.edges[slot].target,
                 (unsigned long long)history.edges[slot].block, hints[history.edges[slot].hint],
                 history.edges[slot].target == fault_rip );
        ios_guest_code_pair( "branch-source", history.edges[slot].source, owner );
        if (!i && !history.edges[slot].hint && history.edges[slot].target == fault_rip)
        {
            ios_guest_branch_operand_dump( history.edges[slot].source, history.edges[slot].target, frame );
            ios_guest_block_dump( history.edges[slot].block, history.edges[slot].source, owner, 1 );
        }
    }
}


/* madeira [term-hooks] (part of [term-trace], env.MADEIRA_TERM_TRACE = 1; off with
 * env.MADEIRA_TERM_HOOKS = 0). BO3 0.2.89: the quitting thread calls kernel32
 * VirtualProtect, that call never reaches the unix NtProtectVirtualMemory log, and
 * ~2 us later its own stub calls NtTerminateProcess(self, 0). One full-depth dump at
 * the quit: the current bytes of the protect/query/debug/exit entry points in ntdll,
 * kernelbase and kernel32 (hooked or not, and where each jump leads, up to 3 hops),
 * the IAT slots kernelbase/kernel32 call ntdll through, the last 32 protect calls that
 * reached unix, raw bytes and region info around every recorded branch, the guest
 * stack, the memory at RBP and the stub page. Reads only (Mach reads, no guest
 * calls); nothing is changed, so it cannot alter what the game decides. */
struct tt_mod { uint64_t base, size; char name[40]; WCHAR full[300]; };
static struct tt_mod tt_mods[160];
static unsigned tt_nmods;

static size_t tt_rd( uint64_t address, void *buffer, size_t length )
{
    mach_vm_size_t got = 0;
    if (address < 0x10000 || address >= UINT64_C(0x800000000000) || length > UINT64_C(0x800000000000) - address)
        return 0;
    if (mach_vm_read_overwrite( mach_task_self(), address, length, (mach_vm_address_t)buffer, &got ) != KERN_SUCCESS)
    {
        /* partial: try 16-byte pieces so a window crossing into a free page still shows its readable part */
        size_t done = 0;
        while (done < length)
        {
            size_t piece = length - done < 16 ? length - done : 16;
            got = 0;
            if (mach_vm_read_overwrite( mach_task_self(), address + done, piece,
                    (mach_vm_address_t)((char *)buffer + done), &got ) != KERN_SUCCESS || got != piece) break;
            done += piece;
        }
        return done;
    }
    return (size_t)got;
}

static void tt_load_modules( void *owner )
{
    PEB peb;
    PEB_LDR_DATA ldr;
    LDR_DATA_TABLE_ENTRY entry;
    uint64_t head, link;
    unsigned guard = 0;

    tt_nmods = 0;
    if (!owner || tt_rd( (uint64_t)(uintptr_t)owner, &peb, sizeof(peb) ) != sizeof(peb) || !peb.LdrData ||
        tt_rd( (uint64_t)(uintptr_t)peb.LdrData, &ldr, sizeof(ldr) ) != sizeof(ldr)) return;
    head = (uint64_t)(uintptr_t)peb.LdrData + offsetof( PEB_LDR_DATA, InLoadOrderModuleList );
    link = (uint64_t)(uintptr_t)ldr.InLoadOrderModuleList.Flink;
    while (link && link != head && guard++ < 512 && tt_nmods < ARRAY_SIZE(tt_mods))
    {
        WCHAR wname[40];
        size_t chars, k;
        struct tt_mod *m;
        if (tt_rd( link - offsetof( LDR_DATA_TABLE_ENTRY, InLoadOrderLinks ), &entry, sizeof(entry) ) != sizeof(entry))
            break;
        m = &tt_mods[tt_nmods++];
        m->base = (uint64_t)(uintptr_t)entry.DllBase;
        m->size = entry.SizeOfImage;
        chars = entry.BaseDllName.Length / sizeof(WCHAR);
        if (chars > ARRAY_SIZE(wname) - 1) chars = ARRAY_SIZE(wname) - 1;
        chars = tt_rd( (uint64_t)(uintptr_t)entry.BaseDllName.Buffer, wname, chars * sizeof(WCHAR) ) / sizeof(WCHAR);
        for (k = 0; k < chars && k < sizeof(m->name) - 1; k++)
            m->name[k] = wname[k] < 0x80 ? (char)wname[k] : '?';
        m->name[k] = 0;
        chars = entry.FullDllName.Length / sizeof(WCHAR);
        if (chars > ARRAY_SIZE(m->full) - 1) chars = ARRAY_SIZE(m->full) - 1;
        chars = tt_rd( (uint64_t)(uintptr_t)entry.FullDllName.Buffer, m->full, chars * sizeof(WCHAR) ) / sizeof(WCHAR);
        m->full[chars] = 0;
        link = (uint64_t)(uintptr_t)entry.InLoadOrderLinks.Flink;
    }
}

static const struct tt_mod *tt_mod_at( uint64_t address )
{
    unsigned i;
    for (i = 0; i < tt_nmods; i++)
        if (address >= tt_mods[i].base && address - tt_mods[i].base < tt_mods[i].size) return &tt_mods[i];
    return NULL;
}

static const struct tt_mod *tt_mod_named( const char *name )
{
    unsigned i;
    for (i = 0; i < tt_nmods; i++) if (!strcasecmp( tt_mods[i].name, name )) return &tt_mods[i];
    return NULL;
}

/* "module+rva" or "anon" plus the region the address is in */
static void tt_where( const char *tag, uint64_t address )
{
    const struct tt_mod *m = tt_mod_at( address );
    MEMORY_BASIC_INFORMATION mbi;
    SIZE_T len = 0;
    memset( &mbi, 0, sizeof(mbi) );
    if (NtQueryVirtualMemory( NtCurrentProcess(), (void *)(uintptr_t)address, MemoryBasicInformation,
                              &mbi, sizeof(mbi), &len ))
        len = 0;
    dprintf( 2, "[term-hooks] %s %#llx = %s%s+%#llx | region base=%p alloc=%p size=%#lx prot=%#x alloc_prot=%#x state=%#x type=%#x%s\n",
             tag, (unsigned long long)address, m ? "" : "(no module)", m ? m->name : "",
             (unsigned long long)(m ? address - m->base : 0), mbi.BaseAddress, mbi.AllocationBase,
             (unsigned long)mbi.RegionSize, (unsigned)mbi.Protect, (unsigned)mbi.AllocationProtect,
             (unsigned)mbi.State, (unsigned)mbi.Type, len ? "" : " (query failed)" );
}

static void tt_hex( const char *tag, uint64_t address, size_t length, int ascii )
{
    unsigned char bytes[64];
    size_t done = 0;
    if (length > 2048) length = 2048;
    while (done < length)
    {
        size_t chunk = length - done < 32 ? length - done : 32, got, k, o = 0;
        char line[32 * 3 + 40];
        got = tt_rd( address + done, bytes, chunk );
        for (k = 0; k < chunk; k++)
            o += snprintf( line + o, sizeof(line) - o, k < got ? "%02x " : "?? ", bytes[k] );
        if (ascii)
        {
            o += snprintf( line + o, sizeof(line) - o, "| " );
            for (k = 0; k < got && o < sizeof(line) - 1; k++)
                line[o++] = bytes[k] >= 0x20 && bytes[k] < 0x7f ? bytes[k] : '.';
            line[o] = 0;
        }
        dprintf( 2, "[term-hooks] %s %#llx: %s\n", tag, (unsigned long long)(address + done), line );
        done += chunk;
    }
}

/* Same bytes in the JIT pool copy FEX may execute, when there is one */
static void tt_copy_compare( const char *tag, uint64_t address, size_t length, void *owner )
{
    extern void *ios_jit_translate_addr_for_owner( void *, void * );
    unsigned char a[48], b[48];
    uint64_t copy = (uint64_t)(uintptr_t)ios_jit_translate_addr_for_owner( (void *)(uintptr_t)address, owner );
    size_t ga, gb;
    if (length > sizeof(a)) length = sizeof(a);
    if (!copy || copy == address) return;
    ga = tt_rd( address, a, length );
    gb = tt_rd( copy, b, length );
    dprintf( 2, "[term-hooks] %s copy=%#llx PE/COPY=%s\n", tag, (unsigned long long)copy,
             ga != length || gb != length ? "INCOMPLETE" : memcmp( a, b, length ) ? "DIFFER" : "MATCH" );
    if (ga == length && gb == length && memcmp( a, b, length )) tt_hex( "  copy-bytes", copy, length, 0 );
}

/* Decode the first instruction as a hook/jump shape. Returns the jump target or 0. */
static uint64_t tt_classify( uint64_t address, const unsigned char *c, size_t n, char *what, size_t wl )
{
    uint64_t slot = 0, target = 0;
    int32_t rel;
    if (n >= 8 && c[0] == 0x4c && c[1] == 0x8b && c[2] == 0xd1 && c[3] == 0xb8)
    {
        snprintf( what, wl, "syscall-stub nr=%#x (unhooked shape)", c[4] | c[5] << 8 | c[6] << 16 | c[7] << 24 );
        return 0;
    }
    if (n >= 10 && c[0] == 0x48 && c[1] == 0x8b && c[2] == 0xc4 && c[3] == 0x48 && c[4] == 0x89 &&
        c[5] == 0x58 && c[6] == 0x20 && c[7] == 0x55 && c[8] == 0x5d && c[9] == 0xe9 && n >= 14)
    {
        memcpy( &rel, c + 10, 4 );
        snprintf( what, wl, "fast-forward-sequence (EC entry, unhooked shape)" );
        return address + 14 + (int64_t)rel;
    }
    if (n >= 16 && c[0] == 0x48 && c[1] == 0x8d && c[2] == 0xa4 && c[3] == 0x24 && !c[4] && !c[5] && !c[6] && !c[7] &&
        c[8] == 0xff && c[9] == 0x25)
    {
        memcpy( &rel, c + 10, 4 );
        slot = address + 8 + 6 + (int64_t)rel;
        if (tt_rd( slot, &target, 8 ) != 8) target = 0;
        snprintf( what, wl, "hotpatch-prologue + jmp [%#llx] (Madeira hotpatch-thunks shape)", (unsigned long long)slot );
        return target;
    }
    if (n >= 6 && c[0] == 0xff && c[1] == 0x25)
    {
        memcpy( &rel, c + 2, 4 );
        slot = address + 6 + (int64_t)rel;
        if (tt_rd( slot, &target, 8 ) != 8) target = 0;
        snprintf( what, wl, "jmp [%#llx]%s", (unsigned long long)slot, rel == 0 ? " (absolute, HOOK shape)" : "" );
        return target;
    }
    if (n >= 5 && c[0] == 0xe9)
    {
        memcpy( &rel, c + 1, 4 );
        snprintf( what, wl, "jmp rel32 (HOOK shape)" );
        return address + 5 + (int64_t)rel;
    }
    if (n >= 2 && c[0] == 0xeb)
    {
        snprintf( what, wl, "jmp rel8 (HOOK shape)" );
        return address + 2 + (int8_t)c[1];
    }
    if (n >= 12 && c[0] == 0x48 && c[1] == 0xb8 && c[10] == 0xff && c[11] == 0xe0)
    {
        memcpy( &target, c + 2, 8 );
        snprintf( what, wl, "movabs rax + jmp rax (HOOK shape)" );
        return target;
    }
    if (n >= 13 && c[0] == 0x49 && c[1] == 0xbb && c[10] == 0x41 && c[11] == 0xff && c[12] == 0xe3)
    {
        memcpy( &target, c + 2, 8 );
        snprintf( what, wl, "movabs r11 + jmp r11 (HOOK shape)" );
        return target;
    }
    if (n >= 6 && c[0] == 0x68 && c[5] == 0xc3)
    {
        uint32_t lo;
        memcpy( &lo, c + 1, 4 );
        snprintf( what, wl, "push imm32 + ret (HOOK shape)" );
        return lo;
    }
    if (n >= 1 && c[0] == 0xcc) { snprintf( what, wl, "int3 (breakpoint at entry)" ); return 0; }
    if (n >= 1 && c[0] == 0xc3) { snprintf( what, wl, "ret at entry (stubbed out)" ); return 0; }
    snprintf( what, wl, "other (not a recognised jump)" );
    return 0;
}

static void tt_follow( const char *tag, uint64_t address, void *owner )
{
    unsigned hop;
    for (hop = 0; hop < 4 && address; hop++)
    {
        unsigned char c[32];
        char what[128], label[64];
        size_t got = tt_rd( address, c, sizeof(c) );
        uint64_t next;
        snprintf( label, sizeof(label), "%s hop%u", tag, hop );
        tt_where( label, address );
        if (!got) { dprintf( 2, "[term-hooks] %s unreadable\n", label ); return; }
        next = tt_classify( address, c, got, what, sizeof(what) );
        dprintf( 2, "[term-hooks] %s shape: %s%s%#llx\n", label, what, next ? " -> " : "", (unsigned long long)next );
        tt_hex( label, address, 32, 0 );
        tt_copy_compare( label, address, 32, owner );
        if (!next || next == address) return;
        /* A fast-forward sequence leads into native ARM64EC code: its bytes are not x64,
         * so show where it lands and stop instead of decoding ARM64 as x64. */
        if (strstr( what, "fast-forward-sequence" ))
        {
            snprintf( label, sizeof(label), "%s native", tag );
            tt_where( label, next );
            tt_hex( label, next, 32, 0 );
            return;
        }
        address = next;
    }
}

static int tt_rd_cstr( uint64_t address, char *out, size_t size )
{
    size_t got = tt_rd( address, out, size - 1 ), k;
    out[got] = 0;
    for (k = 0; k < got; k++) if (!out[k]) return 1;
    return got > 0;
}

/* Export by name (binary search on the sorted name table) from the in-memory headers */
static uint64_t tt_export( const struct tt_mod *m, const char *name, char *forward, size_t fl )
{
    IMAGE_DOS_HEADER dos;
    IMAGE_NT_HEADERS64 nt;
    IMAGE_EXPORT_DIRECTORY ex;
    IMAGE_DATA_DIRECTORY dir;
    uint32_t lo = 0, hi;
    if (forward) forward[0] = 0;
    if (!m || tt_rd( m->base, &dos, sizeof(dos) ) != sizeof(dos) || dos.e_magic != IMAGE_DOS_SIGNATURE ||
        tt_rd( m->base + dos.e_lfanew, &nt, sizeof(nt) ) != sizeof(nt) || nt.Signature != IMAGE_NT_SIGNATURE)
        return 0;
    dir = nt.OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_EXPORT];
    if (!dir.VirtualAddress || tt_rd( m->base + dir.VirtualAddress, &ex, sizeof(ex) ) != sizeof(ex)) return 0;
    hi = ex.NumberOfNames;
    while (lo < hi)
    {
        uint32_t mid = (lo + hi) / 2, name_rva = 0, func_rva = 0;
        uint16_t ordinal = 0;
        char buf[96];
        int cmp;
        if (tt_rd( m->base + ex.AddressOfNames + 4 * (uint64_t)mid, &name_rva, 4 ) != 4 ||
            !tt_rd_cstr( m->base + name_rva, buf, sizeof(buf) )) return 0;
        cmp = strcmp( name, buf );
        if (!cmp)
        {
            if (tt_rd( m->base + ex.AddressOfNameOrdinals + 2 * (uint64_t)mid, &ordinal, 2 ) != 2 ||
                tt_rd( m->base + ex.AddressOfFunctions + 4 * (uint64_t)ordinal, &func_rva, 4 ) != 4) return 0;
            if (forward && func_rva >= dir.VirtualAddress && func_rva < dir.VirtualAddress + dir.Size)
                tt_rd_cstr( m->base + func_rva, forward, fl );
            return m->base + func_rva;
        }
        if (cmp < 0) hi = mid; else lo = mid + 1;
    }
    return 0;
}

/* The IAT slot module m uses for dll!name, and what it holds now */
static void tt_iat( const struct tt_mod *m, const char *dll, const char *name, void *owner )
{
    IMAGE_DOS_HEADER dos;
    IMAGE_NT_HEADERS64 nt;
    IMAGE_DATA_DIRECTORY dir;
    IMAGE_IMPORT_DESCRIPTOR desc;
    unsigned d;
    if (!m || tt_rd( m->base, &dos, sizeof(dos) ) != sizeof(dos) ||
        tt_rd( m->base + dos.e_lfanew, &nt, sizeof(nt) ) != sizeof(nt)) return;
    dir = nt.OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_IMPORT];
    for (d = 0; dir.VirtualAddress && d < 64; d++)
    {
        char dname[64];
        uint64_t names, slots, k;
        if (tt_rd( m->base + dir.VirtualAddress + d * sizeof(desc), &desc, sizeof(desc) ) != sizeof(desc) ||
            !desc.Name) return;
        if (!tt_rd_cstr( m->base + desc.Name, dname, sizeof(dname) ) || strcasecmp( dname, dll )) continue;
        names = m->base + (desc.OriginalFirstThunk ? desc.OriginalFirstThunk : desc.FirstThunk);
        slots = m->base + desc.FirstThunk;
        for (k = 0; k < 4096; k++)
        {
            uint64_t thunk = 0, value = 0;
            char iname[96];
            if (tt_rd( names + 8 * k, &thunk, 8 ) != 8 || !thunk) break;
            if (thunk >> 63 || !tt_rd_cstr( m->base + (uint32_t)thunk + 2, iname, sizeof(iname) ) ||
                strcmp( iname, name )) continue;
            tt_rd( slots + 8 * k, &value, 8 );
            dprintf( 2, "[term-hooks] iat %s -> %s!%s slot=%#llx value=%#llx\n", m->name, dll, name,
                     (unsigned long long)(slots + 8 * k), (unsigned long long)value );
            {
                char label[96];
                snprintf( label, sizeof(label), "iat %s:%s", m->name, name );
                tt_where( label, value );
            }
            return;
        }
    }
    dprintf( 2, "[term-hooks] iat %s -> %s!%s not found\n", m->name, dll, name );
}


/* madeira [term-diff] (part of [term-hooks]): BO3's quitting thread reads blackops3.exe
 * from disk (106 MB) and computes for ~10 s before its quit routine runs. Compare, in
 * the same run: (a) the main image in memory against the file on disk, with every
 * DIR64 relocation slot accounted for (file value + load delta), so any byte our
 * loader, hotpatching or emulation left different shows up with its RVA/section;
 * (b) the program's own file buffer (a large private region holding the same PE
 * headers) against the disk, which would show a short or wrong read. Read-only: the
 * file is opened for reading, memory is read with Mach reads. */
static int tt_u32_cmp( const void *a, const void *b )
{
    uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
    return x < y ? -1 : x > y;
}

static int tt_open_file( const WCHAR *dos, int *needs_close, HANDLE *handle )
{
    static const WCHAR prefix[] = {'\\','?','?','\\',0};
    WCHAR path[320];
    UNICODE_STRING us;
    OBJECT_ATTRIBUTES attr;
    IO_STATUS_BLOCK io;
    size_t k = 0, j;
    int fd = -1;
    for (j = 0; prefix[j]; j++) path[k++] = prefix[j];
    for (j = 0; dos[j] && k < ARRAY_SIZE(path) - 1; j++) path[k++] = dos[j];
    path[k] = 0;
    us.Buffer = path;
    us.Length = (USHORT)(k * sizeof(WCHAR));
    us.MaximumLength = us.Length + sizeof(WCHAR);
    InitializeObjectAttributes( &attr, &us, OBJ_CASE_INSENSITIVE, 0, NULL );
    *handle = 0;
    if (NtOpenFile( handle, GENERIC_READ | SYNCHRONIZE, &attr, &io,
                    FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                    FILE_SYNCHRONOUS_IO_NONALERT | FILE_NON_DIRECTORY_FILE )) return -1;
    if (server_get_unix_fd( *handle, FILE_READ_DATA, &fd, needs_close, NULL, NULL ))
    {
        NtClose( *handle );
        *handle = 0;
        return -1;
    }
    return fd;
}

static size_t tt_pread( int fd, void *buffer, size_t length, uint64_t offset )
{
    size_t done = 0;
    while (done < length)
    {
        ssize_t r = pread( fd, (char *)buffer + done, length - done, (off_t)(offset + done) );
        if (r <= 0) break;
        done += (size_t)r;
    }
    return done;
}

struct tt_range { uint32_t rva, len; };

static void tt_report_ranges( const char *tag, const struct tt_range *r, unsigned n, int fd,
                              uint64_t base, const IMAGE_SECTION_HEADER *sec, unsigned nsec )
{
    unsigned i, s;
    for (i = 0; i < n; i++)
    {
        unsigned char f[32] = {0}, m[32] = {0};
        uint32_t len = r[i].len < 32 ? r[i].len : 32, off = 0;
        const char *sname = "?";
        char hf[32 * 3 + 1], hm[32 * 3 + 1];
        size_t gf, gm, b;
        for (s = 0; s < nsec; s++)
            if (r[i].rva >= sec[s].VirtualAddress && r[i].rva - sec[s].VirtualAddress < sec[s].SizeOfRawData)
            {
                static char nm[9];
                memcpy( nm, sec[s].Name, 8 ); nm[8] = 0; sname = nm;
                off = sec[s].PointerToRawData + (r[i].rva - sec[s].VirtualAddress);
                break;
            }
        gf = s < nsec ? tt_pread( fd, f, len, off ) : 0;
        gm = tt_rd( base + r[i].rva, m, len );
        for (b = 0; b < len; b++)
        {
            snprintf( hf + 3 * b, 4, b < gf ? "%02x " : "?? ", f[b] );
            snprintf( hm + 3 * b, 4, b < gm ? "%02x " : "?? ", m[b] );
        }
        dprintf( 2, "[term-diff] %s #%u rva=%#x len=%u section=%s\n", tag, i, r[i].rva, r[i].len, sname );
        dprintf( 2, "[term-diff]   file: %s\n", hf );
        dprintf( 2, "[term-diff]   mem : %s\n", hm );
    }
}

static void tt_image_diff( const struct tt_mod *m )
{
    enum { CHUNK = 1u << 20, MAX_RANGES = 96 };
    unsigned char hdr[4096], *fb = NULL, *mb = NULL;
    IMAGE_DOS_HEADER *dos = (IMAGE_DOS_HEADER *)hdr;
    IMAGE_NT_HEADERS64 *nt;
    IMAGE_SECTION_HEADER *sec;
    IMAGE_DATA_DIRECTORY rel, iat;
    uint32_t *relocs = NULL;
    size_t nrel = 0, caprel = 0;
    struct tt_range ranges[MAX_RANGES];
    unsigned nranges = 0, nsec, s;
    uint64_t delta, file_size = 0;
    int fd, needs_close = 0;
    HANDLE handle = 0;
    struct stat st;

    {
        const char *td = getenv( "MADEIRA_TERM_DIFF" );   /* off: env.MADEIRA_TERM_DIFF = 0 */
        if (td && td[0] == '0') return;
    }
    if (!m || !m->full[0]) { dprintf( 2, "[term-diff] no main module path\n" ); return; }
    fd = tt_open_file( m->full, &needs_close, &handle );
    if (fd < 0) { dprintf( 2, "[term-diff] %s: cannot open the file on disk\n", m->name ); return; }
    if (!fstat( fd, &st )) file_size = (uint64_t)st.st_size;
    if (tt_pread( fd, hdr, sizeof(hdr), 0 ) != sizeof(hdr) || dos->e_magic != IMAGE_DOS_SIGNATURE ||
        dos->e_lfanew < 0 || (size_t)dos->e_lfanew > sizeof(hdr) - sizeof(IMAGE_NT_HEADERS64) ||
        (nt = (IMAGE_NT_HEADERS64 *)(hdr + dos->e_lfanew))->Signature != IMAGE_NT_SIGNATURE ||
        nt->OptionalHeader.Magic != IMAGE_NT_OPTIONAL_HDR64_MAGIC)
    {
        dprintf( 2, "[term-diff] %s: file headers unreadable\n", m->name );
        goto done;
    }
    if (24 + (size_t)nt->FileHeader.SizeOfOptionalHeader > sizeof(hdr) - (size_t)dos->e_lfanew ||
        nt->OptionalHeader.NumberOfRvaAndSizes <= IMAGE_DIRECTORY_ENTRY_IAT)
    {
        dprintf( 2, "[term-diff] %s: optional header out of range\n", m->name );
        goto done;
    }
    sec = (IMAGE_SECTION_HEADER *)((char *)&nt->OptionalHeader + nt->FileHeader.SizeOfOptionalHeader);
    nsec = nt->FileHeader.NumberOfSections;
    if ((char *)(sec + nsec) > (char *)hdr + sizeof(hdr)) nsec = (unsigned)(((char *)hdr + sizeof(hdr) - (char *)sec) / sizeof(*sec));
    delta = m->base - nt->OptionalHeader.ImageBase;
    rel = nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_BASERELOC];
    iat = nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_IAT];
    dprintf( 2, "[term-diff] %s file size=%llu image base file=%#llx memory=%#llx delta=%#llx sections=%u "
             "reloc dir=%#x+%#x iat dir=%#x+%#x checksum=%#x timestamp=%#x\n", m->name,
             (unsigned long long)file_size, (unsigned long long)nt->OptionalHeader.ImageBase,
             (unsigned long long)m->base, (unsigned long long)delta, nsec, rel.VirtualAddress, rel.Size,
             iat.VirtualAddress, iat.Size, (unsigned)nt->OptionalHeader.CheckSum,
             (unsigned)nt->FileHeader.TimeDateStamp );

    /* relocation slots (DIR64 only), from the file, sorted */
    for (s = 0; s < nsec && rel.Size; s++)
    {
        uint32_t va = sec[s].VirtualAddress, raw = sec[s].SizeOfRawData;
        unsigned char *rb;
        uint32_t pos = 0, in_sec;
        if (rel.VirtualAddress < va || rel.VirtualAddress - va >= raw) continue;
        in_sec = rel.VirtualAddress - va;
        if (rel.Size > raw - in_sec || rel.Size > (64u << 20) || !(rb = malloc( rel.Size ))) break;
        if (tt_pread( fd, rb, rel.Size, (uint64_t)sec[s].PointerToRawData + in_sec ) == rel.Size)
        {
            while (pos + 8 <= rel.Size)
            {
                uint32_t page, bsize, e;
                memcpy( &page, rb + pos, 4 ); memcpy( &bsize, rb + pos + 4, 4 );
                if (bsize < 8 || bsize > rel.Size - pos) break;
                for (e = 8; e + 2 <= bsize; e += 2)
                {
                    uint16_t v;
                    memcpy( &v, rb + pos + e, 2 );
                    if ((v >> 12) != IMAGE_REL_BASED_DIR64) continue;
                    if (nrel == caprel)
                    {
                        size_t nc = caprel ? caprel * 2 : 65536;
                        uint32_t *nr = realloc( relocs, nc * sizeof(*nr) );
                        if (!nr) break;
                        relocs = nr; caprel = nc;
                    }
                    relocs[nrel++] = page + (v & 0xfff);
                }
                pos += bsize;
            }
        }
        free( rb );
        break;
    }
    if (nrel) qsort( relocs, nrel, sizeof(*relocs), tt_u32_cmp );
    dprintf( 2, "[term-diff] %s: %zu DIR64 relocation slots\n", m->name, nrel );

    fb = malloc( CHUNK );
    mb = malloc( CHUNK );
    if (!fb || !mb) goto done;
    for (s = 0; s < nsec; s++)
    {
        uint32_t va = sec[s].VirtualAddress, raw = sec[s].SizeOfRawData, vsize = sec[s].Misc.VirtualSize;
        uint32_t len = raw < vsize || !vsize ? raw : vsize, done_b = 0;
        uint64_t same = 0, relocated = 0, other = 0, unreadable = 0, in_iat = 0;
        unsigned first_range = nranges;
        char nm[9];
        memcpy( nm, sec[s].Name, 8 ); nm[8] = 0;
        while (done_b < len)
        {
            uint32_t n = len - done_b < CHUNK ? len - done_b : CHUNK, i;
            uint64_t other_before = other;
            size_t gf = tt_pread( fd, fb, n, (uint64_t)sec[s].PointerToRawData + done_b );
            size_t gm = tt_rd( m->base + va + done_b, mb, n );
            if (gf < n) n = (uint32_t)gf;
            for (i = 0; i < n; i++)
            {
                uint32_t rva = va + done_b + i;
                size_t lo, hi;
                if (i >= gm) { unreadable += n - i; break; }
                if (fb[i] == mb[i]) { same++; continue; }
                /* inside a DIR64 slot whose value is file + delta? */
                lo = 0; hi = nrel;
                while (lo < hi) { size_t mid = (lo + hi) / 2; if (relocs[mid] <= rva) lo = mid + 1; else hi = mid; }
                if (lo && rva - relocs[lo - 1] < 8)
                {
                    uint32_t slot = relocs[lo - 1], so = slot - (va + done_b);
                    uint64_t fv = 0, mv = 0;
                    if (slot >= va + done_b && so + 8 <= n && so + 8 <= gm)
                    {
                        memcpy( &fv, fb + so, 8 ); memcpy( &mv, mb + so, 8 );
                        if (fv + delta == mv) { relocated++; continue; }
                    }
                    else
                    {
                        /* slot straddles a chunk edge: read both values directly */
                        unsigned char f8[8];
                        if (tt_pread( fd, f8, 8, (uint64_t)sec[s].PointerToRawData + (slot - va) ) == 8 &&
                            tt_rd( m->base + slot, &mv, 8 ) == 8)
                        {
                            memcpy( &fv, f8, 8 );
                            if (fv + delta == mv) { relocated++; continue; }
                        }
                    }
                }
                if (iat.Size && rva - iat.VirtualAddress < iat.Size) { in_iat++; continue; }
                other++;
                /* writable sections change at run time: count them, list only code/read-only ranges */
                if (sec[s].Characteristics & IMAGE_SCN_MEM_WRITE) continue;
                if (nranges > first_range && ranges[nranges - 1].rva + ranges[nranges - 1].len + 16 >= rva)
                    ranges[nranges - 1].len = rva - ranges[nranges - 1].rva + 1;
                else if (nranges < MAX_RANGES && nranges - first_range < 16)
                {
                    ranges[nranges].rva = rva;
                    ranges[nranges].len = 1;
                    nranges++;
                }
            }
            if (other != other_before)
                dprintf( 2, "[term-diff] %s %s 1MB chunk rva %#x: %llu different bytes\n", m->name, nm,
                         va + done_b, (unsigned long long)(other - other_before) );
            if (!n) break;   /* a short file read ends the section */
            done_b += n;
        }
        dprintf( 2, "[term-diff] %s section %-8s rva=%#x raw=%#x chars=%#x: same=%llu reloc-explained=%llu "
                 "iat=%llu DIFFERENT=%llu unreadable=%llu ranges(listed)=%u%s\n", m->name, nm, va, len,
                 (unsigned)sec[s].Characteristics, (unsigned long long)same, (unsigned long long)relocated,
                 (unsigned long long)in_iat, (unsigned long long)other, (unsigned long long)unreadable, nranges - first_range,
                 (sec[s].Characteristics & IMAGE_SCN_MEM_WRITE) ? " (writable: ranges not listed)" : "" );
    }
    tt_report_ranges( "image", ranges, nranges, fd, m->base, sec, nsec );

    /* (b) the program's own copy of the file: a large private region starting with these headers */
    {
        uint64_t addr = 0x10000;
        unsigned regions = 0, found = 0;
        while (addr < UINT64_C(0x800000000000) && regions++ < 200000)
        {
            MEMORY_BASIC_INFORMATION mbi;
            SIZE_T got = 0;
            static const uint32_t starts[] = { 0, 0x10, 0x20, 0x40 };
            unsigned k;
            if (NtQueryVirtualMemory( NtCurrentProcess(), (void *)(uintptr_t)addr, MemoryBasicInformation,
                                      &mbi, sizeof(mbi), &got ) || !mbi.RegionSize) break;
            if (mbi.State == MEM_COMMIT && mbi.Type == MEM_PRIVATE && mbi.RegionSize >= (16u << 20) &&
                mbi.RegionSize >= file_size / 2 && !(mbi.Protect & (PAGE_NOACCESS | PAGE_GUARD)))
            {
                for (k = 0; k < ARRAY_SIZE(starts); k++)
                {
                    uint64_t b = (uint64_t)(uintptr_t)mbi.BaseAddress + starts[k];
                    unsigned char probe[512];
                    uint64_t cmp = 0, diff = 0, avail;
                    unsigned nr = 0;
                    struct tt_range br[16];
                    unsigned bi;
                    if (tt_rd( b, probe, sizeof(probe) ) != sizeof(probe) || memcmp( probe, hdr, sizeof(probe) )) continue;
                    avail = (uint64_t)(uintptr_t)mbi.BaseAddress + mbi.RegionSize - b;
                    found++;
                    while (cmp < file_size && cmp < avail)
                    {
                        size_t n = file_size - cmp < CHUNK ? file_size - cmp : CHUNK, gf, gm, i;
                        if (n > avail - cmp) n = avail - cmp;
                        gf = tt_pread( fd, fb, n, cmp );
                        gm = tt_rd( b + cmp, mb, n );
                        if (gm < n || gf < n) { n = gf < gm ? gf : gm; if (!n) break; }
                        for (i = 0; i < n; i++)
                            if (fb[i] != mb[i])
                            {
                                diff++;
                                if (nr && br[nr - 1].rva + br[nr - 1].len + 16 >= cmp + i)
                                    br[nr - 1].len = (uint32_t)(cmp + i - br[nr - 1].rva + 1);
                                else if (nr < 16) { br[nr].rva = (uint32_t)(cmp + i); br[nr].len = 1; nr++; }
                            }
                        cmp += n;
                    }
                    dprintf( 2, "[term-diff] file buffer at %#llx (region %p+%#lx): compared %llu of %llu bytes, "
                             "DIFFERENT=%llu\n", (unsigned long long)b, mbi.BaseAddress, (unsigned long)mbi.RegionSize,
                             (unsigned long long)cmp, (unsigned long long)file_size, (unsigned long long)diff );
                    for (bi = 0; bi < nr; bi++)
                        dprintf( 2, "[term-diff]   buffer diff #%u file offset %#x len %u\n", bi, br[bi].rva, br[bi].len );
                    break;
                }
            }
            addr = (uint64_t)(uintptr_t)mbi.BaseAddress + mbi.RegionSize;
        }
        if (!found) dprintf( 2, "[term-diff] no live copy of the file found in memory (freed or not a whole-file buffer)\n" );
    }
done:
    free( fb );
    free( mb );
    free( relocs );
    if (needs_close) close( fd );
    if (handle) NtClose( handle );
}

static void ios_term_hooks_dump( const void *frame, uint64_t rip, const uint64_t *gregs, void *owner )
{
    static const char *const ntdll_names[] = {
        "NtProtectVirtualMemory", "NtAllocateVirtualMemory", "NtAllocateVirtualMemoryEx", "NtFreeVirtualMemory",
        "NtQueryVirtualMemory", "NtReadVirtualMemory", "NtWriteVirtualMemory", "NtFlushInstructionCache",
        "NtTerminateProcess", "NtTerminateThread", "NtQueryInformationProcess", "NtSetInformationProcess",
        "NtQueryInformationThread", "NtSetInformationThread", "NtGetContextThread", "NtSetContextThread",
        "NtQuerySystemInformation", "NtClose", "NtCreateFile", "NtOpenFile", "NtReadFile",
        "NtQueryAttributesFile", "NtMapViewOfSection", "NtCreateSection", "NtOpenProcess", "NtContinue",
        "NtRaiseException", "KiUserExceptionDispatcher", "LdrLoadDll", "LdrGetProcedureAddress",
        "RtlAddVectoredExceptionHandler", "DbgBreakPoint", "DbgUiRemoteBreakin", "NtYieldExecution" };
    static const char *const base_names[] = {
        "VirtualProtect", "VirtualProtectEx", "VirtualQuery", "VirtualQueryEx", "VirtualAlloc", "VirtualFree",
        "IsDebuggerPresent", "CheckRemoteDebuggerPresent", "GetThreadContext", "OutputDebugStringA",
        "ExitProcess", "TerminateProcess", "GetProcAddress", "LoadLibraryExW", "FlushInstructionCache" };
    static const char *const iat_names[] = {
        "NtProtectVirtualMemory", "NtQueryVirtualMemory", "NtAllocateVirtualMemory", "NtFreeVirtualMemory",
        "NtTerminateProcess", "NtQueryInformationProcess" };
    static const char *const base_mods[] = { "kernelbase.dll", "kernel32.dll" };
    extern unsigned ios_fex_branch_history_offset( void );
    extern void ios_protect_ring_dump( uint32_t current_tid );
    struct { uint64_t magic, serial; struct { uint64_t source, target, block, hint; } edges[8]; } history;
    const char *off = getenv( "MADEIRA_TERM_HOOKS" );
    const struct tt_mod *ntdll;
    unsigned i, j, count;
    char forward[96], label[96];
    uint64_t rsp = gregs[4], stub = 0;

    if (off && off[0] == '0') return;
    tt_load_modules( owner );
    dprintf( 2, "[term-hooks] begin rev=term-hooks modules=%u rip=%#llx rsp=%#llx rbp=%#llx "
             "(read-only snapshot at the self-terminate)\n", tt_nmods, (unsigned long long)rip,
             (unsigned long long)rsp, (unsigned long long)gregs[5] );
    for (i = 0; i < tt_nmods; i++)
        dprintf( 2, "[term-hooks] module %s base=%#llx size=%#llx\n", tt_mods[i].name,
                 (unsigned long long)tt_mods[i].base, (unsigned long long)tt_mods[i].size );

    /* 1. entry points: hooked or not, and where they lead */
    ntdll = tt_mod_named( "ntdll.dll" );
    for (i = 0; i < ARRAY_SIZE(ntdll_names); i++)
    {
        uint64_t a = tt_export( ntdll, ntdll_names[i], forward, sizeof(forward) );
        snprintf( label, sizeof(label), "ntdll!%s", ntdll_names[i] );
        if (!a) { dprintf( 2, "[term-hooks] %s not exported/unreadable\n", label ); continue; }
        if (forward[0]) { dprintf( 2, "[term-hooks] %s forwarder -> %s\n", label, forward ); continue; }
        tt_follow( label, a, owner );
    }
    for (j = 0; j < ARRAY_SIZE(base_mods); j++)
    {
        const struct tt_mod *m = tt_mod_named( base_mods[j] );
        for (i = 0; i < ARRAY_SIZE(base_names); i++)
        {
            uint64_t a = tt_export( m, base_names[i], forward, sizeof(forward) );
            snprintf( label, sizeof(label), "%s!%s", base_mods[j], base_names[i] );
            if (!a) { dprintf( 2, "[term-hooks] %s not exported/unreadable\n", label ); continue; }
            if (forward[0]) { dprintf( 2, "[term-hooks] %s forwarder -> %s\n", label, forward ); continue; }
            tt_follow( label, a, owner );
        }
        /* 2. how kernelbase/kernel32 reach ntdll */
        for (i = 0; i < ARRAY_SIZE(iat_names); i++) tt_iat( m, "ntdll.dll", iat_names[i], owner );
    }

    /* 3. what reached the unix protect code */
    ios_protect_ring_dump( (uint32_t)(ULONG_PTR)NtCurrentTeb()->ClientId.UniqueThread );

    /* 4. bytes and regions around every recorded branch */
    if (frame && (j = ios_fex_branch_history_offset()) &&
        tt_rd( (uint64_t)(uintptr_t)frame + j, &history, sizeof(history) ) == sizeof(history) &&
        history.magic == UINT64_C(0x314744454742444d))
    {
        count = history.serial < 8 ? (unsigned)history.serial : 8;
        for (i = 0; i < count; i++)
        {
            unsigned slot = (unsigned)((history.serial - 1 - i) & 7);
            uint64_t s = history.edges[slot].source, t = history.edges[slot].target;
            snprintf( label, sizeof(label), "edge#%u source", i );
            tt_where( label, s );
            tt_hex( label, s >= 32 ? s - 32 : s, 80, 0 );
            snprintf( label, sizeof(label), "edge#%u target", i );
            tt_where( label, t );
            tt_hex( label, t, 64, 0 );
            tt_copy_compare( label, t, 48, owner );
            if (i == 1) stub = s;
        }
    }
    else dprintf( 2, "[term-hooks] branch history unavailable\n" );

    /* 5. the stub page the quit came from */
    if (stub)
    {
        uint64_t from = (stub & ~UINT64_C(0xff)) - 0x100;
        tt_where( "stub-page", stub );
        tt_hex( "stub-page", from, 0x300, 0 );
    }

    /* 6. registers, guest stack and RBP memory */
    dprintf( 2, "[term-hooks] regs rax=%#llx rcx=%#llx rdx=%#llx rbx=%#llx rsp=%#llx rbp=%#llx rsi=%#llx rdi=%#llx\n",
             (unsigned long long)gregs[0], (unsigned long long)gregs[1], (unsigned long long)gregs[2],
             (unsigned long long)gregs[3], (unsigned long long)gregs[4], (unsigned long long)gregs[5],
             (unsigned long long)gregs[6], (unsigned long long)gregs[7] );
    dprintf( 2, "[term-hooks] regs r8=%#llx r9=%#llx r10=%#llx r11=%#llx r12=%#llx r13=%#llx r14=%#llx r15=%#llx\n",
             (unsigned long long)gregs[8], (unsigned long long)gregs[9], (unsigned long long)gregs[10],
             (unsigned long long)gregs[11], (unsigned long long)gregs[12], (unsigned long long)gregs[13],
             (unsigned long long)gregs[14], (unsigned long long)gregs[15] );
    for (i = 0; i < 16; i++)
    {
        snprintf( label, sizeof(label), "reg%u-points-to", i );
        if (gregs[i] >= 0x10000 && gregs[i] < UINT64_C(0x800000000000)) tt_where( label, gregs[i] );
    }
    tt_where( "stack", rsp );
    for (i = 0; i < 64; i++)
    {
        uint64_t q = 0;
        const struct tt_mod *m;
        if (tt_rd( rsp + 8 * i, &q, 8 ) != 8) { dprintf( 2, "[term-hooks] stack +%#x unreadable\n", 8 * i ); break; }
        m = tt_mod_at( q );
        dprintf( 2, "[term-hooks] stack +%03x: %016llx %s%s%s%llx\n", 8 * i, (unsigned long long)q,
                 m ? m->name : "", m ? "+" : "", m ? "0x" : "", (unsigned long long)(m ? q - m->base : 0) );
    }
    if (gregs[5] >= 0x10000 && gregs[5] < UINT64_C(0x800000000000))
    {
        tt_where( "rbp", gregs[5] );
        /* [term-ring]: the whole checker frame, 1 KB below and above RBP */
        tt_hex( "rbp-mem", gregs[5] >= 0x400 ? gregs[5] - 0x400 : gregs[5], 0x800, 1 );
    }
    /* 7. [term-diff]: the main image vs its file, and the program's own copy of the file */
    {
        PEB peb;
        const struct tt_mod *main_mod = NULL;
        if (owner && tt_rd( (uint64_t)(uintptr_t)owner, &peb, sizeof(peb) ) == sizeof(peb))
            main_mod = tt_mod_at( (uint64_t)(uintptr_t)peb.ImageBaseAddress );
        tt_image_diff( main_mod );
    }
    dprintf( 2, "[term-hooks] end rev=term-hooks\n" );
}

static int ios_dump_guest_instruction( HANDLE handle, LONG exit_code, uint64_t rip, void *owner )
{
    extern int ios_jit_guest_code_window( uint64_t, uint64_t *, uint64_t *, size_t * );
    extern void *ios_jit_translate_addr_for_owner( void *, void * );
    static unsigned reports;
    uint64_t image = 0, start = 0, copy, pe_valid, copy_valid, complete;
    unsigned char pe_bytes[48] = {0}, copy_bytes[48] = {0};
    size_t length = 0;
    unsigned report;

    if ((handle && handle != NtCurrentProcess()) ||
        (exit_code != (LONG)STATUS_PRIVILEGED_INSTRUCTION &&
         exit_code != (LONG)STATUS_ILLEGAL_INSTRUCTION)) return 0;
    report = __atomic_fetch_add( &reports, 1, __ATOMIC_RELAXED );
    if (report >= 16) return 0;
    if (!ios_jit_guest_code_window( rip, &image, &start, &length ) ||
        !length || length > 48 || start > rip || rip - start >= length)
    {
        dprintf( 2, "[guest-insn] #%u code=%08x rip=%#llx: no registered x64 text window\n",
                 report + 1, (unsigned)exit_code, (unsigned long long)rip );
        return 0;
    }
    dprintf( 2, "[guest-insn] #%u code=%08x rip=%#llx image=%#llx rva=%#llx "
             "window=%#llx length=%zu opcode-offset=%llu owner=%p\n", report + 1,
             (unsigned)exit_code, (unsigned long long)rip, (unsigned long long)image,
             (unsigned long long)(rip - image), (unsigned long long)start, length,
             (unsigned long long)(rip - start), owner );
    pe_valid = ios_guest_instruction_read( "PE", start, length, pe_bytes );
    copy = (uint64_t)(uintptr_t)ios_jit_translate_addr_for_owner( (void *)(uintptr_t)start, owner );
    if (!copy || copy == start)
    {
        dprintf( 2, "[guest-insn] COPY: no separate mapping\n" );
        return 1;
    }
    copy_valid = ios_guest_instruction_read( "COPY", copy, length, copy_bytes );
    complete = ((uint64_t)1 << length) - 1;
    dprintf( 2, "[guest-insn] PE/COPY snapshot=%s\n",
             pe_valid != complete || copy_valid != complete ? "INCOMPLETE" :
             memcmp( pe_bytes, copy_bytes, length ) ? "DIFFER" : "MATCH" );
    return 1;
}
#endif

/******************************************************************************
 *              NtTerminateProcess  (NTDLL.@)
 */
NTSTATUS WINAPI NtTerminateProcess( HANDLE handle, LONG exit_code )
{
    unsigned int ret;
    BOOL self;

#ifdef WINE_IOS
    if ((unsigned int)exit_code == 0xE0000008u && handle == NtCurrentProcess())
        ios_term_oom_record( NtCurrentTeb() );
    if (handle == NtCurrentProcess() || !handle)
    {
        /* madeira [read-record] (env.MADEIRA_READ_RECORD = 1, per game; log only): file.c */
        extern void ios_read_record_dump( unsigned int exit_code );
        ios_read_record_dump( exit_code );
        if (exit_code)
        {
            extern void ios_last_files_dump( unsigned int exit_code );   /* [last-files] file.c */
            ios_last_files_dump( exit_code );
        }
    }
    {
        static int term_log_count = 0;
        /* iOS-Madeira [term-stack] (task#29): also fire on ANY nonzero exit_code
         * (capped) so Steam's deliberate ExitProcess(-104) bootstrapper bail is
         * captured — the first-3 slots are consumed by early exit-0 procs
         * (cmd/start.exe) before steam.exe ever runs. The dump below (guest RIP +
         * emulator-stack code-address scan) names which steam.exe code path bails. */
        /* madeira [term-trace]: env.MADEIRA_TERM_TRACE = 1 lifts the exit-0 cap to 24, so
         * early helper exits cannot use up the slots before the game's own exit. */
        const char *tt_cap = getenv( "MADEIRA_TERM_TRACE" );
        const int tt_on = tt_cap && tt_cap[0] == '1';
        /* At most 3 of the 24 per thread: a program that faults again and again while it ends (Scott Pilgrim: 22 lines from
         * one thread) used them all up, and the end of upc.exe after it was never written. */
        static __thread int term_by_thread;
        if (term_by_thread++ >= 3) ;
        else if (term_log_count < 3 || ((exit_code != 0 || tt_on) && term_log_count < 24)) {
            term_log_count++;
            extern volatile uint64_t g_wine_dispatcher_count;
            extern volatile uint64_t g_wine_unix_call_count;
            ERR("NtTerminateProcess(handle=%p, exit_code=0x%x) syscalls=%llu unix_calls=%llu\n",
                handle, (unsigned int)exit_code,
                (unsigned long long)g_wine_dispatcher_count,
                (unsigned long long)g_wine_unix_call_count);
            /* [exit-args] (with MADEIRA_REPORT_TRACE = 1 only) what the program was started with, for one that ends itself with an error code
             * (a refused argument is a common reason). Sign-in values are hidden (madeira_redact.h). */
            const char *report_trace = getenv( "MADEIRA_REPORT_TRACE" );
            if (report_trace && report_trace[0] == '1' && exit_code && (handle == NtCurrentProcess() || !handle))
            {
                PEB *args_peb = NtCurrentTeb()->Peb;
                RTL_USER_PROCESS_PARAMETERS *args = args_peb ? args_peb->ProcessParameters : NULL;
                const WCHAR *cl = args ? args->CommandLine.Buffer : NULL;
                unsigned int i = 0, len = cl ? args->CommandLine.Length / sizeof(WCHAR) : 0;
                BOOL quoted = FALSE;

                for (; i < len && (quoted || (cl[i] != ' ' && cl[i] != '\t')); i++) if (cl[i] == '"') quoted = !quoted;
                while (i < len && (cl[i] == ' ' || cl[i] == '\t')) i++;
                ERR( "[exit-args] failed with exit code %#x, was started with %s\n", (unsigned int)exit_code,
                     i < len ? madeira_debugstr_cmdline_wn( cl + i, len - i ) : "no arguments" );
            }
            /* task #24: Thumper's settings page deliberately calls
             * ExitProcess(-1) from a fresh thread with no preceding
             * exception — the deciding code is invisible. Dump the calling
             * thread's guest x64 state: RIP, gregs, and return-address-
             * looking qwords on the guest stack (attributed offline via the
             * [jit-pool]/load-order tables). FEX state layout: rip@0x18,
             * gregs@0x20 (CoreState.h); cpuarea+0x30 = FEX state ptr (same
             * offset the [fault_rip] probe uses). dprintf not ERR — this
             * must survive err-channel muting. */
            {
                TEB *cur_teb = NtCurrentTeb();
                CHPE_V2_CPU_AREA_INFO *cpuarea = cur_teb ? cur_teb->ChpeV2CpuAreaInfo : NULL;
                void *fex_state = cpuarea ? *(void **)((char *)cpuarea + 0x30) : NULL;
                if (fex_state)
                {
                    const uint64_t *fx = (const uint64_t *)fex_state;
                    uint64_t rip = fx[0x18 / 8];
                    const uint64_t *gregs = &fx[0x20 / 8];
                    uint64_t sbase = (uint64_t)cpuarea->EmulatorStackBase;
                    uint64_t slimit = (uint64_t)cpuarea->EmulatorStackLimit;
                    uint64_t rsp = 0;
                    unsigned callsites = 0;
                    int guest_diag;
                    int gi, hits = 0;
                    dprintf(2, "[term-stack] rip=%llx stack=[%llx..%llx]\n",
                            (unsigned long long)rip, (unsigned long long)slimit,
                            (unsigned long long)sbase);
                    guest_diag = ios_dump_guest_instruction( handle, exit_code, rip, cur_teb->Peb );
                    if (guest_diag)
                    {
                        extern int ios_jit_guest_code_window( uint64_t, uint64_t *, uint64_t *, size_t * );
                        uint64_t image = 0, start = 0, fault_image = 0, fault_start = 0;
                        size_t length = 0, fault_length = 0;
                        /* Show earlier bytes only inside the same registered image. */
                        if (rip >= 32 && ios_jit_guest_code_window( rip, &fault_image, &fault_start, &fault_length ) &&
                            ios_jit_guest_code_window( rip - 32, &image, &start, &length ) && image == fault_image)
                            ios_guest_code_pair( "before-rip", rip - 32, cur_teb->Peb );
                        ios_guest_block_dump( fx[0], rip, cur_teb->Peb, 0 );
                        ios_guest_branch_history_dump( fex_state, rip, cur_teb->Peb );
                    }
                    else if (handle == NtCurrentProcess() || !handle)
                    {
                        /* madeira [term-trace] (env.MADEIRA_TERM_TRACE = 1, per game; off by default):
                         * a program that ends ITSELF with no exception (BO3 0.2.88: a thread calls
                         * NtTerminateProcess(self, 0) from a stub on a stack it built, after ~70k log
                         * lines of syscall-free guest code). Show the last 8 executed branches (FEX
                         * exits) and the block that ran, so the deciding code is named. Diagnostic
                         * only: nothing is changed. */
                        if (tt_on)
                        {
                            dprintf( 2, "[term-trace] self-terminate exit_code=0x%x rip=%#llx: last branches follow\n",
                                     (unsigned int)exit_code, (unsigned long long)rip );
                            ios_guest_branch_history_dump( fex_state, rip, cur_teb->Peb );
                            ios_guest_block_dump( fx[0], rip, cur_teb->Peb, 0 );
                            ios_term_hooks_dump( fex_state, rip, gregs, cur_teb->Peb );
                            /* madeira [term-ring]: the last 4096 guest blocks this thread entered
                             * (needs env.MADEIRA_BLOCK_RING = 1), so the check that chose the quit
                             * path is in the log. Read-only; off with env.MADEIRA_TERM_HOOKS = 0. */
                            {
                                extern void ios_block_ring_dump( uintptr_t teb, unsigned max_entries, const char *why );
                                const char *th = getenv( "MADEIRA_TERM_HOOKS" );
                                if (!(th && th[0] == '0'))
                                    ios_block_ring_dump( (uintptr_t)cur_teb, 4096, "self-terminate" );
                            }
                        }
                    }
                    dprintf(2, "[term-stack] g0-7: %llx %llx %llx %llx %llx %llx %llx %llx\n",
                            gregs[0], gregs[1], gregs[2], gregs[3],
                            gregs[4], gregs[5], gregs[6], gregs[7]);
                    dprintf(2, "[term-stack] g8-15: %llx %llx %llx %llx %llx %llx %llx %llx\n",
                            gregs[8], gregs[9], gregs[10], gregs[11],
                            gregs[12], gregs[13], gregs[14], gregs[15]);

                    /* ml661: the REAL unwind runs first — it is the only thing
                     * here that produces frames rather than candidates. The
                     * ml660 CALL-validated scan below stays as corroboration
                     * (and as the fallback when .pdata is missing or the guest
                     * stack is too damaged to walk). */
                    ios_dump_std_handles( "at-terminate" );
                    ios_unwind_dump( rip, gregs, "term" );
                    /* rsp: prefer a greg inside the cpuarea's recorded range,
                     * but the live FEX stack can differ (seq-3656 run: rsp
                     * pair 0x1613ffxxx vs recorded [0x1514a0000..0x1514e0000])
                     * — fall back to any pointer-looking greg whose memory
                     * reads back. Use mach reads so a bad candidate can't
                     * fault the caller. */
                    for (gi = 0; gi < 16; gi++)
                        if (gregs[gi] >= slimit && gregs[gi] < sbase) { rsp = gregs[gi]; break; }
                    {
                        extern unsigned long long ios_jit_module_base_for_va(unsigned long long va, unsigned long long *size_out);
                        static uint64_t stack_buf[512];
                        int cand;
                        char chain[150] = "";   /* [exit-callers] */
                        size_t chain_len = 0;
                        for (cand = -1; cand < 16 && hits == 0; cand++)
                        {
                            uint64_t try_sp = (cand < 0) ? rsp : gregs[cand];
                            mach_vm_size_t got_sb = 0;
                            int wi, nw;
                            if (!try_sp || (try_sp & 7) || try_sp < 0x100000000ULL ||
                                try_sp >= 0x800000000000ULL) continue;
                            if (mach_vm_read_overwrite( mach_task_self(), (mach_vm_address_t)try_sp,
                                    sizeof(stack_buf), (mach_vm_address_t)stack_buf, &got_sb ) != KERN_SUCCESS ||
                                got_sb < 64) continue;
                            nw = (int)(got_sb / 8);
                            for (wi = 0; wi < nw && hits < 24; wi++)
                            {
                                uint64_t v = stack_buf[wi];
                                unsigned long long msz = 0;
                                unsigned long long mbase = ios_jit_module_base_for_va( v, &msz );
                                if (!mbase) continue;

                                /* ml660: IS THIS A RETURN ADDRESS, OR JUST A CODE-LIKE VALUE?
                                 *
                                 * The old scan printed every stack qword that landed inside a
                                 * module, which mixes live return addresses with dead frames,
                                 * spilled function pointers and vtable entries. Book of the
                                 * Dead's fast-fail produced a dozen such lines and none of them
                                 * could be trusted as the caller.
                                 *
                                 * A REAL return address always has a CALL immediately before it.
                                 * Check the bytes at v-5 and v-2..v-7 for the two x64 forms:
                                 *   E8 rel32                     (5 bytes, direct)
                                 *   FF /2  with modrm.reg == 2   (2-7 bytes, indirect)
                                 * That single test discards most of the noise. It is a VALIDATED
                                 * HEURISTIC, not an unwind — a true .pdata/UNWIND_INFO walk is
                                 * still owed — but it turns address soup into a chain worth
                                 * reading. Unvalidated entries are still shown, marked, so a
                                 * missed CALL form cannot hide the real caller. */
                                unsigned call_length = 0;
                                int32_t call_relative = 0;
                                const char *kind = ios_guest_return_kind( v, &call_length, &call_relative );
                                if (guest_diag && kind[0] != ' ' && callsites < 8)
                                {
                                    callsites++;
                                    ios_guest_call_dump( v, call_length, call_relative, kind[0] == 'C',
                                                         wi * 8, rip, cur_teb->Peb );
                                }
                                if (kind[0] == ' ' && hits >= 8) continue;   /* keep the log honest but bounded */
                                /* name via export directory of the map view */
                                {
                                    /* Checked reads only (as in ios_unwind_dump): the table keeps a DLL that was
                                     * unloaded, and a plain read of its header faulted here. The fault made
                                     * NtTerminateProcess RETURN, so the program went on after its own exit
                                     * (Scott Pilgrim, 24 times, until the line cap switched this dump off). */
                                    const char *mname = "?";
                                    unsigned char mz[2];
                                    unsigned int e_lf, exp_rva, name_rva;
                                    static char nb[33];
                                    if (ios_unw_read( mbase, mz, 2 ) && mz[0] == 'M' && mz[1] == 'Z')
                                    {
                                        mname = "(exe)";
                                        if (ios_unw_rd32( mbase + 0x3c, &e_lf ) && e_lf < 0x1000 &&
                                            ios_unw_rd32( mbase + e_lf + 0x88, &exp_rva ) && exp_rva && exp_rva < msz &&
                                            ios_unw_rd32( mbase + exp_rva + 0x0c, &name_rva ) && name_rva && name_rva < msz &&
                                            ios_unw_read( mbase + name_rva, nb, sizeof(nb) - 1 ))
                                        { nb[sizeof(nb) - 1] = 0; mname = nb; }
                                    }
                                    dprintf(2, "[term-stack] ml660 sp+%03x: %s %llx  %.32s+0x%llx\n",
                                            wi * 8, kind, (unsigned long long)v, mname,
                                            (unsigned long long)(v - mbase));
                                    if (kind[0] == 'C' && chain_len + 48 < sizeof(chain))
                                        chain_len += snprintf( chain + chain_len, sizeof(chain) - chain_len, " %.24s+0x%llx",
                                                               mname, (unsigned long long)(v - mbase) );
                                }
                                hits++;
                            }
                            if (hits)
                                dprintf(2, "[term-stack] used %s=0x%llx, scanned %d qwords, %d code-like\n",
                                        cand < 0 ? "cpuarea-rsp" : "greg", (unsigned long long)try_sp, nw, hits);
                        }
                        if (!hits) dprintf(2, "[term-stack] no readable stack candidate produced hits\n");
                        /* one line that Get Help keeps (its key word is "failed"): who asked for the end */
                        if (exit_code && (handle == NtCurrentProcess() || !handle))
                            dprintf( 2, "[exit-callers] tid=%04x failed with exit code 0x%x, called from:%s\n",
                                     (unsigned int)GetCurrentThreadId(), (unsigned int)exit_code,
                                     chain_len ? chain : " no module" );
                    }
                }
                else dprintf(2, "[term-stack] no FEX state on this thread (cpuarea=%p)\n", (void *)cpuarea);
            }
        }
    }
    /* iOS-Madeira ml659: THE 0xc0000409 -> THREAD-TERMINATE HACK IS GONE.
     *
     * From 2026-05-13 until now this converted a whole-process fast-fail into a
     * single thread death, so "the game continues". Its own comment called it a
     * brutal survival hack to be removed once the underlying FEX issue was fixed.
     * It was never removed, and it silently violates Windows fast-fail semantics
     * for EVERY guest.
     *
     * What it actually costs: Book of the Dead executes a DELIBERATE
     *     mov ecx, 5        ; FAST_FAIL_INVALID_ARG
     *     int 0x29
     * at UnityPlayer.dll+0x116246c. Wine correctly called NtTerminateProcess,
     * this hack killed only tid 007c — Unity's MAIN thread — and left ~60 job
     * workers blocked in ordinary waits forever. The app looked FROZEN while it
     * was really a zombie process. Diagnosing that cost a run, and would have
     * cost more: nothing in the log says "the process should have died here".
     *
     * ⚠️ 0xc0000409 is STATUS_STACK_BUFFER_OVERRUN by NAME ONLY. It is the
     * generic __fastfail status; the real reason is the fast-fail CODE in ecx.
     * Code 5 is FAST_FAIL_INVALID_ARG (an MSVC/CRT invalid-parameter failure),
     * NOT a stack overrun. Reading the name as "stack cookie" is what led to the
     * FEX-miscompiles-cookies theory that justified this hack.
     *
     * ⛔ NOT restricted to one title. A game-specific carve-out would be a
     * per-app hack, which this project does not do — fix the accuracy gap.
     *
     * ⚠️ RISK, STATED PLAINLY: Thumper has depended on this since May. If its
     * fast-fail is genuinely spurious (a real FEX bug with stack cookies) it may
     * now die during init. That regression is INFORMATION — it exposes the bug
     * this hack has been hiding — but it is a regression. The [term-stack] dump
     * above still fires and names the faulting module. */
    /* iOS: if THIS pseudo-process is already exiting and this is the
     * self-terminate call (the -1 pseudo-handle from RtlExitUserProcess),
     * go directly to exit_process. The server may return self=false because
     * it already processed the termination, causing an infinite loop.
     * Per-process flag: a global one poisons every other pseudo-process's
     * exit once the first dies (2026-07-05 3-deep-tree bug) — and worse,
     * would force-exit a process that merely KILLS another (handle != -1),
     * which Steam does to its helpers. */
    extern BOOL *ios_process_exiting_ptr(void);
    BOOL *exiting_flag = ios_process_exiting_ptr();
    if (*exiting_flag && handle == (HANDLE)~(ULONG_PTR)0)
    {
        ERR("NtTerminateProcess: process_exiting=1, forcing exit_process(%d)\n", (int)exit_code);
        exit_process( exit_code );
        /* noreturn */
    }
#endif
#ifdef WINE_IOS
    /* kill-reap. From the BCD fork by thebcd69 (build/ntdll-unix/process_ios.c, GPL-3.0; see LICENSE-BCD.md), changed for Madeira 2026-12-24.
     * A program that ANOTHER program ends (Ubisoft Connect's game starter ends the copy it could not inject into) never runs
     * its own exit here, so its code buffers, window and handles stayed allocated for the rest of the session.
     * env.MADEIRA_KILL_REAP = 1 (off without it) runs the teardown the storm guard already uses for a child ended from outside.
     * Ask the server who it is before it dies. */
    void *reap_peb = NULL;
    if (handle && handle != NtCurrentProcess())
    {
        const char *reap = getenv( "MADEIRA_KILL_REAP" );
        PROCESS_BASIC_INFORMATION pbi;

        if (reap && reap[0] == '1' && !reap[1] &&
            !NtQueryInformationProcess( handle, ProcessBasicInformation, &pbi, sizeof(pbi), NULL ))
            reap_peb = pbi.PebBaseAddress;
    }
#endif
    SERVER_START_REQ( terminate_process )
    {
        req->handle    = wine_server_obj_handle( handle );
        req->exit_code = exit_code;
        ret = wine_server_call( req );
        self = reply->self;
        exit_code = reply->exit_code;
    }
    SERVER_END_REQ;
#ifdef WINE_IOS
    if (reap_peb && !ret && !self && reap_peb != NtCurrentTeb()->Peb)
    {   /* kill-reap: a live child only, never the owner of the fixed-base image */
        extern int ios_exe_win_owned_by( void *peb );
        extern int ios_end_child_process_async( void *peb, int status );

        if (!ios_exe_win_owned_by( reap_peb ) && ios_end_child_process_async( reap_peb, (int)exit_code ))
            dprintf( 2, "[kill-reap] process peb=%p ended by another process (exit code 0x%x): its code buffers, window and "
                        "handles are released as an exit would (MADEIRA_KILL_REAP=1)\n", reap_peb, (unsigned int)exit_code );
    }
#endif
    if (self)
    {
#ifdef WINE_IOS
        /* Wine 11.22 order: a process already marked exiting exits with the code the
         * server recorded, whatever handle this call used. */
        if (*exiting_flag) exit_process( exit_code );
        else if (!handle) *exiting_flag = TRUE;
        else abort_process( exit_code );
#else
        if (process_exiting) exit_process( exit_code );
        else if (!handle) process_exiting = TRUE;
        else abort_process( exit_code );
#endif
    }
    return ret;
}


#if defined(HAVE_MACH_MACH_H)

void fill_vm_counters( VM_COUNTERS_EX *pvmi, int unix_pid )
{
#if defined(MACH_TASK_BASIC_INFO)
    struct mach_task_basic_info info;
    mach_msg_type_number_t infoCount;
    /* madeira [vm-counters]: after Highball (github.com/gauthierpiarrette/highball-engine, patches-arm64/0039,
     * LGPL-2.1-or-later). virtual_size counts every address range the app has reserved, 400 to 480 GB here, and a
     * game reads it as the memory it has committed. The physical footprint is the closest figure iOS keeps.
     * env.MADEIRA_VM_COUNTERS = 0: virtual_size, as before. */
    const char *sw = getenv( "MADEIRA_VM_COUNTERS" );
    task_vm_info_data_t vm;
    mach_msg_type_number_t vmCount = TASK_VM_INFO_COUNT;

    if (unix_pid != -1) return; /* FIXME: Retrieve information for other processes. */

    infoCount = MACH_TASK_BASIC_INFO_COUNT;
    if(task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &infoCount) == KERN_SUCCESS)
    {
        pvmi->VirtualSize = info.resident_size + info.virtual_size;
        pvmi->PagefileUsage = info.virtual_size;
        pvmi->WorkingSetSize = info.resident_size;
        pvmi->PeakWorkingSetSize = info.resident_size_max;
        if (!(sw && sw[0] == '0' && !sw[1]) &&
            task_info( mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &vmCount ) == KERN_SUCCESS && vm.phys_footprint)
        {
            static ULONG64 peak;
            ULONG64 used = vm.phys_footprint, old = __atomic_load_n( &peak, __ATOMIC_RELAXED );

            while (old < used && !__atomic_compare_exchange_n( &peak, &old, used, 0, __ATOMIC_RELAXED, __ATOMIC_RELAXED )) {}
            if (old < used) old = used;
            pvmi->PagefileUsage = used;
            pvmi->PeakPagefileUsage = old;
            pvmi->VirtualSize = used + info.resident_size;
            pvmi->PeakVirtualSize = old + max( info.resident_size, info.resident_size_max );
        }
    }
#endif
}

#elif defined(linux)

void fill_vm_counters( VM_COUNTERS_EX *pvmi, int unix_pid )
{
    FILE *f;
    char line[256], path[26];
    unsigned long value;

    if (unix_pid == -1)
        strcpy( path, "/proc/self/status" );
    else
        snprintf( path, sizeof(path), "/proc/%u/status", unix_pid);
    f = fopen( path, "r" );
    if (!f) return;

    while (fgets(line, sizeof(line), f))
    {
        if (sscanf(line, "VmPeak: %lu", &value))
            pvmi->PeakVirtualSize = (ULONG64)value * 1024;
        else if (sscanf(line, "VmSize: %lu", &value))
            pvmi->VirtualSize = (ULONG64)value * 1024;
        else if (sscanf(line, "VmHWM: %lu", &value))
            pvmi->PeakWorkingSetSize = (ULONG64)value * 1024;
        else if (sscanf(line, "VmRSS: %lu", &value))
            pvmi->WorkingSetSize = (ULONG64)value * 1024;
        else if (sscanf(line, "RssAnon: %lu", &value))
            pvmi->PagefileUsage += (ULONG64)value * 1024;
        else if (sscanf(line, "VmSwap: %lu", &value))
            pvmi->PagefileUsage += (ULONG64)value * 1024;
    }
    pvmi->PeakPagefileUsage = pvmi->PagefileUsage;

    fclose(f);
}

#elif defined(HAVE_LIBPROCSTAT)

void fill_vm_counters( VM_COUNTERS_EX *pvmi, int unix_pid )
{
    struct procstat *pstat;
    struct kinfo_proc *kip;
    unsigned int proc_count;

    pstat = procstat_open_sysctl();
    if (pstat)
    {
        kip = procstat_getprocs( pstat, KERN_PROC_PID, unix_pid == -1 ? getpid() : unix_pid, &proc_count );
        if (kip)
        {
            pvmi->VirtualSize = kip->ki_size;
            pvmi->PeakVirtualSize = kip->ki_size;
            pvmi->WorkingSetSize = kip->ki_rssize << PAGE_SHIFT;
            pvmi->PeakWorkingSetSize = kip->ki_rusage.ru_maxrss * 1024;
            procstat_freeprocs( pstat, kip );
        }
        procstat_close( pstat );
    }
}

#else

void fill_vm_counters( VM_COUNTERS_EX *pvmi, int unix_pid )
{
    /* FIXME : real data */
}

#endif

#define UNIMPLEMENTED_INFO_CLASS(c) \
    case c: \
        FIXME( "(process=%p) Unimplemented information class: " #c "\n", handle); \
        ret = STATUS_INVALID_INFO_CLASS; \
        break

/**********************************************************************
 *           NtQueryInformationProcess  (NTDLL.@)
 */
NTSTATUS WINAPI NtQueryInformationProcess( HANDLE handle, PROCESSINFOCLASS class, void *info,
                                           ULONG size, ULONG *ret_len )
{
    unsigned int ret = STATUS_SUCCESS;
    ULONG len = 0;

    TRACE( "(%p,0x%08x,%p,0x%08x,%p)\n", handle, class, info, size, ret_len );

    switch (class)
    {
    UNIMPLEMENTED_INFO_CLASS(ProcessBasePriority);
    UNIMPLEMENTED_INFO_CLASS(ProcessRaisePriority);
    UNIMPLEMENTED_INFO_CLASS(ProcessExceptionPort);
    UNIMPLEMENTED_INFO_CLASS(ProcessAccessToken);
    UNIMPLEMENTED_INFO_CLASS(ProcessLdtInformation);
    UNIMPLEMENTED_INFO_CLASS(ProcessLdtSize);
    UNIMPLEMENTED_INFO_CLASS(ProcessIoPortHandlers);
    UNIMPLEMENTED_INFO_CLASS(ProcessPooledUsageAndLimits);
    UNIMPLEMENTED_INFO_CLASS(ProcessWorkingSetWatch);
    UNIMPLEMENTED_INFO_CLASS(ProcessUserModeIOPL);
    UNIMPLEMENTED_INFO_CLASS(ProcessEnableAlignmentFaultFixup);
    UNIMPLEMENTED_INFO_CLASS(ProcessWx86Information);
    UNIMPLEMENTED_INFO_CLASS(ProcessDeviceMap);
    UNIMPLEMENTED_INFO_CLASS(ProcessForegroundInformation);
    UNIMPLEMENTED_INFO_CLASS(ProcessLUIDDeviceMapsEnabled);
    UNIMPLEMENTED_INFO_CLASS(ProcessBreakOnTermination);
    UNIMPLEMENTED_INFO_CLASS(ProcessHandleTracing);

    case ProcessBasicInformation:
        {
            PROCESS_BASIC_INFORMATION pbi;
            const ULONG_PTR affinity_mask = get_system_affinity_mask();

            if (size >= sizeof(PROCESS_BASIC_INFORMATION))
            {
                if (!info) ret = STATUS_ACCESS_VIOLATION;
                else
                {
                    SERVER_START_REQ(get_process_info)
                    {
                        req->handle = wine_server_obj_handle( handle );
                        if ((ret = wine_server_call( req )) == STATUS_SUCCESS)
                        {
                            pbi.ExitStatus = reply->exit_code;
                            pbi.PebBaseAddress = wine_server_get_ptr( reply->peb );
                            pbi.AffinityMask = reply->affinity & affinity_mask;
                            pbi.BasePriority = reply->base_priority;
                            pbi.UniqueProcessId = reply->pid;
                            pbi.InheritedFromUniqueProcessId = reply->ppid;
                            if (is_old_wow64())
                            {
                                if (!is_machine_64bit( reply->machine ))
                                    pbi.PebBaseAddress = (PEB *)((char *)pbi.PebBaseAddress + 0x1000);
                                else
                                    pbi.PebBaseAddress = NULL;
                            }
                        }
                    }
                    SERVER_END_REQ;

                    memcpy( info, &pbi, sizeof(PROCESS_BASIC_INFORMATION) );
                    len = sizeof(PROCESS_BASIC_INFORMATION);
                }
                if (size > sizeof(PROCESS_BASIC_INFORMATION)) ret = STATUS_INFO_LENGTH_MISMATCH;
            }
            else
            {
                len = sizeof(PROCESS_BASIC_INFORMATION);
                ret = STATUS_INFO_LENGTH_MISMATCH;
            }
        }
        break;

    case ProcessIoCounters:
        {
            IO_COUNTERS pii;

            if (size >= sizeof(IO_COUNTERS))
            {
                if (!info) ret = STATUS_ACCESS_VIOLATION;
                else if (!handle) ret = STATUS_INVALID_HANDLE;
                else
                {
                    /* FIXME : real data */
                    memset(&pii, 0 , sizeof(IO_COUNTERS));
                    memcpy(info, &pii, sizeof(IO_COUNTERS));
                    len = sizeof(IO_COUNTERS);
                }
                if (size > sizeof(IO_COUNTERS)) ret = STATUS_INFO_LENGTH_MISMATCH;
            }
            else
            {
                len = sizeof(IO_COUNTERS);
                ret = STATUS_INFO_LENGTH_MISMATCH;
            }
        }
        break;

    case ProcessVmCounters:
        {
            VM_COUNTERS_EX pvmi;

            /* older Windows versions don't have the PrivateUsage field */
            if (size >= sizeof(VM_COUNTERS))
            {
                if (!info) ret = STATUS_ACCESS_VIOLATION;
                else
                {
                    memset(&pvmi, 0, sizeof(pvmi));
                    if (handle == GetCurrentProcess()) fill_vm_counters( &pvmi, -1 );
                    else
                    {
                        SERVER_START_REQ(get_process_vm_counters)
                        {
                            req->handle = wine_server_obj_handle( handle );
                            if (!(ret = wine_server_call( req )))
                            {
                                pvmi.PeakVirtualSize = reply->peak_virtual_size;
                                pvmi.VirtualSize = reply->virtual_size;
                                pvmi.PeakWorkingSetSize = reply->peak_working_set_size;
                                pvmi.WorkingSetSize = reply->working_set_size;
                                pvmi.PagefileUsage = reply->pagefile_usage;
                                pvmi.PeakPagefileUsage = reply->peak_pagefile_usage;
                            }
                        }
                        SERVER_END_REQ;
                        if (ret) break;
                    }
                    if (size >= sizeof(VM_COUNTERS_EX))
                        pvmi.PrivateUsage = pvmi.PagefileUsage;
                    len = size;
                    if (len != sizeof(VM_COUNTERS)) len = sizeof(VM_COUNTERS_EX);
                    memcpy(info, &pvmi, min(size, sizeof(pvmi)));
                }
                if (size != sizeof(VM_COUNTERS) && size != sizeof(VM_COUNTERS_EX))
                    ret = STATUS_INFO_LENGTH_MISMATCH;
            }
            else
            {
                len = sizeof(pvmi);
                ret = STATUS_INFO_LENGTH_MISMATCH;
            }
        }
        break;

    case ProcessTimes:
        {
            KERNEL_USER_TIMES pti = {{{0}}};

            if (size >= sizeof(KERNEL_USER_TIMES))
            {
                if (!info) ret = STATUS_ACCESS_VIOLATION;
                else if (!handle) ret = STATUS_INVALID_HANDLE;
                else
                {
                    long ticks = sysconf(_SC_CLK_TCK);
                    struct tms tms;

                    /* FIXME: user/kernel times only work for current process */
                    if (ticks && times( &tms ) != -1)
                    {
                        pti.UserTime.QuadPart = (ULONGLONG)tms.tms_utime * 10000000 / ticks;
                        pti.KernelTime.QuadPart = (ULONGLONG)tms.tms_stime * 10000000 / ticks;
                    }

                    SERVER_START_REQ(get_process_info)
                    {
                        req->handle = wine_server_obj_handle( handle );
                        if ((ret = wine_server_call( req )) == STATUS_SUCCESS)
                        {
                            pti.CreateTime.QuadPart = reply->start_time;
                            pti.ExitTime.QuadPart = reply->end_time;
                        }
                    }
                    SERVER_END_REQ;

                    memcpy(info, &pti, sizeof(KERNEL_USER_TIMES));
                    len = sizeof(KERNEL_USER_TIMES);
                }
                if (size > sizeof(KERNEL_USER_TIMES)) ret = STATUS_INFO_LENGTH_MISMATCH;
            }
            else
            {
                len = sizeof(KERNEL_USER_TIMES);
                ret = STATUS_INFO_LENGTH_MISMATCH;
            }
        }
        break;

    case ProcessDebugPort:
        len = sizeof(DWORD_PTR);
        if (size != len) return STATUS_INFO_LENGTH_MISMATCH;
        if (!info) ret = STATUS_ACCESS_VIOLATION;
        else
        {
            HANDLE debug;

            SERVER_START_REQ(get_process_debug_info)
            {
                req->handle = wine_server_obj_handle( handle );
                ret = wine_server_call( req );
                debug = wine_server_ptr_handle( reply->debug );
            }
            SERVER_END_REQ;
            if (ret == STATUS_SUCCESS)
            {
                *(DWORD_PTR *)info = ~0ul;
                NtClose( debug );
            }
            else if (ret == STATUS_PORT_NOT_SET)
            {
                *(DWORD_PTR *)info = 0;
                ret = STATUS_SUCCESS;
            }
            else return ret;
        }
        break;

    case ProcessPriorityBoost:
        len = sizeof(ULONG);
        if (size != len) return STATUS_INFO_LENGTH_MISMATCH;
        if (!info) ret = STATUS_ACCESS_VIOLATION;
        else
        {
            ULONG *disable_boost = info;
            SERVER_START_REQ(get_process_info)
            {
                req->handle = wine_server_obj_handle( handle );
                ret = wine_server_call( req );
                *disable_boost = reply->disable_boost;
            }
            SERVER_END_REQ;
        }
        break;

    case ProcessDebugFlags:
        len = sizeof(DWORD);
        if (size == len)
        {
            if (!info) ret = STATUS_ACCESS_VIOLATION;
            else
            {
                HANDLE debug;

                SERVER_START_REQ(get_process_debug_info)
                {
                    req->handle = wine_server_obj_handle( handle );
                    ret = wine_server_call( req );
                    debug = wine_server_ptr_handle( reply->debug );
                    *(DWORD *)info = reply->debug_children;
                }
                SERVER_END_REQ;
                if (ret == STATUS_SUCCESS) NtClose( debug );
                else if (ret == STATUS_PORT_NOT_SET) ret = STATUS_SUCCESS;
            }
        }
        else ret = STATUS_INFO_LENGTH_MISMATCH;
        break;

    case ProcessDefaultHardErrorMode:
        len = sizeof(process_error_mode);
        if (size == len) memcpy(info, &process_error_mode, len);
        else ret = STATUS_INFO_LENGTH_MISMATCH;
        break;

    case ProcessDebugObjectHandle:
        len = sizeof(HANDLE);
        if (size && ((ULONG_PTR)info & 3)) return STATUS_DATATYPE_MISALIGNMENT;
        /* STATUS_ACCESS_VIOLATION is returned on Windows for unaccessible ret_len even if ret_len is
         * not going to be written. */
        if (ret_len) *(volatile ULONG *)ret_len |= 0;
        if (size != len) return STATUS_INFO_LENGTH_MISMATCH;
        SERVER_START_REQ(get_process_debug_info)
        {
            req->handle = wine_server_obj_handle( handle );
            ret = wine_server_call( req );
            *(HANDLE *)info = wine_server_ptr_handle( reply->debug );
        }
        SERVER_END_REQ;
        break;

    case ProcessHandleCount:
        if (size >= 4)
        {
            if (!info) ret = STATUS_ACCESS_VIOLATION;
            else if (!handle) ret = STATUS_INVALID_HANDLE;
            else
            {
                FIXME( "ProcessHandleCount (%p,%p,0x%08x,%p) stub\n", handle, info, size, ret_len );
                memset(info, 0, 4);
                len = 4;
            }
            if (size > 4) ret = STATUS_INFO_LENGTH_MISMATCH;
        }
        else
        {
            len = 4;
            ret = STATUS_INFO_LENGTH_MISMATCH;
        }
        break;

    case ProcessHandleTable:
        FIXME( "ProcessHandleTable (%p,%p,0x%08x,%p) stub\n", handle, info, size, ret_len );
        len = 0;
        break;

    case ProcessAffinityMask:
        len = sizeof(ULONG_PTR);
        if (size == len)
        {
            const ULONG_PTR system_mask = get_system_affinity_mask();

            SERVER_START_REQ(get_process_info)
            {
                req->handle = wine_server_obj_handle( handle );
                if (!(ret = wine_server_call( req )))
                    *(ULONG_PTR *)info = reply->affinity & system_mask;
            }
            SERVER_END_REQ;
        }
        else return STATUS_INFO_LENGTH_MISMATCH;
        break;

    case ProcessSessionInformation:
        len = sizeof(DWORD);
        if (size == len)
        {
            SERVER_START_REQ(get_process_info)
            {
                req->handle = wine_server_obj_handle( handle );
                if (!(ret = wine_server_call( req )))
                    *(DWORD *)info = reply->session_id;
            }
            SERVER_END_REQ;
        }
        else ret = STATUS_INFO_LENGTH_MISMATCH;
        break;

    case ProcessWow64Information:
        len = sizeof(ULONG_PTR);
        if (size != len) return STATUS_INFO_LENGTH_MISMATCH;
        if (handle == GetCurrentProcess())
        {
            /* Madeira wow64-peb-self: wow_peb is a session global that init_peb()
             * sets for a 32-bit child and loader_ios.c temporarily clears while a
             * 64-bit child runs unix_init_startup_info().  A 32-bit thread querying
             * ProcessWow64Information during that window read NULL and faulted in
             * wow64.dll at [0+0x480], while a 64-bit process querying itself after
             * any 32-bit child had booted read the child's wow_peb.  Derive this
             * process's PEB32 from its own PEB and guest window
             * ((char *)cur_peb + page_size), matching init_peb().
             * env.MADEIRA_WOW64_PEB_SELF=0 answers the session global as before. */
            static int self_off = -1;
            if (self_off < 0)
            {
                const char *e = getenv( "MADEIRA_WOW64_PEB_SELF" );
                self_off = (e && e[0] == '0' && !e[1]) ? 1 : 0;
            }
            if (self_off)
                *(ULONG_PTR *)info = is_old_wow64() ? (ULONG_PTR)peb : (ULONG_PTR)wow_peb;
            else
            {
                PEB *cur_peb = NtCurrentTeb() ? NtCurrentTeb()->Peb : peb;
                *(ULONG_PTR *)info = is_old_wow64() ? (ULONG_PTR)cur_peb
                    : (ios_wow_base_for_peb( cur_peb ) ? (ULONG_PTR)((char *)cur_peb + page_size) : 0);
            }
        }
        else
        {
            ULONG_PTR val = 0;

            SERVER_START_REQ( get_process_info )
            {
                req->handle = wine_server_obj_handle( handle );
                ret = wine_server_call( req );
                if (!ret && !is_machine_64bit( reply->machine ) && is_machine_64bit( native_machine ))
                    val = reply->peb + 0x1000;
            }
            SERVER_END_REQ;
            if (!ret) *(ULONG_PTR *)info = val;
        }
        break;

    /* iOS-Madeira the single source of truth for B, the
     * host address of guest 0 for a 32-bit pseudo-process.  0 when the target
     * has no guest window.  wow64.dll and the FEX WoW64 module each read this
     * once at process init; nothing else may invent a B. */
    case ProcessWineIosWowGuestBase:
        len = sizeof(ULONG_PTR);
        if (size != len) return STATUS_INFO_LENGTH_MISMATCH;
        if (handle == GetCurrentProcess()) *(ULONG_PTR *)info = ios_wow_base();
        else
        {
            ULONG_PTR val = 0;

            /* pseudo-processes share one address space, so the registry is
             * keyed by PEB and a handle resolves through the server. */
            SERVER_START_REQ( get_process_info )
            {
                req->handle = wine_server_obj_handle( handle );
                ret = wine_server_call( req );
                if (!ret) val = ios_wow_base_for_peb( wine_server_get_ptr( reply->peb ) );
            }
            SERVER_END_REQ;
            if (!ret) *(ULONG_PTR *)info = val;
        }
        break;

    /* madeira [short-map-fex-arena]: see winternl.h; only the caller's own process. */
    case ProcessWineIosFexArena:
        len = 2 * sizeof(ULONG_PTR);
        if (size != len) return STATUS_INFO_LENGTH_MISMATCH;
        if (handle != GetCurrentProcess()) return STATUS_INVALID_PARAMETER;
        ios_fex_arena_for_wow( info );
        break;

    /* madeira [arena-lend]: see winternl.h. */
    case ProcessWineIosArenaLent:
        len = sizeof(ULONG_PTR);
        if (size != len) return STATUS_INFO_LENGTH_MISMATCH;
        {
            extern ULONG_PTR ios_arena_lent_lo;
            *(ULONG_PTR *)info = __atomic_load_n( &ios_arena_lent_lo, __ATOMIC_ACQUIRE );
        }
        break;

    case ProcessImageFileName:
        /* FIXME: Should return a device path */
    case ProcessImageFileNameWin32:
        SERVER_START_REQ( get_process_image_name )
        {
            const unsigned int min_size = sizeof(UNICODE_STRING) + sizeof(WCHAR);
            UNICODE_STRING *str = info;

            req->handle = wine_server_obj_handle( handle );
            req->win32  = (class == ProcessImageFileNameWin32);
            wine_server_set_reply( req, str ? str + 1 : NULL,
                                   size > min_size ? size - min_size : 0 );
            ret = wine_server_call( req );
            if (ret == STATUS_BUFFER_TOO_SMALL) ret = STATUS_INFO_LENGTH_MISMATCH;
            len = min_size + reply->len;
            if (ret == STATUS_SUCCESS)
            {
                str->Length = reply->len;
                str->MaximumLength = str->Length + sizeof(WCHAR);
                str->Buffer = (PWSTR)(str + 1);
                str->Buffer[str->Length / sizeof(WCHAR)] = 0;
            }
        }
        SERVER_END_REQ;
        break;

    case ProcessExecuteFlags:
        len = sizeof(ULONG);
        if (size != len)
            ret = STATUS_INFO_LENGTH_MISMATCH;
        else if (is_win64 && !is_wow64())
            *(ULONG *)info = MEM_EXECUTE_OPTION_DISABLE |
                             MEM_EXECUTE_OPTION_DISABLE_THUNK_EMULATION |
                             MEM_EXECUTE_OPTION_PERMANENT;
        else
        {
            /* ml1354: a 32-bit pseudo-process's own flags (virtual_ios.c ios_dep_per_process) */
            extern ULONG ios_wow_exec_flags_current( ULONG fallback );
            *(ULONG *)info = ios_wow_exec_flags_current( execute_flags );
        }
        break;

    case ProcessPriorityClass:
        len = sizeof(PROCESS_PRIORITY_CLASS);
        if (size == len)
        {
            if (!info) ret = STATUS_ACCESS_VIOLATION;
            else
            {
                PROCESS_PRIORITY_CLASS *priority = info;

                SERVER_START_REQ(get_process_info)
                {
                    req->handle = wine_server_obj_handle( handle );
                    if ((ret = wine_server_call( req )) == STATUS_SUCCESS)
                    {
                        priority->PriorityClass = reply->priority;
                        /* FIXME: Not yet supported by the wineserver */
                        priority->Foreground = FALSE;
                    }
                }
                SERVER_END_REQ;
            }
        }
        else ret = STATUS_INFO_LENGTH_MISMATCH;
        break;

    case ProcessCookie:
        if (handle == NtCurrentProcess())
        {
            len = sizeof(ULONG);
            if (size == len) *(ULONG *)info = process_cookie;
            else ret = STATUS_INFO_LENGTH_MISMATCH;
        }
        else ret = STATUS_INVALID_PARAMETER;
        break;

    case ProcessImageInformation:
        len = sizeof(SECTION_IMAGE_INFORMATION);
        if (size == len)
        {
            if (info)
            {
                struct pe_image_info pe_info;

                SERVER_START_REQ( get_process_info )
                {
                    req->handle = wine_server_obj_handle( handle );
                    wine_server_set_reply( req, &pe_info, sizeof(pe_info) );
                    if ((ret = wine_server_call( req )) == STATUS_SUCCESS)
                        virtual_fill_image_information( &pe_info, info );
                }
                SERVER_END_REQ;
            }
            else ret = STATUS_ACCESS_VIOLATION;
        }
        else ret = STATUS_INFO_LENGTH_MISMATCH;
        break;

    case ProcessCycleTime:
        len = sizeof(PROCESS_CYCLE_TIME_INFORMATION);
        if (size == len)
        {
            if (!info) ret = STATUS_ACCESS_VIOLATION;
            else
            {
                PROCESS_CYCLE_TIME_INFORMATION cycles;

                FIXME( "ProcessCycleTime (%p,%p,0x%08x,%p) stub\n", handle, info, size, ret_len );
                cycles.AccumulatedCycles = 0;
                cycles.CurrentCycleCount = 0;

                memcpy(info, &cycles, sizeof(PROCESS_CYCLE_TIME_INFORMATION));
            }
        }
        else ret = STATUS_INFO_LENGTH_MISMATCH;
        break;

    case ProcessQuotaLimits:
        {
            QUOTA_LIMITS qlimits;

            FIXME( "ProcessQuotaLimits (%p,%p,0x%08x,%p) stub\n", handle, info, size, ret_len );

            len = sizeof(QUOTA_LIMITS);
            if (size == len)
            {
                if (!handle) ret = STATUS_INVALID_HANDLE;
                else
                {
                    /* FIXME: SetProcessWorkingSetSize can also set the quota values.
                                Quota Limits should be stored inside the process. */
                    qlimits.PagedPoolLimit = (SIZE_T)-1;
                    qlimits.NonPagedPoolLimit = (SIZE_T)-1;
                    /* Default minimum working set size is 204800 bytes (50 Pages) */
                    qlimits.MinimumWorkingSetSize = 204800;
                    /* Default maximum working set size is 1413120 bytes (345 Pages) */
                    qlimits.MaximumWorkingSetSize = 1413120;
                    qlimits.PagefileLimit = (SIZE_T)-1;
                    qlimits.TimeLimit.QuadPart = -1;
                    memcpy(info, &qlimits, len);
                }
            }
            else ret = STATUS_INFO_LENGTH_MISMATCH;
            break;
        }

    default:
        FIXME("(%p,info_class=%d,%p,0x%08x,%p) Unknown information class\n",
              handle, class, info, size, ret_len );
        ret = STATUS_INVALID_INFO_CLASS;
        break;
    }

    if (ret_len) *ret_len = len;
    return ret;
}

#ifndef _WIN64

/**********************************************************************
 *           NtWow64QueryInformationProcess64  (NTDLL.@)
 */
NTSTATUS WINAPI NtWow64QueryInformationProcess64( HANDLE handle, PROCESSINFOCLASS class, void *info,
                                                  ULONG size, ULONG *ret_len )
{
    NTSTATUS ret;
    ULONG len = 0;

    TRACE( "(%p,0x%08x,%p,0x%08x,%p)\n", handle, class, info, size, ret_len );

    switch (class)
    {
    case ProcessBasicInformation:
        {
            PROCESS_BASIC_INFORMATION64 pbi;
            const ULONG_PTR affinity_mask = get_system_affinity_mask();

            if (size >= sizeof(PROCESS_BASIC_INFORMATION64))
            {
                if (!info) ret = STATUS_ACCESS_VIOLATION;
                else
                {
                    SERVER_START_REQ(get_process_info)
                    {
                        req->handle = wine_server_obj_handle( handle );
                        if ((ret = wine_server_call( req )) == STATUS_SUCCESS)
                        {
                            pbi.ExitStatus = reply->exit_code;
                            pbi.PebBaseAddress = (ULONG)wine_server_get_ptr( reply->peb );
                            pbi.AffinityMask = reply->affinity & affinity_mask;
                            pbi.BasePriority = reply->base_priority;
                            pbi.UniqueProcessId = reply->pid;
                            pbi.InheritedFromUniqueProcessId = reply->ppid;
                        }
                    }
                    SERVER_END_REQ;

                    memcpy( info, &pbi, sizeof(PROCESS_BASIC_INFORMATION64) );
                    len = sizeof(PROCESS_BASIC_INFORMATION64);
                }
                if (size > sizeof(PROCESS_BASIC_INFORMATION64)) ret = STATUS_INFO_LENGTH_MISMATCH;
            }
            else
            {
                len = sizeof(PROCESS_BASIC_INFORMATION64);
                ret = STATUS_INFO_LENGTH_MISMATCH;
            }
        }
        break;

    default:
        return STATUS_NOT_IMPLEMENTED;
    }

    if (ret_len) *ret_len = len;
    return ret;
}

#endif

/**********************************************************************
 *           NtSetInformationProcess  (NTDLL.@)
 */
NTSTATUS WINAPI NtSetInformationProcess( HANDLE handle, PROCESSINFOCLASS class, void *info, ULONG size )
{
    unsigned int ret = STATUS_SUCCESS;

    switch (class)
    {
    case ProcessAccessToken:
    {
        const PROCESS_ACCESS_TOKEN *token = info;

        if (size != sizeof(PROCESS_ACCESS_TOKEN)) return STATUS_INFO_LENGTH_MISMATCH;

        SERVER_START_REQ( set_process_info )
        {
            req->handle = wine_server_obj_handle( handle );
            req->token = wine_server_obj_handle( token->Token );
            req->mask = SET_PROCESS_INFO_TOKEN;
            ret = wine_server_call( req );
        }
        SERVER_END_REQ;
        break;
    }

    case ProcessDefaultHardErrorMode:
        if (size != sizeof(UINT)) return STATUS_INVALID_PARAMETER;
        process_error_mode = *(UINT *)info;
        break;

    case ProcessAffinityMask:
    {
        const ULONG_PTR system_mask = get_system_affinity_mask();

        if (size != sizeof(DWORD_PTR)) return STATUS_INVALID_PARAMETER;
        if (*(PDWORD_PTR)info & ~system_mask)
            return STATUS_INVALID_PARAMETER;
        if (!*(PDWORD_PTR)info)
            return STATUS_INVALID_PARAMETER;
        SERVER_START_REQ( set_process_info )
        {
            req->handle   = wine_server_obj_handle( handle );
            req->affinity = *(PDWORD_PTR)info;
            req->mask     = SET_PROCESS_INFO_AFFINITY;
            ret = wine_server_call( req );
        }
        SERVER_END_REQ;
        break;
    }
    case ProcessPriorityClass:
        if (size != sizeof(PROCESS_PRIORITY_CLASS)) return STATUS_INVALID_PARAMETER;
        else
        {
            PROCESS_PRIORITY_CLASS* ppc = info;

            SERVER_START_REQ( set_process_info )
            {
                req->handle   = wine_server_obj_handle( handle );
                /* FIXME Foreground isn't used */
                req->priority = ppc->PriorityClass;
                req->mask     = SET_PROCESS_INFO_PRIORITY;
                ret = wine_server_call( req );
            }
            SERVER_END_REQ;
        }
        break;

    case ProcessBasePriority:
        if (size != sizeof(KPRIORITY)) return STATUS_INVALID_PARAMETER;
        else
        {
            KPRIORITY* base_priority = info;

            SERVER_START_REQ( set_process_info )
            {
                req->handle        = wine_server_obj_handle( handle );
                req->base_priority = *base_priority;
                req->mask          = SET_PROCESS_INFO_BASE_PRIORITY;
                ret = wine_server_call( req );
            }
            SERVER_END_REQ;
        }
        break;

    case ProcessPriorityBoost:
        if (size != sizeof(ULONG)) return STATUS_INVALID_PARAMETER;
        else
        {
            ULONG* disable_boost = info;

            SERVER_START_REQ( set_process_info )
            {
                req->handle        = wine_server_obj_handle( handle );
                req->disable_boost = *disable_boost;
                req->mask          = SET_PROCESS_INFO_DISABLE_BOOST;
                ret = wine_server_call( req );
            }
            SERVER_END_REQ;
        }
        break;

    case ProcessExecuteFlags:
        if ((is_win64 && !is_wow64()) || size != sizeof(ULONG)) return STATUS_INVALID_PARAMETER;
        {
            /* ml1354: DEP is per process. The flags were one session-wide value, so a
             * 32-bit browser making DEP permanent for itself also locked every later
             * 32-bit process out of turning it off. */
            extern ULONG ios_wow_exec_flags_current( ULONG fallback );
            if (ios_wow_exec_flags_current( execute_flags ) & MEM_EXECUTE_OPTION_PERMANENT)
                return STATUS_ACCESS_DENIED;
        }
        {
            extern int ios_wow_exec_flags_store_current( ULONG flags );
            BOOL enable;
            switch (*(ULONG *)info & (MEM_EXECUTE_OPTION_ENABLE|MEM_EXECUTE_OPTION_DISABLE))
            {
            case MEM_EXECUTE_OPTION_ENABLE:
                enable = TRUE;
                break;
            case MEM_EXECUTE_OPTION_DISABLE:
                enable = FALSE;
                break;
            default:
                return STATUS_INVALID_PARAMETER;
            }
            /* the session-wide value stays for processes without a guest window */
            if (!ios_wow_exec_flags_store_current( *(ULONG *)info )) execute_flags = *(ULONG *)info;
            virtual_set_force_exec( enable );
        }
        break;

    case ProcessInstrumentationCallback:
    {
        PROCESS_INSTRUMENTATION_CALLBACK_INFORMATION *instr = info;
        void *callback;

        if (size < sizeof(callback)) return STATUS_INFO_LENGTH_MISMATCH;
        if (size >= sizeof(PROCESS_INSTRUMENTATION_CALLBACK_INFORMATION)) callback = instr->Callback;
        else                                                              callback = *(void **)info;
        ret = STATUS_SUCCESS;
        if (handle != GetCurrentProcess())
        {
            FIXME( "Setting ProcessInstrumentationCallback is not yet supported for other process.\n" );
            break;
        }
        set_process_instrumentation_callback( callback );
        break;
    }

    case ProcessThreadStackAllocation:
    {
        void *addr = NULL;
        SIZE_T reserve;
        PROCESS_STACK_ALLOCATION_INFORMATION *stack = info;
        if (size == sizeof(PROCESS_STACK_ALLOCATION_INFORMATION_EX))
            stack = &((PROCESS_STACK_ALLOCATION_INFORMATION_EX *)info)->AllocInfo;
        else if (size != sizeof(*stack)) return STATUS_INFO_LENGTH_MISMATCH;

        reserve = stack->ReserveSize;
        ret = NtAllocateVirtualMemory( GetCurrentProcess(), &addr, stack->ZeroBits, &reserve,
                                       MEM_RESERVE, PAGE_READWRITE );
        if (!ret)
        {
#ifdef VALGRIND_STACK_REGISTER
            VALGRIND_STACK_REGISTER( addr, (char *)addr + reserve );
#endif
            stack->StackBase = addr;
        }
        break;
    }

    case ProcessManageWritesToExecutableMemory:
    {
#ifdef __aarch64__
        const MANAGE_WRITES_TO_EXECUTABLE_MEMORY *mem = info;

        if (size != sizeof(*mem)) return STATUS_INFO_LENGTH_MISMATCH;
        if (handle != GetCurrentProcess()) return STATUS_NOT_SUPPORTED;
        if (mem->Version != 2) return STATUS_REVISION_MISMATCH;
        if (mem->ThreadAllowWrites) return STATUS_INVALID_PARAMETER;
        virtual_enable_write_exceptions( mem->ProcessEnableWriteExceptions );
        break;
#else
        return STATUS_NOT_SUPPORTED;
#endif
    }

    case ProcessWineMakeProcessSystem:
        if (size != sizeof(HANDLE *)) return STATUS_INFO_LENGTH_MISMATCH;
        SERVER_START_REQ( make_process_system )
        {
            req->handle = wine_server_obj_handle( handle );
            if (!(ret = wine_server_call( req )))
                *(HANDLE *)info = wine_server_ptr_handle( reply->event );
        }
        SERVER_END_REQ;
        return ret;

    case ProcessWineGrantAdminToken:
        SERVER_START_REQ( grant_process_admin_token )
        {
            req->handle = wine_server_obj_handle( handle );
            ret = wine_server_call( req );
        }
        SERVER_END_REQ;
        break;

    case ProcessPowerThrottlingState:
        FIXME( "ProcessPowerThrottlingState - stub\n" );
        return STATUS_SUCCESS;

    default:
        FIXME( "(%p,0x%08x,%p,0x%08x) stub\n", handle, class, info, size );
        ret = STATUS_NOT_IMPLEMENTED;
        break;
    }
    return ret;
}


/**********************************************************************
 *           NtOpenProcess  (NTDLL.@)
 */
NTSTATUS WINAPI NtOpenProcess( HANDLE *handle, ACCESS_MASK access,
                               const OBJECT_ATTRIBUTES *attr, const CLIENT_ID *id )
{
    unsigned int status;

    *handle = 0;

    /* madeira [proc-list-system]: pid 4 is the System process the process list now shows; Windows
     * refuses an ordinary caller anything beyond limited query on it. Without this the id would
     * not exist (STATUS_INVALID_CID) although the list names it. MADEIRA_PROC_LIST_SYSTEM=0 turns
     * both off. */
    if (HandleToULong( id->UniqueProcess ) == 4)
    {
        const char *e = getenv( "MADEIRA_PROC_LIST_SYSTEM" );
        if (!(e && e[0] == '0' && !e[1])) return STATUS_ACCESS_DENIED;
    }

    SERVER_START_REQ( open_process )
    {
        req->pid        = HandleToULong( id->UniqueProcess );
        req->access     = access;
        req->attributes = attr ? attr->Attributes : 0;
        status = wine_server_call( req );
        if (!status) *handle = wine_server_ptr_handle( reply->handle );
    }
    SERVER_END_REQ;
    return status;
}


/**********************************************************************
 *           NtSuspendProcess  (NTDLL.@)
 */
NTSTATUS WINAPI NtSuspendProcess( HANDLE handle )
{
    unsigned int ret;

    SERVER_START_REQ( suspend_process )
    {
        req->handle = wine_server_obj_handle( handle );
        ret = wine_server_call( req );
    }
    SERVER_END_REQ;
    return ret;
}


/**********************************************************************
 *           NtResumeProcess  (NTDLL.@)
 */
NTSTATUS WINAPI NtResumeProcess( HANDLE handle )
{
    unsigned int ret;

    SERVER_START_REQ( resume_process )
    {
        req->handle = wine_server_obj_handle( handle );
        ret = wine_server_call( req );
    }
    SERVER_END_REQ;
    return ret;
}


/**********************************************************************
 *           NtGetNextProcess  (NTDLL.@)
 */
NTSTATUS WINAPI NtGetNextProcess( HANDLE process, ACCESS_MASK access, ULONG attributes,
                                  ULONG flags, HANDLE *handle )
{
    HANDLE ret_handle = 0;
    unsigned int ret;

    TRACE( "process %p, access %#x, attributes %#x, flags %#x, handle %p.\n",
           process, access, attributes, flags, handle );

    SERVER_START_REQ( get_next_process )
    {
        req->last = wine_server_obj_handle( process );
        req->access = access;
        req->attributes = attributes;
        req->flags = flags;
        if (!(ret = wine_server_call( req ))) ret_handle = wine_server_ptr_handle( reply->handle );
    }
    SERVER_END_REQ;

    *handle = ret_handle;
    return ret;
}


/**********************************************************************
 *           NtDebugActiveProcess  (NTDLL.@)
 */
NTSTATUS WINAPI NtDebugActiveProcess( HANDLE process, HANDLE debug )
{
    unsigned int ret;

    SERVER_START_REQ( debug_process )
    {
        req->handle = wine_server_obj_handle( process );
        req->debug  = wine_server_obj_handle( debug );
        req->attach = 1;
        ret = wine_server_call( req );
    }
    SERVER_END_REQ;
    return ret;
}


/**********************************************************************
 *           NtRemoveProcessDebug  (NTDLL.@)
 */
NTSTATUS WINAPI NtRemoveProcessDebug( HANDLE process, HANDLE debug )
{
    unsigned int ret;

    SERVER_START_REQ( debug_process )
    {
        req->handle = wine_server_obj_handle( process );
        req->debug  = wine_server_obj_handle( debug );
        req->attach = 0;
        ret = wine_server_call( req );
    }
    SERVER_END_REQ;
    return ret;
}


/**********************************************************************
 *           NtDebugContinue  (NTDLL.@)
 */
NTSTATUS WINAPI NtDebugContinue( HANDLE handle, CLIENT_ID *client, NTSTATUS status )
{
    unsigned int ret;

    SERVER_START_REQ( continue_debug_event )
    {
        req->debug  = wine_server_obj_handle( handle );
        req->pid    = HandleToULong( client->UniqueProcess );
        req->tid    = HandleToULong( client->UniqueThread );
        req->status = status;
        ret = wine_server_call( req );
    }
    SERVER_END_REQ;
    return ret;
}


