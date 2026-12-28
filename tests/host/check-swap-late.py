#!/usr/bin/env python3
"""swap-late (virtual_ios.c, env.MADEIRA_SWAP_LATE = 1): big blocks fill in RAM and move
to the swap file later, while the game keeps using them.

1. Compiles the production swap-tier core and the moving side (ios_swap_late_step, _run,
   madeira_swap_late_pin) against small stubs for Wine's view table and page
   protections, and runs them on real memory with a real sparse file:
   - off by default: a whole reservation goes to the file at once, as before;
   - on: it is noted and stays anonymous; near the limit (a fake os_proc_available_memory)
     the oldest blocks move, with their contents, protections and never-written pages intact;
   - close to the limit a new block goes to the file at once;
   - a freed block is forgotten; EXEC or GUARD pages, and Metal's no-copy memory, stop later moves;
   - a range decommitted more than 64 times leaves the file;
   - a failed write ends the moves and loses nothing;
   - (rocket-league-swap-floor) with the swap-min-mb of Rocket League's list, blocks of 4 MB + 64 KB move.
2. The race the design is about: writers store counters all over the blocks (page-crossing
   stores too) while blocks move to and fro, others read() into them, change protections and
   free and allocate blocks. Every counter must be right at the end. The SIGSEGV handler calls
   ios_swap_late_fault, as the Mach exception thread does on iOS.
   The same run with that call's "call off" taken out must LOSE stores, or the test proves nothing.
3. Source checks of the call sites.
Device runs are still required: this proves the bookkeeping and that no store is lost, not iOS paging speed.
"""
from pathlib import Path
import os, re, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
virt = (root / 'build/ntdll-unix/virtual_ios.c').read_text()
failures = []


def check(cond, what):
    print(('ok   ' if cond else 'FAIL ') + what)
    if not cond:
        failures.append(what)


core = virt[virt.index('/* swap-tier core begin'):virt.index('/* swap-tier core end */')]
glue = virt[virt.index('/* swap-late: the moving side'):virt.index('/* Zero the COMMITTED guest pages of [start, end)')]
imgs = (root / 'tests/host/check-swap-images.py').read_text()
prelude = imgs[imgs.index("prelude = r'''") + len("prelude = r'''"):imgs.index("/* the take and the map must run with the lock held")]


def cut(a, b, new):
    global prelude
    i = prelude.index(a)
    j = prelude.index(b, i)
    prelude = prelude[:i] + new + prelude[j:]


# a real vprot table and view table instead of the image test's single ones
cut('static unsigned char page_vprot', 'static void *anon_mmap_fixed', r'''
typedef unsigned char BYTE;
#define BASE ((char *)0x7060000000ULL)
#define SPAN ((size_t)1 << 30)
static volatile BYTE vp[SPAN >> 14];
static BYTE get_host_page_vprot( const void *a )
{ size_t i = ((char *)a - BASE) >> 14; return (char *)a >= BASE && i < sizeof(vp) ? vp[i] : 0; }
static void ios_swap_late_touch( const void *base, size_t size );
static int mprotect_range( void *base, size_t size, unsigned char set, unsigned char clear )
{
    char *a = (char *)((uintptr_t)base & ~host_page_mask), *e = (char *)(((uintptr_t)base + size + host_page_mask) & ~host_page_mask);
    ios_swap_late_touch( a, e - a );
    for (; a < e; a += host_page_mask + 1)
        if (mprotect( a, host_page_mask + 1, get_unix_prot( (get_host_page_vprot( a ) & ~clear) | set ) )) return -1;
    return 0;
}
''')
prelude = prelude.replace('static int cfg_mode = 1;', 'static int cfg_mode = 2;')
prelude = prelude.replace('#define _GNU_SOURCE', '#define _GNU_SOURCE\n#include <sched.h>\n#include <sys/uio.h>\n#include <ucontext.h>', 1)
prelude += r'''
/* swap-small-map and sc2-arena-top-swap are off here */
static int ios_small_map;
static ULONG_PTR ios_small_map_floor = 0x1000000000ul, host_addr_space_limit = 0x8000000000ul;
static int ios_sc2_arena_top_live;
static uint64_t ios_sc2_arena_lo = 0x7d00000000ULL;
static volatile size_t fake_left = (size_t)4000 << 20;
size_t os_proc_available_memory( void ) { return fake_left; }
'''

stubs = r'''
static volatile int ios_in_mach_exc;
static sigset_t server_block_set;
int madeira_swap_late_wrap_metal( void ) { return 1; }
static volatile int fail_pwrite, slow_pwrite;
static ssize_t test_pwrite( int fd, const void *b, size_t n, off_t o )
{
    if (pthread_mutex_trylock( &virtual_mutex ) == EDEADLK) { printf( "FAIL: pwrite with virtual_mutex held\n" ); exit( 1 ); }
    else pthread_mutex_unlock( &virtual_mutex );
    if (fail_pwrite) { errno = ENOSPC; return -1; }
    n = pwrite( fd, b, n, o );
    if (slow_pwrite) usleep( slow_pwrite );
    return n;
}
#define pwrite test_pwrite
static void server_enter_uninterrupted_section( pthread_mutex_t *m, sigset_t *s )
{ sigset_t all; sigfillset( &all ); sigdelset( &all, SIGSEGV ); pthread_sigmask( SIG_BLOCK, &all, s ); pthread_mutex_lock( m ); }
static void server_leave_uninterrupted_section( pthread_mutex_t *m, sigset_t *s )
{ pthread_mutex_unlock( m ); pthread_sigmask( SIG_SETMASK, s, NULL ); }
static struct file_view views[256];
static struct file_view *find_view( const void *addr, size_t size )
{
    int i;
    for (i = 0; i < 256; i++) if (views[i].size && (char *)addr >= (char *)views[i].base &&
                                  (char *)addr + size <= (char *)views[i].base + views[i].size) return &views[i];
    return NULL;
}
'''

harness = r'''
#undef pwrite
static int bad;
#define CHECK(c, what) do { if (c) printf("ok   %s\n", what); else { printf("FAIL %s (line %d)\n", what, __LINE__); bad++; } } while (0)
#define PG 0x4000
#define RW (VPROT_READ | VPROT_WRITE | VPROT_COMMITTED)
static struct file_view *block_new( char *at, size_t size, BYTE vprot )   /* NtAllocateVirtualMemory */
{
    sigset_t s; struct file_view *v = NULL; int i;
    server_enter_uninterrupted_section( &virtual_mutex, &s );
    for (i = 0; !v; i++) if (!views[i].size) v = &views[i];
    if (mmap( at, size, get_unix_prot( vprot ), MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0 ) != at) exit( 2 );
    for (i = 0; i < (int)(size >> 14); i++) vp[((at - BASE) >> 14) + i] = vprot;
    v->base = at; v->size = size; v->protect = VPROT_READ | VPROT_WRITE;
    ios_swap_whole_resv( v, vprot );
    server_leave_uninterrupted_section( &virtual_mutex, &s );
    ios_swap_late_run( size );
    return v;
}
static void block_free( struct file_view *v )   /* delete_view */
{
    sigset_t s;
    server_enter_uninterrupted_section( &virtual_mutex, &s );
    ios_swap_release_range( v->base, v->size, 0 );
    mmap( v->base, v->size, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0 );
    memset( (void *)&vp[((char *)v->base - BASE) >> 14], 0, v->size >> 14 );
    v->size = 0;
    server_leave_uninterrupted_section( &virtual_mutex, &s );
}
static void protect( char *a, size_t n, BYTE vprot, int release )   /* set_protection */
{
    sigset_t s; size_t i;
    server_enter_uninterrupted_section( &virtual_mutex, &s );
    if (release) ios_swap_release_range( a, n, 1 );
    for (i = 0; i < n >> 14; i++) vp[((a - BASE) >> 14) + i] = vprot;
    mprotect_range( a, n, 0, 0 );
    server_leave_uninterrupted_section( &virtual_mutex, &s );
}
static int in_file( const void *p )
{
    char line[512]; int r = -1; FILE *f = fopen( "/proc/self/maps", "r" );
    while (fgets( line, sizeof(line), f ))
    {
        unsigned long lo, hi; char pm[5];
        if (sscanf( line, "%lx-%lx %4s", &lo, &hi, pm ) == 3 && (uintptr_t)p >= lo && (uintptr_t)p < hi) { r = pm[3] == 's'; break; }
    }
    fclose( f );
    return r;
}
static unsigned long faults, unserved;
static void segv( int sig, siginfo_t *si, void *ctx )
{
    static __thread uintptr_t last; static __thread int again;
    uintptr_t a = (uintptr_t)si->si_addr;
    (void)sig; (void)ctx;
    __sync_fetch_and_add( &faults, 1 );
    if (NAIVE)   /* what Wine did before: put the page's write access back, tell nobody */
    { if (get_unix_prot( get_host_page_vprot( (void *)(a & ~0x3fffUL) ) ) & PROT_WRITE) { mprotect( (void *)(a & ~0x3fffUL), PG, 3 ); return; } }
    else if (ios_swap_late_fault( a, 1 )) return;
    /* the block's protections changed under us between the store and here: look again, but not for ever */
    if (last != a) { last = a; again = 0; }
    if (++again < 20000) { sched_yield(); return; }
    __sync_fetch_and_add( &unserved, 1 );
    printf( "FAIL store at %p never served\n", si->si_addr );
    _exit( 1 );
}

#define NB 24
#define BS ((size_t)6 << 20)
#define WT 4
static volatile int stop, hot;
static struct file_view *blk[NB];
/* a writer's cells: one 8-byte counter every 1000 bytes, at offsets that cross 4 KB and 16 KB pages, shifted per thread */
static char *cell( int b, int t, size_t i ) { return (char *)blk[b]->base + 0x3ffc - 1000 * 8 + 1000 * i + 16 * t; }
#define CELLS ((BS - 0x8000) / 1000)
static uint32_t want[WT][NB][CELLS + 1];
static void *writer( void *arg )
{
    int t = (int)(long)arg; unsigned long r = 88172645463325252ull + t * 977;
    while (!stop)
    {
        int b; size_t i; uint64_t v;
        r ^= r << 13; r ^= r >> 7; r ^= r << 17;
        b = (hot + r % 3) % NB; i = (r >> 20) % CELLS;   /* a game writes in a few blocks at a time */
        memcpy( &v, cell( b, t, i ), 8 ); v++; memcpy( cell( b, t, i ), &v, 8 );
        want[t][b][i]++;
    }
    return NULL;
}
static void *reader( void *arg )   /* virtual_locked_pread: the kernel stores into the blocks */
{
    int fd = open( "/dev/zero", O_RDONLY ); unsigned r = 7;
    (void)arg;
    while (!stop)
    {
        char *a = (char *)blk[(r = r * 1103515245 + 12345) % NB]->base + BS - 0x4000; ssize_t n;   /* the last page: no counters there */
        int kw = ios_swap_late_kw_begin( a, 0x3000 );
        n = read( fd, a, 0x3000 );
        ios_swap_late_kw_end( kw );
        if (n != 0x3000) { printf( "FAIL a kernel write hit a moving page: %zd errno %d\n", n, errno ); _exit( 1 ); }
        usleep( 50 );
    }
    return NULL;
}
static void *changer( void *arg )   /* VirtualProtect, and VirtualAlloc/Free next door */
{
    unsigned r = 3, i; (void)arg;
    while (!stop)
    {
        struct file_view *v;
        char *a = (char *)blk[(r = r * 1103515245 + 12345) % NB]->base + BS - 0x4000;
        protect( a - 0x4000 + 0x4000, PG, RW, 0 );
        v = block_new( BASE + NB * BS + (r >> 8) % 8 * BS, 0x200000, RW );
        for (i = 0; i < 128; i++) ((char *)v->base)[i * PG] = (char)i;
        usleep( 200 );
        for (i = 0; i < 128; i++) if (((char *)v->base)[i * PG] != (char)i) { printf( "FAIL a fresh block lost data\n" ); _exit( 1 ); }
        block_free( v );
    }
    return NULL;
}

int main( void )
{
    char path[] = "/tmp/swaplateXXXXXX"; int i, t; char *p; struct file_view *v, *w; size_t n; unsigned long lost = 0;
    struct sigaction sa; pthread_t th[WT + 2]; pthread_mutexattr_t at;
    setvbuf( stdout, NULL, _IONBF, 0 );
    pthread_mutexattr_init( &at ); pthread_mutexattr_settype( &at, PTHREAD_MUTEX_ERRORCHECK ); pthread_mutex_init( &virtual_mutex, &at );
    setenv( "MADEIRA_SWAP_COVERAGE", "broad", 1 ); setenv( "MADEIRA_SWAP_MIN_KB", "1024", 1 );
    ios_swap_fd = mkstemp( path ); unlink( path ); ios_swap_cap = (uint64_t)8 << 30; ios_swap_logical = (uint64_t)16 << 30;
    ios_swap_config();
    ftruncate( ios_swap_fd, (off_t)16 << 30 );
    if (mmap( BASE, SPAN, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE | MAP_FIXED, -1, 0 ) != BASE) return 2;
    memset( &sa, 0, sizeof(sa) ); sa.sa_sigaction = segv; sa.sa_flags = SA_SIGINFO | SA_NODEFER; sigaction( SIGSEGV, &sa, NULL );
    CHECK( ios_swap_broad && ios_swap_min == 1u << 20, "broad, 1 MB floor" );

    if (!strcmp( MODE, "off" ))
    {
        v = block_new( BASE, 8 << 20, RW );
        CHECK( in_file( v->base ) == 1 && !ios_swap_late_n && !ios_swap_late_live, "switch unset: a new block is in the file at once, nothing noted" );
        block_free( v );
        CHECK( !ios_swap_n && !ios_swap_bytes, "and leaves it on release" );
        return bad != 0;
    }
    setenv( "MADEIRA_SWAP_LATE", "1", 1 );
    if (!strcmp( MODE, "rocket-league" ))   /* 0.3.23: with a floor of 8 MB 2954 MB of blocks under it never moved */
    {
        ios_swap_min = (size_t)LIST_MIN_MB << 20;
        for (i = 0; i < 16; i++) { v = block_new( BASE + i * 0x410000, 0x410000, RW ); memset( v->base, i + 1, v->size ); }
        CHECK( ios_swap_late_n == 16 && !ios_swap_n, "blocks of 4 MB + 64 KB are noted and load in RAM" );
        fake_left = (size_t)1400 << 20; ios_swap_late_run( 0x10000 );
        CHECK( ios_swap_late_moved == 16ull * 0x410000, "near the limit all of them move" );
        for (i = t = 0; i < 16; i++) for (n = 0; n < 0x410000; n += 4096) if (BASE[i * 0x410000 + n] != i + 1) t++;
        CHECK( !t, "with their contents" );
        return bad != 0;
    }
    if (!strcmp( MODE, "basic" ))
    {
        v = block_new( BASE, 20 << 20, RW ); p = v->base;
        CHECK( in_file( p ) == 0 && ios_swap_late_n == 1 && !ios_swap_n, "on: a new block stays anonymous" );
        for (n = 0; n < (20 << 20); n += 8) if (n < (5 << 20) || n >= (9 << 20)) *(uint64_t *)(p + n) = n * 7 + 1;
        protect( p + (16 << 20), 4 * PG, VPROT_READ | VPROT_COMMITTED, 0 );
        protect( p + (18 << 20), 4 * PG, 0, 0 );   /* not committed */
        w = block_new( BASE + (32 << 20), 1 << 20, RW );
        CHECK( ios_swap_late_n == 2 && !ios_swap_n, "with room left nothing moves" );
        fake_left = (size_t)1400 << 20;
        ios_swap_late_run( 0x10000 );
        CHECK( ios_swap_late_moved == (21u << 20) && in_file( p ) == 1 && in_file( p + (19 << 20) ) == 1 && in_file( w->base ) == 1, "1400 MB left: the blocks move" );
        for (n = 0, t = 0; n < (18 << 20); n += 8) if (*(uint64_t *)(p + n) != (n < (5 << 20) || n >= (9 << 20) ? n * 7 + 1 : 0)) t++;
        CHECK( !t, "with their contents" );
        { struct stat st; fstat( ios_swap_fd, &st ); CHECK( st.st_blocks * 512ull < (17u << 20), "never-written pages take no disk" ); }
        CHECK( mprotect_range( p, PG, 0, 0 ) == 0 && !ios_swap_late_a, "no move is left open" );
        { char l[512], want_ro[32]; int ro = 0; FILE *f = fopen( "/proc/self/maps", "r" ); sprintf( want_ro, "%lx-", (unsigned long)(p + (16 << 20)) );
          while (fgets( l, sizeof(l), f )) if (!strncmp( l, want_ro, strlen( want_ro ) ) && strstr( l, " r--s " )) ro = 1; fclose( f ); CHECK( ro, "a read-only page stays read-only" ); }
        for (i = 0; i < 80; i++)   /* decommit_pages' first choice, then its fallback */
        {
            sigset_t s; server_enter_uninterrupted_section( &virtual_mutex, &s );
            if (!ios_swap_punch_resv( p + PG, 4 * PG )) { ios_swap_release_range( p + PG, 4 * PG, 0 ); anon_mmap_fixed( p + PG, 4 * PG, 3, 0 ); }
            server_leave_uninterrupted_section( &virtual_mutex, &s );
            if (*(uint64_t *)(p + PG)) { CHECK( 0, "a decommitted page reads zero" ); break; }
            *(uint64_t *)(p + PG) = 5;
        }
        CHECK( ios_swap_holes == 64 && in_file( p + PG ) == 0 && in_file( p ) == 1, "a scratch range leaves the file after 64 holes" );
        block_free( v ); block_free( w );
        CHECK( !ios_swap_late_n && !ios_swap_n && !ios_swap_bytes, "freed blocks are forgotten" );

        fake_left = (size_t)700 << 20;
        v = block_new( BASE, 4 << 20, RW );
        CHECK( in_file( v->base ) == 1 && !ios_swap_late_n, "700 MB left: a new block goes to the file at once" );
        block_free( v );

        fake_left = (size_t)4000 << 20;
        v = block_new( BASE, 12 << 20, RW ); p = v->base; memset( p, 9, 12 << 20 );
        madeira_swap_late_pin( p + 0x5000, 0x8000 );
        CHECK( in_file( p ) == 1 && in_file( p + (11 << 20) ) == 1 && ios_swap_late[0].pinned && p[7 << 20] == 9, "Metal's memory moves before Metal takes it" );
        block_free( v );
        v = block_new( BASE, 4 << 20, RW ); p = v->base; p[5] = 1;
        protect( p + PG, PG, RW | VPROT_GUARD, 1 );
        fake_left = (size_t)1400 << 20; ios_swap_late_run( 0x10000 );
        CHECK( in_file( p ) == 0 && ios_swap_late[0].pinned, "a block with a guard page stays in RAM" );
        block_free( v );
        fake_left = (size_t)4000 << 20;
        v = block_new( BASE, 12 << 20, RW ); p = v->base; memset( p, 3, 12 << 20 );
        fail_pwrite = 1; fake_left = (size_t)1400 << 20; ios_swap_late_run( 0x10000 );
        for (n = 0, t = 0; n < (12 << 20); n++) t += p[n] != 3;
        CHECK( !t && in_file( p ) == 0 && ios_swap_late_dead, "a failed write: the data stays in RAM, no more moves" );
        p[1] = 4;
        block_free( v );
        CHECK( !ios_swap_n && !ios_swap_late_n, "clean at the end" );
        return bad != 0;
    }

    /* race */
    slow_pwrite = 60;
    for (i = 0; i < NB; i++) blk[i] = block_new( BASE + i * BS, BS, RW );
    for (t = 0; t < WT; t++) pthread_create( &th[t], NULL, writer, (void *)(long)t );
    if (!NAIVE) { pthread_create( &th[WT], NULL, reader, NULL ); pthread_create( &th[WT + 1], NULL, changer, NULL ); }
    {
        uint64_t end = ios_swap_now_ns() + (NAIVE ? 4 : SECS) * 1000000000ull; unsigned long rounds = 0;
        while (ios_swap_now_ns() < end && !(NAIVE && rounds > 60))
        {
            usleep( 3000 );   /* let them write first */
            fake_left = (size_t)1400 << 20;
            for (i = 0; i < 2 * NB; i++) { hot = i % NB; ios_swap_late_run( 0x10000 ); usleep( 1000 ); }
            fake_left = (size_t)4000 << 20;
            rounds++;
            /* compare, then start again with fresh blocks in RAM */
            stop = 1; for (t = 0; t < WT; t++) pthread_join( th[t], NULL );
            if (!NAIVE) { pthread_join( th[WT], NULL ); pthread_join( th[WT + 1], NULL ); }
            for (t = 0; t < WT; t++) for (i = 0; i < NB; i++) for (n = 0; n < CELLS; n++)
            { uint64_t x; memcpy( &x, cell( i, t, n ), 8 ); if (x != want[t][i][n]) { lost++; want[t][i][n] = (uint32_t)x; } }
            for (i = 0; i < NB; i++) { p = blk[i]->base; block_free( blk[i] ); blk[i] = block_new( p, BS, RW ); }
            memset( want, 0, sizeof(want) );
            stop = 0;
            for (t = 0; t < WT; t++) pthread_create( &th[t], NULL, writer, (void *)(long)t );
            if (!NAIVE) { pthread_create( &th[WT], NULL, reader, NULL ); pthread_create( &th[WT + 1], NULL, changer, NULL ); }
        }
        stop = 1; for (t = 0; t < WT; t++) pthread_join( th[t], NULL );
        if (!NAIVE) { pthread_join( th[WT], NULL ); pthread_join( th[WT + 1], NULL ); }
        printf( "     %lu rounds, %llu MB moved, %llu moves called off, %lu faults, %lu counters wrong\n",
                rounds, ios_swap_late_moved >> 20, ios_swap_late_called_off, faults, lost );
        CHECK( !ios_swap_late_dead, "no write failed" );
        CHECK( ios_swap_late_moved > (100u << 20), "blocks moved while they were written" );
        if (NAIVE) { CHECK( lost > 0, "without the call-off stores ARE lost (the test can tell)" ); }
        else { CHECK( ios_swap_late_called_off > 20, "moves were called off by stores" ); CHECK( !lost, "no store was lost" ); }
    }
    return bad != 0;
}
'''

lists = (root / 'app/Madeira/GameRecommendations.swift').read_text(encoding='utf-8')
rocket = lists[lists.index('static let rocketLeague = GameRecommendation('):]
floor_mb = int(re.search(r'swap-min-mb = (\d+)\n', rocket).group(1))
with tempfile.TemporaryDirectory() as d:
    for mode, naive in (('off', 0), ('basic', 0), ('rocket-league', 0), ('race', 0), ('race', 1)):
        src = os.path.join(d, 't.c')
        exe = os.path.join(d, 't')
        head = '#define MODE "%s"\n#define NAIVE %d\n#define SECS %s\n#define LIST_MIN_MB %d\n' % (mode, naive, os.environ.get('SWAP_LATE_SECS', '8'), floor_mb)
        Path(src).write_text(head + prelude + core + stubs + glue + harness)
        r = subprocess.run(['cc', '-O2', '-w', '-pthread', '-o', exe, src], capture_output=True, text=True)
        if r.returncode:
            print(r.stderr[:4000])
            check(False, 'compiles (%s)' % mode)
            break
        r = subprocess.run([exe], capture_output=True, text=True, timeout=300)
        print('\n'.join(l for l in r.stdout.splitlines()))
        if r.returncode and r.stderr:
            print(r.stderr[:3000] if os.environ.get("SWAP_LATE_LOG") else r.stderr[-1500:])
        check(r.returncode == 0, 'run: %s%s' % (mode, ' (naive handler)' if naive else ''))

sig = (root / 'build/ntdll-unix/signal_arm64_ios.c').read_text()
srv = (root / 'build/ntdll-unix/server_ios.c').read_text()
gate = (root / 'app/Madeira/Winios/MetalBackgroundGate.m').read_text()


def fn(src, name):
    i = src.index(name)
    return src[i:src.index('\n}\n', i)]


check(sig.index('ios_swap_late_fault( (uintptr_t)req->code[1]') < sig.index('ml939: THE SUB-FLOOR SERVICE BELONGS HERE'),
      'the Mach exception thread asks swap-late before every other handler')
m = fn(virt, 'static int mprotect_range( void *base, size_t size, BYTE set, BYTE clear )\n{')
check(m.index('ios_swap_late_touch') < m.index('mprotect_range_raw('), 'mprotect_range calls a move off first')
for name in ('ssize_t virtual_locked_read( int fd', 'ssize_t virtual_locked_pread( int fd', 'ssize_t virtual_locked_recvmsg( int fd'):
    b = fn(virt, name)
    check('ios_swap_late_kw_begin' in b and 'ios_swap_late_kw_end' in b, name.split('(')[0].split()[-1] + ' announces its kernel write')
check('ios_swap_late_touch' in fn(virt, 'static NTSTATUS check_write_access( void *base'), 'check_write_access calls a move off')
check('ios_swap_late_touch' in fn(virt, 'static NTSTATUS decommit_pages( struct file_view *view, char *base'), 'decommit_pages calls a move off')
check('ios_swap_late_kw_begin' in fn(srv, 'static BOOL ios_read_reply_guest('), 'server replies announce their kernel write')
check('madeira_swap_late_pin(ptr, len);' in gate and 'newBufferWithBytesNoCopy:length:options:deallocator:' in gate, 'no-copy buffers are pinned first')
print('%d failure(s)' % len(failures))
sys.exit(1 if failures else 0)
