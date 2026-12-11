/* vafill — fills the guest address band the way a large Unity game does, to
 * exercise the [cage] holdback hand-over (virtual_ios.c,
 * ios_cage_release_on_exhaustion).
 *
 * Every reservation carries address limits (VirtualAlloc2 with
 * MEM_ADDRESS_REQUIREMENTS) that confine it to the guest band, so a failed
 * search is final: map_view cannot relax its ceiling for a caller-supplied
 * limit, which is the path a 1 MB request took when the band was exhausted.
 *
 * Phases:
 *   A  reserve 511 MB blocks until one fails (at most 64)
 *   B  then up to 16 more 1 MB reservations
 *   C  count the blocks inside the holdback [0x7200000000, 0x73ffff0000) and
 *      check that none touches its first page (a 32-bit window's guard)
 *   D  commit and write a page in the holdback, if anything landed there
 *
 * Run it with madeira.cfg env.MADEIRA_CAGE_RELEASE = 1 to hand the holdback
 * over; without it, A stops at the edge of the holdback.
 *
 * Output goes to stdout and to vafill-result.txt next to the exe. */
#include <windows.h>

#define HOLD_BASE  0x7200000000ULL
#define HOLD_END   0x73ffff0000ULL
#define GUARD_END  (HOLD_BASE + 0x4000ULL)
#define LIMIT_LOW  0x7040000000ULL   /* above the JIT pool's RW alias: the guest band only */
#define LIMIT_HIGH 0x73ffffffffULL

typedef struct { void *lo; void *hi; SIZE_T align; } addr_req_t;
typedef struct { DWORD64 type; union { DWORD64 u; void *p; } v; } ext_param_t;
typedef void *(WINAPI *va2_fn)( HANDLE, void *, SIZE_T, ULONG, ULONG, ext_param_t *, ULONG );

static HANDLE out_h, file_h;
static char line[256];

static void put( const char *s )
{
    DWORD n = 0, w;
    while (s[n]) n++;
    WriteFile( out_h, s, n, &w, NULL );
    if (file_h != INVALID_HANDLE_VALUE) WriteFile( file_h, s, n, &w, NULL );
}

static char *fmt_u( char *p, unsigned long long v )
{
    char t[24]; int n = 0;
    do { t[n++] = '0' + (char)(v % 10); v /= 10; } while (v);
    while (n) *p++ = t[--n];
    return p;
}

static char *fmt_x( char *p, unsigned long long v )
{
    char t[24]; int n = 0;
    *p++ = '0'; *p++ = 'x';
    do { t[n++] = "0123456789abcdef"[v & 15]; v >>= 4; } while (v);
    while (n) *p++ = t[--n];
    return p;
}

static char *fmt_s( char *p, const char *s ) { while (*s) *p++ = *s++; return p; }

static void say( const char *a, unsigned long long n, const char *b, unsigned long long x, const char *c )
{
    char *p = line;
    p = fmt_s( p, a ); p = fmt_u( p, n ); p = fmt_s( p, b );
    if (c) { p = fmt_x( p, x ); p = fmt_s( p, c ); }
    *p = 0;
    put( line );
}

static va2_fn va2;

static void *reserve( SIZE_T size )
{
    addr_req_t req = { (void *)LIMIT_LOW, (void *)LIMIT_HIGH, 0 };
    ext_param_t ext;
    ext.type = 1;   /* MemExtendedParameterAddressRequirements */
    ext.v.p = &req;
    return va2( GetCurrentProcess(), NULL, size, MEM_RESERVE, PAGE_NOACCESS, &ext, 1 );
}

int main( void )
{
    static void *blocks[128];
    static SIZE_T sizes[128];
    unsigned n = 0, a_ok = 0, b_ok = 0, in_hold = 0, on_guard = 0, i;
    unsigned long long total = 0, lowest = ~0ULL, highest = 0;
    char path[MAX_PATH], *slash = NULL, *q;
    void *hold_block = NULL;
    DWORD len;

    out_h = GetStdHandle( STD_OUTPUT_HANDLE );
    len = GetModuleFileNameA( NULL, path, MAX_PATH - 32 );
    for (q = path; q < path + len; q++) if (*q == '\\') slash = q;
    file_h = INVALID_HANDLE_VALUE;
    if (slash)
    {
        fmt_s( slash + 1, "vafill-result.txt" )[0] = 0;
        file_h = CreateFileA( path, GENERIC_WRITE, FILE_SHARE_READ, NULL, CREATE_ALWAYS, 0, NULL );
    }

    va2 = (va2_fn)GetProcAddress( GetModuleHandleA( "kernelbase.dll" ), "VirtualAlloc2" );
    if (!va2) { put( "FAIL: no VirtualAlloc2\r\n" ); return 1; }

    /* A */
    while (a_ok < 64 && n < 128)
    {
        void *p = reserve( 511u << 20 );
        if (!p) break;
        blocks[n] = p; sizes[n++] = 511u << 20; a_ok++;
    }
    say( "A: ", a_ok, " x 511 MB reserved before the first failure\r\n", 0, NULL );

    /* B */
    for (i = 0; i < 16 && n < 128; i++)
    {
        void *p = reserve( 1u << 20 );
        if (!p) continue;
        blocks[n] = p; sizes[n++] = 1u << 20; b_ok++;
    }
    say( "B: ", b_ok, " of 16 x 1 MB reserved after that\r\n", 0, NULL );

    /* C */
    for (i = 0; i < n; i++)
    {
        unsigned long long b = (unsigned long long)(ULONG_PTR)blocks[i], e = b + sizes[i];
        total += sizes[i];
        if (b < lowest) lowest = b;
        if (e > highest) highest = e;
        if (b < HOLD_END && e > HOLD_BASE)
        {
            in_hold++;
            if (!hold_block) hold_block = blocks[i];
        }
        if (b < GUARD_END && e > HOLD_BASE) on_guard++;
    }
    say( "C: ", total >> 20, " MB reserved in total, lowest ", lowest, "\r\n" );
    say( "C: highest end ", 0, " ", highest, "\r\n" );
    say( "C: ", in_hold, " block(s) inside the holdback, first at ", (ULONG_PTR)hold_block, "\r\n" );
    say( "C: ", on_guard, " block(s) on its first page (must be 0)\r\n", 0, NULL );

    /* D */
    if (hold_block)
    {
        volatile unsigned *w = VirtualAlloc( hold_block, 0x10000, MEM_COMMIT, PAGE_READWRITE );
        unsigned ok = 0;
        if (w)
        {
            for (i = 0; i < 0x4000; i++) w[i] = i * 2654435761u;
            for (i = 0; i < 0x4000; i++) ok += w[i] == i * 2654435761u;
        }
        say( "D: commit+write in the holdback: ", ok, " of 16384 words read back\r\n", 0, NULL );
    }
    else put( "D: nothing landed in the holdback\r\n" );

    put( on_guard ? "RESULT: FAIL (guard page reused)\r\n" : "RESULT: done\r\n" );
    if (file_h != INVALID_HANDLE_VALUE) CloseHandle( file_h );
    return on_guard ? 1 : 0;
}
