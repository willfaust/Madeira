/* Memory programs share (a section in the page file, and one of a file): what
 * one writes the other sees, from before it opened it on; what's written
 * through a view is in the file for ReadFile; and calls of a program that has a
 * big section no other program has open aren't slower for it.
 *   sharedmem-x64.exe          (starts itself again as the other program) */
#include <windows.h>
#include <stdio.h>
#define SIZE (16 << 20)
#define COUNT 300000
static int bad;
static void ok(int good, const char *what) { printf("%s %s\n", good ? "ok  " : "FAIL", what); fflush(stdout); bad += !good; }

static int other(void) {
    HANDLE m = OpenFileMappingA(FILE_MAP_ALL_ACCESS, FALSE, "sharedmem-test"), go = OpenEventA(EVENT_ALL_ACCESS, FALSE, "sharedmem-go"), done = OpenEventA(EVENT_ALL_ACCESS, FALSE, "sharedmem-done");
    if (!m || !go || !done) return 90;
    volatile int *p = MapViewOfFile(m, FILE_MAP_ALL_ACCESS, 0, 0, 0); if (!p) return 91;
    int r = 0;
    if (p[0] != 11 || p[SIZE / 4 - 1] != 22) r |= 1;           /* (written before it was open here) */
    p[5] = 55; SetEvent(done);
    for (int i = 0; i < 200; i++) {                            /* (back and forth) */
        if (WaitForSingleObject(go, 10000)) return 92;
        if (p[100 + i] != i * 3) r |= 2;
        p[1000 + i] = i * 7; SetEvent(done);
    }
    if (WaitForSingleObject(go, 10000)) return 93;
    for (int i = 0; i < COUNT; i++) InterlockedIncrement((volatile LONG *)&p[2000]); /* (both at once) */
    SetEvent(done);
    for (long long n = 0; p[2001] != 2001; n++) if (n > 4000000000ll) return r | 4; /* (no call to the system) */
    p[2002] = 2002;
    return r;
}

static double calls(int n) { /* microseconds each */
    LARGE_INTEGER a, b, f; HANDLE e = CreateEventA(NULL, FALSE, FALSE, NULL), h; QueryPerformanceFrequency(&f); QueryPerformanceCounter(&a);
    for (int i = 0; i < n; i++) if (DuplicateHandle(GetCurrentProcess(), e, GetCurrentProcess(), &h, 0, FALSE, DUPLICATE_SAME_ACCESS)) CloseHandle(h);
    QueryPerformanceCounter(&b); CloseHandle(e); return (b.QuadPart - a.QuadPart) * 1e6 / f.QuadPart / n / 2;
}

int main(int argc, char **argv) {
    char self[MAX_PATH + 20], text[120], name[MAX_PATH], buf[8] = {0}; STARTUPINFOA si = {sizeof si}; PROCESS_INFORMATION pi; DWORD code = 99, n;
    if (argc > 1) return other();
    double before = calls(400);
    HANDLE m = CreateFileMappingA(INVALID_HANDLE_VALUE, NULL, PAGE_READWRITE, 0, SIZE, "sharedmem-test"), go = CreateEventA(NULL, FALSE, FALSE, "sharedmem-go"), done = CreateEventA(NULL, FALSE, FALSE, "sharedmem-done");
    volatile int *p = MapViewOfFile(m, FILE_MAP_ALL_ACCESS, 0, 0, 0); if (!p) return 98;
    p[0] = 11; p[SIZE / 4 - 1] = 22;
    double with = calls(400);
    sprintf(text, "a call takes %.0f us, and %.0f with 16 MB no other program has open", before, with); ok(with < before * 2 + 50, text);
    GetModuleFileNameA(NULL, self, MAX_PATH); strcat(self, " other");
    if (!CreateProcessA(NULL, self, NULL, NULL, FALSE, 0, NULL, NULL, &si, &pi)) return 97;
    ok(!WaitForSingleObject(done, 20000) && p[5] == 55, "the other program's first write is here");
    int good = 1;
    for (int i = 0; i < 200; i++) { p[100 + i] = i * 3; SetEvent(go); if (WaitForSingleObject(done, 10000) || p[1000 + i] != i * 7) { good = 0; break; } }
    ok(good, "200 times back and forth, each with an event");
    SetEvent(go); for (int i = 0; i < COUNT; i++) InterlockedIncrement((volatile LONG *)&p[2000]);
    WaitForSingleObject(done, 20000); sprintf(text, "both count at once, and none is lost (%d of %d)", p[2000], 2 * COUNT); ok(p[2000] == 2 * COUNT, text);
    p[2001] = 2001; for (long long n = 0; p[2002] != 2002 && n < 4000000000ll; n++) {}
    ok(p[2002] == 2002, "each sees the other's writes without a call to the system");
    with = calls(400); sprintf(text, "a call takes %.0f us with 16 MB both have open", with); ok(with < before * 2 + 50, text);
    WaitForSingleObject(pi.hProcess, 20000); GetExitCodeProcess(pi.hProcess, &code);
    sprintf(text, "the other program saw it all, also what was written before (%lu)", code); ok(code == 0, text);
    volatile int *q = MapViewOfFile(m, FILE_MAP_ALL_ACCESS, 0, 0, 0); p[77] = 770; CloseHandle(CreateEventA(NULL, FALSE, FALSE, NULL)); ok(q && q[77] == 770, "a second view in one program (from its next call to the system on)"); if (q) UnmapViewOfFile((void *)q);
    p[78] = 780; q = MapViewOfFile(m, FILE_MAP_READ, 0, 0, 0); ok(q && q[78] == 780, "one opened after a write, to read");

    GetTempPathA(sizeof name - 20, name); strcat(name, "sharedmem.bin");
    HANDLE f = CreateFileA(name, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, CREATE_ALWAYS, 0, NULL), fm = CreateFileMappingA(f, NULL, PAGE_READWRITE, 0, 0x20000, NULL);
    char *v = MapViewOfFile(fm, FILE_MAP_ALL_ACCESS, 0, 0, 0); if (!v) return 96;
    memcpy(v + 0x10000, "written", 8); SetFilePointer(f, 0x10000, NULL, FILE_BEGIN); ReadFile(f, buf, 8, &n, NULL);
    ok(!memcmp(buf, "written", 8), "a file's view, read back from the file");
    memcpy(v + 0x18000, "again!!", 8); UnmapViewOfFile(v); CloseHandle(fm); CloseHandle(f);
    f = CreateFileA(name, GENERIC_READ, 0, NULL, OPEN_EXISTING, FILE_FLAG_DELETE_ON_CLOSE, NULL); SetFilePointer(f, 0x18000, NULL, FILE_BEGIN); ReadFile(f, buf, 8, &n, NULL);
    ok(!memcmp(buf, "again!!", 8), "and after the view was closed"); CloseHandle(f);
    /* a library looked at as a file first (a copy protection does), then loaded: its own changes to its pages stay */
    static const char *const libs[] = {"winmm.dll", "avifil32.dll", "msacm32.dll"};
    for (int i = 0; i < 3; i++) {
        GetSystemDirectoryA(name, sizeof name - 20); strcat(name, "\\"); strcat(name, libs[i]);
        HANDLE lf = CreateFileA(name, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL), lm = CreateFileMappingA(lf, NULL, i == 2 ? PAGE_WRITECOPY : PAGE_READONLY, 0, 0, NULL);
        const char *lv = MapViewOfFile(lm, FILE_MAP_READ, 0, 0, 0); int mz = lv && lv[0] == 'M' && lv[1] == 'Z';
        HMODULE l = LoadLibraryA(libs[i]); DWORD (WINAPI *time)(void) = i ? NULL : (void *)GetProcAddress(l, "timeGetTime");
        sprintf(text, "%s as a file, then loaded", libs[i]); ok(mz && l && (i || (time && time())), text);
    }
    printf("%d failed\n", bad); return bad;
}
