#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_GL_MAP_RETRY: a refused glMapBufferRange is asked for once more, and logged.

Runs the wrapper of build/win32u-unix/opengl_ios.c, cut out of the source, against a made-up OpenGL.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
s = (root / 'build/win32u-unix/opengl_ios.c').read_text(errors='surrogateescape').replace('\r\n', '\n')
a = s.index('static void *(*pz_glMapBufferRange)'); m = 'static void *zink_get_proc_address( const char *name )'
b = s.index('\n}', s.index(m)) + 2
CODE = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef unsigned GLenum, GLbitfield; typedef int GLint, BOOL; typedef intptr_t GLintptr, GLsizeiptr;
#define GL_BUFFER_SIZE 0x8764
#define GL_BUFFER_MAPPED 0x88BC
#define ERR(...) fprintf( stderr, __VA_ARGS__ )
static char mem[4096]; static int size, mapped, fails, finishes, error, bound = 1, maps;
static void *f_map( GLenum t, GLintptr o, GLsizeiptr l, GLbitfield x )
{ maps++; if (!bound || mapped || o < 0 || l <= 0 || o + l > size) { error = 0x502; return NULL; }
  if (fails) { fails--; error = 0x505; return NULL; } return mem + o; }
static void f_param( GLenum t, GLenum p, GLint *v ) { if (!bound) { error = 0x502; return; } *v = p == GL_BUFFER_SIZE ? size : mapped; }
static GLenum f_error( void ) { int e = error; error = 0; return e; }
static void f_finish( void ) { finishes++; }
static void f_other( void ) {}
static void (*pz_glFinish)( void ) = f_finish;
static void *get( const char *n )
{ if (!strcmp( n, "glMapBufferRange" )) return f_map; if (!strcmp( n, "glGetBufferParameteriv" )) return f_param;
  if (!strcmp( n, "glGetError" )) return f_error; return strcmp( n, "glNope" ) ? f_other : NULL; }
static void *(*pOSMesaGetProcAddress)( const char *name ) = get;
''' + s[a:b] + r'''
int main( int c, char **v )
{ void *(*map)( GLenum, GLintptr, GLsizeiptr, GLbitfield ) = zink_get_proc_address( "glMapBufferRange" ); void *p;
  int off = 128, len = 128, i;
  if (zink_get_proc_address( "glFlush" ) != (void *)f_other || zink_get_proc_address( "glNope" )) return 9;
  size = 4096;
  if (!strcmp( v[1], "once" )) fails = 1;
  if (!strcmp( v[1], "always" )) fails = 99;
  if (!strcmp( v[1], "past" )) off = 4000;
  if (!strcmp( v[1], "mapped" )) mapped = 1;
  if (!strcmp( v[1], "unbound" )) bound = 0;
  if (!strcmp( v[1], "many" )) { size = 0; for (i = 0; i < 100; i++) map( 0x8892, 0, 1, 0x22 ); return 0; }
  p = map( 0x8892, off, len, 0x22 );
  printf( "%s maps=%d finish=%d error=%d\n", p == mem + off ? "ok" : p ? "wrong" : "null", maps, finishes, !!error ); return 0; }
'''
bad = 0
def t(what, ok):
    global bad; bad += not ok; print(('PASS: ' if ok else 'FAIL: ') + what)
with tempfile.TemporaryDirectory() as d:
    Path(d, 't.c').write_text(CODE, errors='surrogateescape')
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-Wall', '-Werror', '-Wno-unused-function', '-Wno-misleading-indentation', '-o', f'{d}/t', f'{d}/t.c'], check=True)
    def run(arg, val=None):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_GL_MAP_RETRY'}
        if val is not None: env['MADEIRA_GL_MAP_RETRY'] = val
        r = subprocess.run([f'{d}/t', arg], env=env, capture_output=True, text=True, timeout=60)
        return (r.stdout.strip() if not r.returncode else f'exit {r.returncode}'), r.stderr
    t('a map that works is passed through, nothing logged', run('good') == ('ok maps=1 finish=0 error=0', ''))
    o, e = run('once'); t('refused once: works after glFinish, no error left', o == 'ok maps=2 finish=1 error=0' and 'worked after glFinish' in e and 'offset 128 length 128 access 0x22 | buffer size 4096 mapped 0' in e)
    o, e = run('always'); t('refused twice: null and the error stay', o == 'null maps=2 finish=1 error=1' and 'refused again' in e)
    for k in ('past', 'mapped', 'unbound'):
        o, e = run(k); t(f'{k}: not tried again, error stays', o == 'null maps=1 finish=0 error=1' and 'not valid' in e)
    t('at most 16 log lines', run('many')[1].count('\n') == 16)
    t('MADEIRA_GL_MAP_RETRY=0: as before', run('once', '0') == ('null maps=1 finish=0 error=1', ''))
sys.exit(bad != 0)
