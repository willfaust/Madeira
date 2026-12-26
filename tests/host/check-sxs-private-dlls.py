#!/usr/bin/env python3
"""sxs-private-dlls: a missing Common-Controls 6.0 no longer hides the DLLs a program keeps in a private assembly folder.
Cuts sxs_go_on_without() and parse_depend_manifests() out of actctx.c and runs them on made-up dependency lists."""
import pathlib, re, subprocess, sys, tempfile
root = pathlib.Path(__file__).resolve().parents[2]
src = (root / 'wine/dlls/ntdll/actctx.c').read_text(encoding='utf-8')
def cut(head):
    at = src.index(head); return src[at:src.index('\n}\n', at) + 3]
code = cut('static BOOL sxs_go_on_without(') + cut('static NTSTATUS parse_depend_manifests(')
code = re.sub(r'L"', '"', code)
c = r'''
#include <stdio.h>
#include <string.h>
#include <strings.h>
#include <stdlib.h>
typedef int BOOL; typedef int NTSTATUS; typedef char WCHAR; typedef struct { unsigned Length, MaximumLength; char *Buffer; } UNICODE_STRING;
#define TRUE 1
#define FALSE 0
#define STATUS_SUCCESS 0
#define STATUS_SXS_CANT_GEN_ACTCTX 14001
#define wcsicmp strcasecmp
#define ERR(...) (void)0
#define FIXME(...) (void)0
struct assembly_identity { const char *name; int version; BOOL optional, delayed; };
struct actctx_loader { struct assembly_identity *dependencies; unsigned int num_dependencies; };
static const char *here; static int looked;
static void RtlInitUnicodeString( UNICODE_STRING *s, const char *t ) { s->Buffer = (char *)t; }
static int RtlQueryEnvironmentVariable_U( void *e, UNICODE_STRING *n, UNICODE_STRING *v )
{ const char *x = getenv( n->Buffer ); if (!x) return 1; v->Length = strlen( x ); memcpy( v->Buffer, x, v->Length ); return 0; }
static int lookup_assembly( struct actctx_loader *a, struct assembly_identity *i ) { looked++; return strcmp( i->name, here ); }
''' + code + r'''
#define CC "Microsoft.Windows.Common-Controls"
int main(void)
{
    struct assembly_identity both[] = {{CC},{"blender.shared"}}, one[] = {{CC}}, other[] = {{"gone"},{"blender.shared"}};
    struct actctx_loader a = {both,2}, b = {one,1}, c = {other,2};
    here = "blender.shared";
    printf( "%d ", parse_depend_manifests( &a ) == 0 && looked == 2 );       /* the private folder is reached */
    printf( "%d ", parse_depend_manifests( &b ) == STATUS_SXS_CANT_GEN_ACTCTX );  /* nothing else named: as before */
    printf( "%d ", parse_depend_manifests( &c ) == STATUS_SXS_CANT_GEN_ACTCTX );  /* another assembly missing: as before */
    setenv( "MADEIRA_SXS_PRIVATE_DLLS", "0", 1 );
    printf( "%d\n", parse_depend_manifests( &a ) == STATUS_SXS_CANT_GEN_ACTCTX );
    return 0;
}
'''
with tempfile.TemporaryDirectory() as d:
    p = pathlib.Path(d); (p / 't.c').write_text(c)
    subprocess.run(['cc', '-w', '-o', str(p / 't'), str(p / 't.c')], check=True)
    out = subprocess.run([str(p / 't')], capture_output=True, text=True).stdout.strip()
print('sxs-private-dlls:', out)
sys.exit(0 if out == '1 1 1 1' else 'FAIL')
