/* Code in memory a program makes executable itself: blocks of the heap and of
 * VirtualAlloc, small and large, with VirtualProtect; code that calls code in
 * another block; memory changed after it ran; and a call to memory that isn't
 * executable, which is an exception the program can handle. Copy protections
 * and just-in-time compilers do all of it. */
#include <windows.h>
#include <stdio.h>

typedef int (*fn)(int);
static int bad;
static void ok(int good, const char *what) { printf("%s %s\n", good ? "ok  " : "FAIL", what); fflush(stdout); bad += !good; }

/* lea eax, [rcx + n]; ret */
static void put_add(unsigned char *p, int n) { p[0] = 0x8d; p[1] = 0x81; memcpy(p + 2, &n, 4); p[6] = 0xc3; }
/* mov rax, to; jmp rax */
static void put_jump(unsigned char *p, void *to) { p[0] = 0x48; p[1] = 0xb8; memcpy(p + 2, &to, 8); p[10] = 0xff; p[11] = 0xe0; }

static LONG caught; static void *fault_at; static ULONG_PTR kind, where;
static LONG CALLBACK handler(EXCEPTION_POINTERS *e) {
    if (e->ExceptionRecord->ExceptionCode != EXCEPTION_ACCESS_VIOLATION) return EXCEPTION_CONTINUE_SEARCH;
    caught++; fault_at = e->ExceptionRecord->ExceptionAddress;
    kind = e->ExceptionRecord->ExceptionInformation[0]; where = e->ExceptionRecord->ExceptionInformation[1];
    if (caught > 3) ExitProcess(99);
    e->ContextRecord->Rip = *(DWORD64 *)e->ContextRecord->Rsp; e->ContextRecord->Rsp += 8; e->ContextRecord->Rax = 1234; /* as if it had returned */
    return EXCEPTION_CONTINUE_EXECUTION;
}

int main(void) {
    HANDLE heap = GetProcessHeap(); DWORD old, o2; char text[100];
    static const SIZE_T sizes[] = {64, 700, 5000, 40000, 300000, 3000000};
    for (int i = 0; i < 6; i++) {
        unsigned char *p = HeapAlloc(heap, 0, sizes[i]); if (!p) return 98;
        unsigned char *q = p + sizes[i] / 2; put_add(p, 7); put_add(q, 70);
        BOOL b = VirtualProtect(p, sizes[i], PAGE_EXECUTE_READWRITE, &old);
        sprintf(text, "a heap block of %d bytes at %p (was %lx)", (int)sizes[i], p, old); ok(b && ((fn)p)(1) == 8 && ((fn)q)(1) == 71, text);
        put_add(q, 700); FlushInstructionCache(GetCurrentProcess(), q, 16); ok(((fn)q)(1) == 701, "  changed after it ran");
    }
    unsigned char *big = VirtualAlloc(NULL, 0x12000, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE), *small = HeapAlloc(heap, 0, 100);
    put_add(small, 5); put_jump(big + 0x6850, small);
    VirtualProtect(big, 0x12000, PAGE_EXECUTE_READWRITE, &old); VirtualProtect(small, 100, PAGE_EXECUTE_READWRITE, &old);
    ok(((fn)(big + 0x6850))(1) == 6, "a large block that jumps into a small one of the heap");
    VirtualProtect(big, 0x12000, PAGE_READWRITE, &old); put_add(big + 0x6850, 9); VirtualProtect(big, 0x12000, PAGE_EXECUTE_READ, &old);
    ok(((fn)(big + 0x6850))(1) == 10, "written while it wasn't executable, then again");
    /* what a hook does to a library: one page writable, changed, and as it was; with code across its edges */
    unsigned char *lib = VirtualAlloc(NULL, 0x4000, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    for (int i = 0; i < 0x4000; i++) lib[i] = 0xcc;
    for (int i = 1; i < 4; i++) put_add(lib + i * 0x1000 - 3, i * 10); /* (its constant is on the next page) */
    put_add(lib + 0x1800, 50); put_add(lib + 0x800, 60);
    VirtualProtect(lib, 0x4000, PAGE_EXECUTE_READ, &old);
    ok(((fn)(lib + 0x1800))(1) == 51, "a function of a library");
    VirtualProtect(lib + 0x1000, 0x1000, PAGE_EXECUTE_READWRITE, &old); put_add(lib + 0x1800, 500);
    VirtualProtect(lib + 0x1000, 0x1000, PAGE_EXECUTE_READ, &old); FlushInstructionCache(GetCurrentProcess(), lib + 0x1800, 8);
    ok(((fn)(lib + 0x1800))(1) == 501, "  hooked (writable and executable meanwhile)");
    ok(((fn)(lib + 0xffd))(1) == 11 && ((fn)(lib + 0x1ffd))(1) == 21 && ((fn)(lib + 0x2ffd))(1) == 31, "  code across the edges of its page");
    for (int i = 1; i < 4; i++) { VirtualProtect(lib + i * 0x1000 - 3, 7, PAGE_READWRITE, &old); put_add(lib + i * 0x1000 - 3, i * 100); VirtualProtect(lib + i * 0x1000 - 3, 7, PAGE_EXECUTE_READ, &old); }
    ok(((fn)(lib + 0xffd))(1) == 101 && ((fn)(lib + 0x1ffd))(1) == 201 && ((fn)(lib + 0x2ffd))(1) == 301 && ((fn)(lib + 0x800))(1) == 61, "  and changed themselves (writable only, meanwhile)");
    AddVectoredExceptionHandler(1, handler);
    unsigned char *data = VirtualAlloc(NULL, 0x1000, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE); put_add(data, 3);
    int r = ((fn)data)(1); ok(caught == 1 && fault_at == data && r == 1234, "a call to memory that isn't executable is an exception");
    ok(kind == 8 && where == (ULONG_PTR)data, "  of its kind (8) and with its address");
    VirtualProtect(data, 0x1000, PAGE_EXECUTE_READ, &o2); ok(((fn)data)(1) == 4, "  and runs once it is");
    printf("%d failed\n", bad); return bad;
}
