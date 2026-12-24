#!/usr/bin/env python3
"""ec-session-wow-ntdll: a 32-bit child of an ARM64EC session runs on its own aarch64 ntdll; no Wine runs.

Fallout: New Vegas from Epic, 0.2.216 on iPhone14,2: the x64 Launcher.exe started falloutnvlauncher.exe (i386), which
got a copy of the session's ARM64EC ntdll. wow64.dll (aarch64) called an x64 export thunk of it and the process ended
with 0xC00000FD. Compiles the production code of build/ntdll-unix/loader_ios.c and wine/dlls/ntdll/unix/file.c:
  - which programs get it: the listed ones by default, every one with 1, none with 0;
  - the loader wires every slot of the private image and its pool copy, hands over the 32-bit init block, registers the
    image for the child, and fails (registering nothing) for an ARM64EC file, a missing export or a missing pool copy;
  - the child's opens of system32 DLLs go to sysaa64, only while it runs on such an image;
  - the child boot takes the new branch before the copy of the session's ntdll, and never for a 64-bit child.
Needs python3 and a C compiler (AddressSanitizer/UBSan when available).
"""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
loader = (root / 'build/ntdll-unix/loader_ios.c').read_text(encoding='utf-8', errors='surrogateescape')
filec = (root / 'wine/dlls/ntdll/unix/file.c').read_text(encoding='utf-8', errors='surrogateescape')
bridge = (root / 'app/Madeira/WineProcessBridge.m').read_text(encoding='utf-8', errors='surrogateescape')


def function(text, signature):
    start = text.index(signature)
    return text[start:text.index('\n}\n', start) + 3] + '\n'


# --- the child boot -------------------------------------------------------------
boot = loader[loader.index('DECLSPEC_EXPORT void wine_ios_child_main('):]
new = boot.index('else if (!is_machine_64bit( ios_cur_image_info()->Machine ) && is_arm64ec() && ios_ec_wow_ntdll_on())')
copy = boot.index('copy_failed = ios_jit_copy_module_for_child(pLdrInitializeThunk, child_peb) != 0;')
assert boot.index('load_wow64_ntdll( ios_cur_image_info()->Machine );') < new < copy, 'the init block is filled first'
branch = boot[new:copy]
assert 'ios_load_child_native_ntdll( child_peb ) != 0' in branch and 'CHILD_BOOT_FAIL(' in branch
assert branch.index('ios_pool_child_boot_set( 1 )') < branch.index('ios_load_child_native_ntdll(') < branch.index('ios_pool_child_boot_set( 0 )')
assert '{ "sysaa64", "aarch64-windows" }' in bridge, 'the farm behind the redirect'
create = filec[filec.index('NTSTATUS WINAPI NtCreateFile('):]
create = create[:create.index('\n}\n')]
gate = create[create.index('disposition == FILE_OPEN'):create.index('new_attr.ObjectName = &x64_name;')]
assert '!(access & IOS_X64_WRITE_ACCESS)' in gate and 'ios_aa64_farm_redirect( attr->ObjectName, x64_buf, &x64_name )' in gate

# --- the production code ----------------------------------------------------------
code = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
typedef unsigned short WCHAR, USHORT, WORD; typedef int BOOL; typedef unsigned int ULONG; typedef uint64_t ULONG64;
typedef uintptr_t ULONG_PTR, UINT_PTR, SIZE_T; typedef uint64_t unixlib_handle_t; typedef void *HMODULE;
#define TRUE 1
#define FALSE 0
#define ARRAY_SIZE(a) (sizeof(a)/sizeof((a)[0]))
#define IMAGE_FILE_MACHINE_I386  0x014c
#define IMAGE_FILE_MACHINE_AMD64 0x8664
#define IMAGE_FILE_MACHINE_ARM64 0xaa64
#define IMAGE_DIRECTORY_ENTRY_EXPORT 0
#define STATUS_IMAGE_NOT_AT_BASE 0x40000003u
typedef struct { USHORT Length, MaximumLength; WCHAR *Buffer; } UNICODE_STRING;
typedef struct { UNICODE_STRING *ObjectName; } OBJECT_ATTRIBUTES;
#define InitializeObjectAttributes(a,n,f,r,s) ((a)->ObjectName = (n))
typedef struct { USHORT Machine; } SECTION_IMAGE_INFORMATION;
typedef struct { UNICODE_STRING ImagePathName; } RTL_USER_PROCESS_PARAMETERS;
typedef struct { RTL_USER_PROCESS_PARAMETERS *ProcessParameters; } PEB;
typedef struct { PEB *Peb; } TEB;
typedef struct { int x; } IMAGE_EXPORT_DIRECTORY;
typedef struct { ULONG version, unknown1[3]; ULONG64 rest[9], ntdll_handle; } SYSTEM_DLL_INIT_BLOCK;
struct ios_ntdll_funcs { void *LdrInitializeThunk, *RtlUserThreadStart, *KiUserExceptionDispatcher, *KiUserApcDispatcher,
    *KiUserCallbackDispatcher, *KiUserEmulationDispatcher, *KiRaiseUserExceptionDispatcher, *DbgUiRemoteBreakin; };
struct ios_proc_ident { void *peb; SECTION_IMAGE_INFORMATION info; void *ntdll_module; struct ios_ntdll_funcs funcs; };
static struct ios_proc_ident ios_proc_idents[4];
static int ios_proc_ident_count;
static void *cur_peb;
static void *ios_jit_current_peb(void) { return cur_peb; }
static TEB cur_teb;
static TEB *NtCurrentTeb(void) { return &cur_teb; }

/* one image and its pool copy */
static ULONG64 image[128], pool[128];
static USHORT file_machine; static int has_pool, reloc; static const char *missing;
static const char *const names[] = { "LdrInitializeThunk", "RtlUserThreadStart", "KiUserExceptionDispatcher",
    "KiUserApcDispatcher", "KiUserCallbackDispatcher", "KiRaiseUserExceptionDispatcher", "DbgUiRemoteBreakin",
    "__wine_syscall_dispatcher", "__wine_unix_call_dispatcher", "__wine_unixlib_handle", "ios_teb_tsd_offset",
    "p_ios_jit_reverse_translate_addr", "ios_fex_arena_base", "ios_fex_arena_end", "LdrSystemDllInitBlock" };
static ULONG_PTR find_named_export( HMODULE m, const IMAGE_EXPORT_DIRECTORY *e, const char *n )
{
    unsigned int i; (void)m; (void)e;
    if (missing && !strcmp( n, missing )) return 0;
    for (i = 0; i < ARRAY_SIZE(names); i++) if (!strcmp( n, names[i] )) return (ULONG_PTR)&image[i + 1];
    return 0;
}
static void *slot( const char *n ) { return &pool[(ULONG64 *)find_named_export( 0, 0, n ) - image]; }
static const void *get_module_data_dir( HMODULE m, int d, void *s ) { static IMAGE_EXPORT_DIRECTORY e; (void)m; (void)d; (void)s; return &e; }
static const char *build_dir, *ntdll_dir, *dll_dir = "/app";
static const char *get_pe_dir( WORD m ) { return m == IMAGE_FILE_MACHINE_ARM64 ? "/aarch64-windows" : "/wrong"; }
static void init_unicode_string( UNICODE_STRING *s, const WCHAR *w ) { unsigned int n = 0; while (w[n]) n++; s->Buffer = (WCHAR *)w; s->Length = n * 2; }
static unsigned int open_builtin_pe_file( const char *name, OBJECT_ATTRIBUTES *a, void **module, SIZE_T *size,
    SECTION_IMAGE_INFORMATION *info, ULONG_PTR lo, ULONG_PTR hi, WORD machine, BOOL native, off_t off )
{
    (void)a; (void)lo; (void)hi; (void)native; (void)off;
    if (strcmp( name, "/app/aarch64-windows/ntdll.dll" ) || machine != IMAGE_FILE_MACHINE_ARM64) return 0xc0000135;
    *module = image; *size = sizeof(image); info->Machine = file_machine;
    return reloc ? STATUS_IMAGE_NOT_AT_BASE : 0;
}
static int relocated;
static unsigned int virtual_relocate_module( void *m ) { (void)m; relocated++; return 0; }
void *ios_jit_translate_addr( void *a )
{ return has_pool && (ULONG64 *)a >= image && (ULONG64 *)a < image + 128 ? (char *)pool + ((char *)a - (char *)image) : a; }
void ios_jit_sync_write( void *a, size_t n ) { memcpy( ios_jit_translate_addr( a ), a, n ); }
void *ios_jit_reverse_translate_addr( const void *a ) { return (void *)a; }
int ios_teb_tls_slot_offset = 0x130; ULONG_PTR ios_fex_arena_base_unix = 0x1000, ios_fex_arena_end_unix = 0x2000;
static void __wine_syscall_dispatcher(void) {}
static void __wine_unix_call_dispatcher(void) {}
static int unix_call_funcs[1];
static SYSTEM_DLL_INIT_BLOCK session_block, *pLdrSystemDllInitBlock = &session_block;
static void *set_peb, *set_module; static struct ios_ntdll_funcs set_funcs;
static void ios_set_proc_ntdll( void *peb, void *module, const struct ios_ntdll_funcs *f ) { set_peb = peb; set_module = module; set_funcs = *f; }
static int quiet( int fd, const char *f, ... ) { (void)fd; (void)f; return 0; }
#define dprintf quiet
'''
code += function(loader, 'static int ios_ec_wow_ntdll_wanted(') + function(loader, 'static int ios_ec_wow_ntdll_on(')
code += function(loader, 'int ios_wow_native_farm_cur(void)\n{') + function(loader, 'static int ios_load_child_native_ntdll( PEB *child_peb )')
code += '#define IOS_X64_BUF_CHARS 96\n#define IOS_X64_NAME_MAX 64\n'
code += function(filec, 'static BOOL ios_x64_ntdll_name_match( const WCHAR *w, const char *lit, unsigned int n )\n{')
code += function(filec, 'static BOOL ios_x64_ntdll_redirect(') + function(filec, 'static BOOL ios_aa64_farm_redirect(')
code += r'''
#define EXPECT(c) do { if (!(c)) { fprintf( stderr, "line %d: %s\n", __LINE__, #c ); return 1; } } while (0)
static WCHAR w[300]; static UNICODE_STRING us;
static UNICODE_STRING *mk( const char *s ) { unsigned int i; for (i = 0; s[i]; i++) w[i] = (unsigned char)s[i]; us.Buffer = w; us.Length = i * 2; return &us; }
static int wanted( const char *env, const char *path ) { mk( path ); return ios_ec_wow_ntdll_wanted( env, w, us.Length / 2 ); }
static char out[300];
static int redir( const char *s )
{
    WCHAR buf[IOS_X64_BUF_CHARS]; UNICODE_STRING o; unsigned int i;
    if (!ios_aa64_farm_redirect( mk( s ), buf, &o )) return 0;
    if (o.Length / 2 >= IOS_X64_BUF_CHARS || buf[o.Length / 2]) exit( 99 );
    for (i = 0; i < o.Length / 2; i++) out[i] = (char)buf[i];
    out[i] = 0;
    return 1;
}
static int load( USHORT machine, int with_pool, const char *gone )
{
    memset( image, 0, sizeof(image) ); memset( pool, 0, sizeof(pool) );
    file_machine = machine; has_pool = with_pool; missing = gone; set_peb = set_module = NULL;
    return ios_load_child_native_ntdll( (PEB *)0x7000 );
}
int main(void)
{
    static PEB peb; static RTL_USER_PROCESS_PARAMETERS params;
    char name[200];

    /* which programs */
    EXPECT( wanted( NULL, "C:\\Program Files\\Epic Games\\FalloutNewVegas\\Fallout New Vegas English\\FalloutNVLauncher.exe" ) );
    EXPECT( wanted( "", "C:/x/FALLOUTNV.EXE" ) && wanted( NULL, "ppgModCompiler.exe" ) );
    EXPECT( !wanted( NULL, "C:\\x\\MicrosoftEdgeWebview2Setup.exe" ) && !wanted( NULL, "C:\\falloutnv.exe\\other.exe" ) );
    EXPECT( !wanted( NULL, "C:\\x\\notfalloutnv.exe" ) && !wanted( NULL, "C:\\x\\falloutnv.exe.bak" ) && !wanted( NULL, "C:\\x\\falloutnv.ex" ) );
    EXPECT( wanted( "1", "C:\\x\\other.exe" ) && !wanted( "0", "C:\\x\\falloutnv.exe" ) && !wanted( NULL, "" ) );
    EXPECT( !ios_ec_wow_ntdll_wanted( NULL, NULL, 0 ) );
    cur_teb.Peb = &peb;
    unsetenv( "MADEIRA_EC_WOW_NTDLL" ); EXPECT( !ios_ec_wow_ntdll_on() );
    params.ImagePathName = *mk( "C:\\x\\falloutnv.exe" ); peb.ProcessParameters = &params; EXPECT( ios_ec_wow_ntdll_on() );
    setenv( "MADEIRA_EC_WOW_NTDLL", "0", 1 ); EXPECT( !ios_ec_wow_ntdll_on() );

    /* the private image */
    session_block.version = 0xf0; session_block.ntdll_handle = 0xfff30000;
    EXPECT( load( IMAGE_FILE_MACHINE_ARM64, 1, NULL ) == 0 && !relocated );
    EXPECT( set_peb == (void *)0x7000 && set_module == image );
    EXPECT( set_funcs.LdrInitializeThunk == &image[1] && set_funcs.RtlUserThreadStart == &image[2] && !set_funcs.KiUserEmulationDispatcher );
    EXPECT( *(void **)slot( "__wine_syscall_dispatcher" ) == (void *)__wine_syscall_dispatcher );
    EXPECT( *(void **)slot( "__wine_unix_call_dispatcher" ) == (void *)__wine_unix_call_dispatcher );
    EXPECT( *(UINT_PTR *)slot( "__wine_unixlib_handle" ) == (UINT_PTR)unix_call_funcs );
    EXPECT( *(unsigned int *)slot( "ios_teb_tsd_offset" ) == 0x130 );
    EXPECT( *(void **)slot( "p_ios_jit_reverse_translate_addr" ) == (void *)ios_jit_reverse_translate_addr );
    EXPECT( *(ULONG_PTR *)slot( "ios_fex_arena_base" ) == 0x1000 && *(ULONG_PTR *)slot( "ios_fex_arena_end" ) == 0x2000 );
    EXPECT( !memcmp( slot( "LdrSystemDllInitBlock" ), &session_block, sizeof(session_block) ) );
    EXPECT( !memcmp( image, pool, sizeof(image) ) );
    reloc = 1; EXPECT( load( IMAGE_FILE_MACHINE_ARM64, 1, NULL ) == 0 && relocated == 1 ); reloc = 0;
    EXPECT( load( IMAGE_FILE_MACHINE_ARM64, 1, "ios_fex_arena_base" ) == 0 );
    EXPECT( load( IMAGE_FILE_MACHINE_ARM64, 1, "p_ios_jit_reverse_translate_addr" ) == 0 );
    EXPECT( load( IMAGE_FILE_MACHINE_AMD64, 1, NULL ) != 0 && !set_peb );
    EXPECT( load( IMAGE_FILE_MACHINE_ARM64, 0, NULL ) != 0 && !set_peb );
    EXPECT( load( IMAGE_FILE_MACHINE_ARM64, 1, "LdrSystemDllInitBlock" ) != 0 && !set_peb );
    EXPECT( load( IMAGE_FILE_MACHINE_ARM64, 1, "KiUserExceptionDispatcher" ) != 0 && !set_peb );

    /* the DLL folder */
    ios_proc_ident_count = 3; cur_peb = (void *)0x7000;
    ios_proc_idents[0].peb = (void *)0x5000; ios_proc_idents[0].info.Machine = IMAGE_FILE_MACHINE_AMD64; ios_proc_idents[0].ntdll_module = image;
    ios_proc_idents[1].peb = (void *)0x6000; ios_proc_idents[1].info.Machine = IMAGE_FILE_MACHINE_I386;
    ios_proc_idents[2].peb = (void *)0x7000; ios_proc_idents[2].info.Machine = IMAGE_FILE_MACHINE_I386; ios_proc_idents[2].ntdll_module = image;
    EXPECT( redir( "\\??\\C:\\windows\\system32\\win32u.dll" ) && !strcmp( out, "\\??\\C:\\windows\\sysaa64\\win32u.dll" ) );
    EXPECT( redir( "\\??\\c:\\Windows\\System32\\UCRTBASE.DLL" ) && !strcmp( out, "\\??\\C:\\windows\\sysaa64\\UCRTBASE.DLL" ) );
    EXPECT( !redir( "\\??\\C:\\windows\\syswow64\\win32u.dll" ) && !redir( "\\??\\C:\\windows\\system32\\cmd.exe" ) );
    sprintf( name, "\\??\\C:\\windows\\system32\\%060d.dll", 0 ); EXPECT( redir( name ) && strlen( out ) == strlen( name ) - 1 );
    cur_peb = (void *)0x6000; EXPECT( !redir( "\\??\\C:\\windows\\system32\\win32u.dll" ) );   /* a copy of the session's ntdll */
    cur_peb = (void *)0x5000; EXPECT( !redir( "\\??\\C:\\windows\\system32\\win32u.dll" ) );   /* an x64 child */
    cur_peb = NULL; EXPECT( !redir( "\\??\\C:\\windows\\system32\\win32u.dll" ) );
    return 0;
}
'''

with tempfile.TemporaryDirectory(prefix='madeira-ec-wow-ntdll-') as directory:
    src, exe = Path(directory) / 'check.c', Path(directory) / 'check'
    src.write_text(code, encoding='utf-8', errors='surrogateescape')
    flags = [os.environ.get('CC', 'cc'), '-D_GNU_SOURCE', '-std=gnu11', '-fshort-wchar', '-Wall', '-Wextra', '-Werror',
             '-Wno-unused-function', '-Wno-missing-field-initializers', '-g', str(src), '-o', str(exe)]
    sanitize = ['-fsanitize=address,undefined', '-fno-sanitize-recover=all']
    if subprocess.run(flags[:1] + sanitize + flags[1:], capture_output=True).returncode != 0:
        r = subprocess.run(flags, capture_output=True, text=True)
        assert r.returncode == 0, r.stderr
    r = subprocess.run([str(exe)], capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
print('PASS check-ec-wow-ntdll')
