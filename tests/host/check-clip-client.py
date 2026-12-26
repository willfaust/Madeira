#!/usr/bin/env python3
"""A repeated ClipCursor is answered by win32u, without the wineserver; no Wine runs.

Compiles the production server code (build/wineserver/queue_ios.c set_clip_rectangle
with its switches), the production client code (NtUserClipCursor in
build/win32u-unix/input_ios.c), the record they share (build/madeira_clip_shm.h) and
Wine's own shared structures and write macros, against a small desktop model:
  - oracle: 400,000 random steps (two threads' clips, NULL, empty and off-screen
    rectangles, SetCursorPos, a cursor left outside the clip, monitor changes,
    foreground resets, clip values written behind set_clip_rectangle, a new object
    id, a reused slot, a change of desktop). Every call the client answers itself
    is replayed on the server code, which must change nothing and notify no one;
  - each condition of madeira_clip_repeats is needed: without it the oracle fails;
  - the cases by name: first call of a thread, reset, monitors, warp, other thread;
  - a writer and three readers race under ThreadSanitizer: no rectangle that was
    never asked for is ever answered, and without the sequence check one is;
  - MADEIRA_CLIP_CLIENT=0 and MADEIRA_CLIP_NOTIFY_ALWAYS=1 send every call;
  - the record fits in the unused end of a shared object, so no structure grows.
Needs python3, a C compiler (CC, default cc) and the wine submodule.
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import os
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
proto_h = root / 'wine/include/wine/server_protocol.h'
if not proto_h.exists():
    print('SKIP: the wine submodule is not checked out')
    sys.exit(0)
proto = proto_h.read_text()
file_h = (root / 'wine/server/file.h').read_text()
queue = (root / 'build/wineserver/queue_ios.c').read_text()
client = (root / 'build/win32u-unix/input_ios.c').read_text()
header = (root / 'build/madeira_clip_shm.h').read_text()


def cut(text, start, end):
    i = text.index(start)
    return text[i:text.index(end, i) + len(end)]


shared_types = (cut(proto, 'struct ratio\n', '};\n') +
                cut(proto, 'struct obj_locator\n', '};\n') +
                cut(proto, '#define MAX_ATOM_LEN', '} shared_object_t;\n'))
write_macros = cut(file_h, '#define SHARED_WRITE_BEGIN(', '} while(0)\n')
server = queue[queue.index('/* madeira-bcd: a ClipCursor that changes nothing'):
               queue.index('\n}\n', queue.index('void set_clip_rectangle(')) + 3]
clip_cursor = client[client.index('extern unsigned long ios_clip_client_repeats;'):]

HARNESS = r'''
#include <assert.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#ifdef RACE  /* the sequence lock's payload is volatile and raced on purpose; everything else is checked */
void __tsan_volatile_read1(void *p) {} void __tsan_volatile_read2(void *p) {} void __tsan_volatile_read4(void *p) {}
void __tsan_volatile_read8(void *p) {} void __tsan_volatile_read16(void *p) {}
void __tsan_volatile_write1(void *p) {} void __tsan_volatile_write2(void *p) {} void __tsan_volatile_write4(void *p) {}
void __tsan_volatile_write8(void *p) {} void __tsan_volatile_write16(void *p) {}
#endif
typedef int BOOL, LONG, NTSTATUS; typedef long long LONG64, timeout_t; typedef unsigned long long UINT64, object_id_t, mem_size_t, mod_handle_t;
typedef unsigned int UINT, user_handle_t, data_size_t, atom_t; typedef unsigned short WCHAR;
#define __int64 long long
#define WINAPI
#define FALSE 0
#define TRUE 1
#define WH_MINHOOK (-1)
#define WH_MAXHOOK 14
#define SET_CURSOR_CLIP   0x08
#define SET_CURSOR_NOCLIP 0x10
#define SET_CURSOR_FSCLIP 0x20
#define WM_WINE_CLIPCURSOR 0x80000004
#define STATUS_PENDING 0x103
#define max(a,b) ((a) > (b) ? (a) : (b))
#define min(a,b) ((a) < (b) ? (a) : (b))
#define CONTAINING_RECORD(p,t,f) ((t *)((char *)(p) - offsetof(t, f)))
#define WriteRelease64(p,v) __atomic_store_n( (p), (v), __ATOMIC_RELEASE )
#include <stddef.h>
struct rectangle { int left, top, right, bottom; };
typedef struct { int left, top, right, bottom; } RECT;
typedef unsigned long long lparam_t, client_ptr_t;
''' + shared_types + '\n@HEADER@\n' + write_macros + r'''
/* ---- server ---- */
struct desktop { desktop_shm_t *shared; unsigned int clip_flags; };
static int queued, posted, warped, drop_warp;
static struct rectangle screen = { 0, 0, 1920, 1080 };
static void get_virtual_screen_rect( struct desktop *d, struct rectangle *r, int raw ) { *r = screen; }
static void set_cursor_pos( struct desktop *d, int x, int y )
{
    warped++;
    if (drop_warp) return;   /* a hook can swallow the mouse move */
    SHARED_WRITE_BEGIN( d->shared, desktop_shm_t ) { shared->cursor.x = x; shared->cursor.y = y; } SHARED_WRITE_END;
}
static void post_desktop_message( struct desktop *d, unsigned int m, unsigned long w, long l ) { posted++; }
static void queue_cursor_message( struct desktop *d, unsigned int win, unsigned int m, unsigned long w, long l ) { queued++; }
#line 1 "queue_ios.c set_clip_rectangle"
''' + server + r'''
#line 200 "harness"
/* ---- client ---- */
struct object_lock { UINT64 id, seq; };
#define OBJECT_LOCK_INIT {0}
static shared_object_t obj[2];
static struct desktop desk[2] = { { &obj[0].shm.desktop, 0 }, { &obj[1].shm.desktop, 0 } };
static __thread int on;                /* desktop of this thread */
static __thread unsigned long sent;    /* requests it made */
static __thread int queue_made;
static NTSTATUS get_shared_desktop( struct object_lock *lock, const desktop_shm_t **shm )
{
    const shared_object_t *o = &obj[on];
    if (lock->id)
    {
        __atomic_thread_fence( __ATOMIC_ACQUIRE );
#ifndef NO_SEQ_CHECK
        if (__atomic_load_n( &o->seq, __ATOMIC_RELAXED ) == lock->seq)
#endif
            return 0;
    }
    while ((lock->seq = __atomic_load_n( &o->seq, __ATOMIC_RELAXED )) & 1) ;
    __atomic_thread_fence( __ATOMIC_ACQUIRE );
    *shm = &o->shm.desktop;
    lock->id = o->id;
    return STATUS_PENDING;
}
static BOOL IsRectEmpty( const RECT *r ) { return r->left >= r->right || r->top >= r->bottom; }
static UINT get_thread_dpi(void) { return 96; }
static RECT map_rect_virt_to_raw( RECT r, UINT dpi ) { return r; }
static struct rectangle wine_server_rectangle( RECT r ) { struct rectangle ret = { r.left, r.top, r.right, r.bottom }; return ret; }
static BOOL server_clip( const RECT *rect )
{
    struct rectangle r;
    if (rect && (rect->left > rect->right || rect->top > rect->bottom)) return FALSE;
    sent++;
    queue_made = 1;
    if (rect) { r = wine_server_rectangle( *rect ); set_clip_rectangle( &desk[on], &r, SET_CURSOR_CLIP, 0 ); }
    else set_clip_rectangle( &desk[on], NULL, SET_CURSOR_NOCLIP, 0 );
    return TRUE;
}
#ifdef RACE
static BOOL upstream_NtUserClipCursor( const RECT *rect ) { sent++; return TRUE; }  /* the writer is the only server */
#else
#define upstream_NtUserClipCursor server_clip
#endif
#line 1 "input_ios.c NtUserClipCursor"
''' + clip_cursor + r'''
#line 300 "harness"
static int fails;
#define CHECK(c) do { if (!(c)) { printf( "FAIL line %d: %s\n", __LINE__, #c ); fails++; } } while (0)
static UINT64 next_id = 100;
static void new_object( int d, int fill )   /* create_desktop on a reused slot: only the documented fields are set */
{
    if (fill) memset( (void *)&obj[d].shm, fill, sizeof(obj[d].shm) );
    SHARED_WRITE_BEGIN( desk[d].shared, desktop_shm_t )
    {
        memset( (void *)&shared->cursor, 0, sizeof(shared->cursor) );
        shared->monitor_serial = 1;
        __obj->id = ++next_id;
    }
    SHARED_WRITE_END;
    desk[d].clip_flags = 0;
}
static void set_monitors( int w, int h )
{
    int d;
    if (w == screen.right && h == screen.bottom) return;
    screen.right = w; screen.bottom = h;
    for (d = 0; d < 2; d++)
        SHARED_WRITE_BEGIN( desk[d].shared, desktop_shm_t ) { shared->monitor_serial++; } SHARED_WRITE_END;
}
static void put_cursor( int d, int x, int y )
{
    SHARED_WRITE_BEGIN( desk[d].shared, desktop_shm_t ) { shared->cursor.x = x; shared->cursor.y = y; } SHARED_WRITE_END;
}
static void put_clip( int d, int w, int h )   /* window_ios.c, winstation.c: the clip of a new desktop window */
{
    struct rectangle r = { 0, 0, w, h };
    SHARED_WRITE_BEGIN( desk[d].shared, desktop_shm_t ) { shared->cursor.clip = r; } SHARED_WRITE_END;
}

/* calls the client; when it answers itself, runs the server code too and compares everything it can change */
static int bad;
static int call( const RECT *r )
{
    unsigned long before = sent;
    int q = queued, p = posted, w = warped, had_queue = queue_made;
    unsigned int flags = desk[on].clip_flags;
    desktop_shm_t copy;
    BOOL ret = NtUserClipCursor( r );

    if (sent != before || !ret) return 0;
    memcpy( (void *)&copy, (void *)desk[on].shared, sizeof(copy) );
    server_clip( r );
    sent = before;
    if (!had_queue || flags != desk[on].clip_flags || q != queued || p != posted || w != warped ||
        memcmp( (void *)&copy, (void *)desk[on].shared, sizeof(copy) )) bad++;
    return 1;
}

static void *newcomer( void *r ) { on = 0; return (void *)(long)call( r ); }   /* a thread with no message queue */

static int fuzz( int steps )
{
    static const RECT rects[] = { {0,0,1920,1080}, {100,100,900,700}, {-50,-50,3000,3000}, {800,600,810,610},
                                  {100,100,900,701}, {100,100,901,700}, {100,101,900,700}, {101,100,900,700},
                                  {5,5,5,50}, {9,9,3,3}, {0,0,1024,768}, {2500,2500,2600,2600} };
    const RECT *last = &rects[1];
    int i, skipped = 0;
    pthread_t t;
    void *ret;

    srandom( 1 );
    new_object( 0, 0xff ); new_object( 1, 0 );
    for (i = 0; i < steps; i++)
    {
        int k = random() % 64, d = random() % 2;
        switch (k)
        {
        case 0: set_monitors( random() % 2 ? 1920 : 1280, 1080 ); break;
        case 1: set_clip_rectangle( &desk[d], NULL, SET_CURSOR_NOCLIP, 1 ); break;           /* foreground change */
        case 2: put_clip( d, 1024, 768 ); break;
        case 3: put_cursor( d, random() % 2200 - 100, random() % 1300 - 100 ); break;        /* may be outside */
        case 4: drop_warp = random() % 2; break;
        case 5: SHARED_WRITE_BEGIN( desk[d].shared, desktop_shm_t ) { __obj->id = ++next_id; } SHARED_WRITE_END; break;
        case 6: if (!(random() % 8)) new_object( d, random() % 2 ? 0xff : 0 ); break;
        case 7: on = d; break;
        case 8: { struct rectangle r = { 100, 100, 900, 700 };                               /* fullscreen clipping */
                  set_clip_rectangle( &desk[d], &r, SET_CURSOR_CLIP | SET_CURSOR_FSCLIP, 0 ); break; }
        case 9: { struct rectangle r = { 800, 600, 810, 610 };                               /* another thread's clip */
                  set_clip_rectangle( &desk[d], random() % 2 ? &r : NULL, 0, 0 );
                  set_clip_rectangle( &desk[d], &r, SET_CURSOR_CLIP, 0 ); break; }
        case 10: if (!(random() % 64)) { pthread_create( &t, 0, newcomer, (void *)last ); pthread_join( t, &ret ); } break;
        case 11: case 12: last = NULL; break;
        case 13: case 14: case 15: case 16: case 17: last = &rects[random() % (sizeof(rects) / sizeof(rects[0]))]; break;
        case 18: { int f = open_slot( d ); (void)f; break; }
        default: skipped += call( last );
        }
    }
    return skipped;
}

static void cases(void)
{
    RECT game = { 100, 100, 900, 700 }, copy = game, empty = { 5, 5, 5, 50 }, inverted = { 9, 9, 3, 3 };
    struct rectangle other = { 0, 0, 640, 480 };
    pthread_t t;
    void *ret;

    on = drop_warp = 0;
    set_monitors( 1920, 1080 );
    new_object( 0, 0xff );
    CHECK( !call( &game ) );                       /* the first call is sent */
    CHECK( call( &game ) && call( &copy ) );       /* the same values are a repeat */
    pthread_create( &t, 0, newcomer, &game ); pthread_join( t, &ret );
    CHECK( !ret );                                 /* a thread's first call makes its message queue */
    CHECK( call( &game ) );
    set_clip_rectangle( &desk[0], NULL, SET_CURSOR_NOCLIP, 1 );   /* window activation, desktop resize */
    CHECK( !call( &game ) && call( &game ) );
    set_clip_rectangle( &desk[0], &other, SET_CURSOR_CLIP, 0 );   /* another process */
    CHECK( !call( &game ) && call( &game ) );
    set_monitors( 1280, 1080 );
    CHECK( !call( &game ) && call( &game ) );
    drop_warp = 1; put_cursor( 0, 20, 20 );        /* outside the clip: the server warps it back each time */
    CHECK( !call( &game ) && !call( &game ) );
    drop_warp = 0;
    CHECK( !call( &game ) && desk[0].shared->cursor.x == 100 && call( &game ) );
    put_cursor( 0, 899, 699 ); CHECK( call( &game ) );
    put_cursor( 0, 900, 699 ); CHECK( !call( &game ) );
    CHECK( !call( NULL ) && call( NULL ) );
    CHECK( !call( &empty ) && !call( &empty ) );   /* sent every time */
    sent = 0; CHECK( !NtUserClipCursor( &inverted ) && !sent );
    CHECK( !call( NULL ) );
    SHARED_WRITE_BEGIN( desk[0].shared, desktop_shm_t ) { __obj->id = ++next_id; } SHARED_WRITE_END;
    CHECK( !call( NULL ) );
}

#ifdef RACE
static int stop;
static unsigned long torn, hits;
static void *reader( void *arg )
{
    unsigned int seed = (unsigned int)(long)arg;
    unsigned long h = 0, t = 0;
    RECT all = { 0, 0, 1920, 1080 };
    NtUserClipCursor( &all );   /* sets sent_to */
    while (!__atomic_load_n( &stop, __ATOMIC_RELAXED ))
    {
        int i = rand_r( &seed ) % 4, j = (i + rand_r( &seed ) % 2) % 4;
        RECT r = { i, i, 1000 + j, 1000 + j };
        BOOL ret;
        sent = 0;
        ret = NtUserClipCursor( &r );
        if (ret && !sent) { if (i == j) h++; else t++; }   /* i != j was never asked for */
    }
    __atomic_fetch_add( &hits, h, __ATOMIC_RELAXED );
    __atomic_fetch_add( &torn, t, __ATOMIC_RELAXED );
    return NULL;
}
static int race(void)
{
    pthread_t t[3];
    long i;
    new_object( 0, 0xff );
    put_cursor( 0, 500, 500 );
    for (i = 0; i < 3; i++) pthread_create( &t[i], NULL, reader, (void *)(i + 1) );
    for (i = 0; i < RACE; i++)
    {
        struct rectangle r = { i % 4, i % 4, 1000 + i % 4, 1000 + i % 4 };
        set_clip_rectangle( &desk[0], &r, SET_CURSOR_CLIP, 0 );
    }
    __atomic_store_n( &stop, 1, __ATOMIC_RELAXED );
    for (i = 0; i < 3; i++) pthread_join( t[i], NULL );
    printf( "race: %lu answered, %lu torn\n", hits, torn );
    return torn || !hits;
}
#endif

int main( int argc, char **argv )
{
    int skipped;
#ifdef RACE
    return race();
#endif
    if (argc > 1)
    {
        skipped = fuzz( 50000 );
        printf( "switched off: %d answered\n", skipped );
        return skipped != 0;
    }
    _Static_assert( sizeof(madeira_clip_shm_t) < sizeof(class_shm_t), "inside the largest member" );
    _Static_assert( offsetof( madeira_clip_shm_t, desktop ) == 0, "Wine's fields first" );
    skipped = fuzz( 400000 );
#ifndef MUTANT
    CHECK( skipped > 100000 );
    cases();
#endif
    printf( "oracle: %d of 400000 steps answered by the client, %d wrong\n", skipped, bad );
    return fails || bad;
}
'''.replace("        case 18: { int f = open_slot( d ); (void)f; break; }\n", '')

# every condition a client answer depends on -> what replaces it
MUTANTS = {
    'flags': ('shm->flags == flags', '1'),
    'monitors': ('shm->monitors == desktop->monitor_serial', '1'),
    'rectangle': ('(!req || madeira_clip_rect_equal( &shm->req, req ))', '1'),
    'clip in place': ('madeira_clip_rect_equal( &shm->clip, &desktop->cursor.clip )', '1'),
    'cursor x': ('desktop->cursor.x >= desktop->cursor.clip.left && desktop->cursor.x < desktop->cursor.clip.right', '1'),
    'cursor y': ('desktop->cursor.y >= desktop->cursor.clip.top && desktop->cursor.y < desktop->cursor.clip.bottom', '1'),
}
FLAGS = ['-std=gnu11', '-O2', '-w', '-pthread']


def run(name, defines=(), mutate=None, args=(), env=None):
    text = header
    source = HARNESS
    if mutate:
        old, new = mutate
        assert (text + source).count(old) == 1, old
        text, source = text.replace(old, new), source.replace(old, new)
    c = Path(tmp) / f'{name.replace(" ", "_")}.c'
    c.write_text(source.replace('@HEADER@', text))
    exe = c.with_suffix('')
    subprocess.run([os.environ.get('CC', 'cc'), *FLAGS, *defines, str(c), '-o', str(exe)], check=True)
    out = subprocess.run([str(exe), *args], capture_output=True, text=True, env=dict(os.environ, **(env or {})))
    return out.returncode, (out.stdout + out.stderr).strip()


# the race runs with a pause in the middle of the rectangle comparison, so a torn read is common
PAUSE = ('a->left == b->left && a->top == b->top &&',
         'a->left == b->left && a->top == b->top && ({ for (volatile int n = 0; n < 200; n++) ; 1; }) &&')
SAN = ['-g', '-fsanitize=address,undefined', '-fno-sanitize-recover=all']
TSAN = ['-g', '-fsanitize=thread', '-mllvm', '-tsan-distinguish-volatile=1']
jobs = {
    'oracle': dict(defines=SAN),
    'client off': dict(args=['off'], env={'MADEIRA_CLIP_CLIENT': '0'}),
    'notify always': dict(args=['off'], env={'MADEIRA_CLIP_NOTIFY_ALWAYS': '1'}),
    'race': dict(defines=['-DRACE=400000'], mutate=PAUSE),
    'race tsan': dict(defines=['-DRACE=60000', *TSAN], mutate=PAUSE),
    'race no seq': dict(defines=['-DRACE=400000', '-DNO_SEQ_CHECK'], mutate=PAUSE),
    'queue': dict(defines=['-DMUTANT'], mutate=('sent_to == lock.id', '1')),
}
jobs.update({f'without {n}': dict(defines=['-DMUTANT'], mutate=m) for n, m in MUTANTS.items()})
must_fail = {'race no seq', 'queue'} | {f'without {n}' for n in MUTANTS}

with tempfile.TemporaryDirectory(prefix='madeira-clip-') as tmp, ThreadPoolExecutor(2) as pool:
    results = {n: pool.submit(run, n, **kw) for n, kw in jobs.items()}
    ok = True
    for name, future in results.items():
        code, out = future.result()
        good = (code != 0) == (name in must_fail)
        ok &= good
        print(f'{"PASS" if good else "FAIL"}: {name}: {out}')
    if not ok:
        sys.exit(1)

build = (root / 'build/win32u-unix/build.sh').read_text()
assert 'compile_one "$BUILD_DIR/input_ios.c" "input"' in build, 'the archive must hold the wrapper'
assert '#include "../../wine/dlls/win32u/input.c"' in client and '#define NtUserClipCursor upstream_NtUserClipCursor' in client
census = (root / 'build/wineserver/request_ios.c').read_text()
assert 'repeated ClipCursor calls answered without the server so far: %lu' in census
print('PASS: built from input_ios.c, and the [srv-req] census reports the calls the client answered')
