#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""winemetalgl-wmgl (PR #8 by BOR1NG / aaf2tbz, ported to the 186 Wine OpenGL driver API by the laptop):
the opt-in gl-backend = wmgl backend in build/win32u-unix/opengl_ios.c, the glIsSync(NULL) fix, notices and catalog.
Source checks only (the backend needs the WineMetalGL dylib on an iOS 26 device)."""
import re, subprocess, sys
from pathlib import Path
root = Path(__file__).resolve().parents[2]
gl = (root / 'build/win32u-unix/opengl_ios.c').read_text()
up = (root / 'wine/dlls/opengl32/unix_private.h').read_text()
cat = (root / 'build/tools/gen-config-catalog.py').read_text()
notices = (root / 'THIRD-PARTY-NOTICES.md').read_text()
fetch = (root / 'build/winemetalgl-ios/fetch.sh').read_text()
bad = 0
def check(ok, what):
    global bad
    print(('PASS: ' if ok else 'FAIL: ') + what); bad += not ok
w = gl[gl.index('static const struct opengl_driver_funcs wmgl_driver_funcs ='):]
w = w[:w.index('};')]
check(all(k in w for k in ('.p_init_extensions = wmgl_init_extensions', '.p_context_activate = wmgl_context_activate',
                           '.p_cleanup_thread = wmgl_cleanup_thread', '.p_surface_create = wmgl_surface_create')),
      'wmgl uses the 186 driver interface (init_extensions, context_activate, cleanup_thread)')
check('p_pbuffer_updated' not in w and 'p_pbuffer_bind' not in w and 'p_make_current' not in w and 'p_init_wgl_extensions' not in w,
      'no fields of the old (0.2.181) driver interface')
check('static BOOL wmgl_surface_create( struct client_surface *client, int format, struct opengl_drawable **drawable )' in gl
      and 'opengl_drawable_create( &wmgl_surface_funcs, format, client, NULL )' in gl and '.size = sizeof(struct wmgl_drawable)' in gl,
      'window drawables are made the 186 way (client surface, funcs carry the size)')
check('static struct opengl_context *wmgl_context_create( const struct opengl_context_attrs *attrs, struct opengl_context *share )' in gl
      and 'WGL_CONTEXT_PROFILE_MASK_ARB; a[n++] = attrs->profile' in gl, 'contexts take opengl_context_attrs, rebuilt as a WGL attribute list')
check('if (!draw || draw->funcs != &wmgl_surface_funcs) return wmgl_bind_no_buffer( context );' in gl,
      'a context made current without a wmgl drawable gets the small per-thread pbuffer')
check('else if (backend && !strcmp( backend, "wmgl" ))' in gl and 'wmgl unavailable, falling back to OpenGL ES' in gl,
      'opt-in only (gl-backend = wmgl), OpenGL ES when it cannot start')
check('return sync ? (GLsync)(UINT_PTR)sync->unix_handle : NULL;' in up, 'glIsSync( NULL ): get_unix_sync takes a NULL sync (in-tree wine)')
r = subprocess.run(['git', 'apply', '--reverse', '--check', str(root / 'patches/wine-opengl-winios.patch')],
                   cwd=root / 'wine', capture_output=True, text=True)
check(r.returncode == 0, 'build/ntdll-unix/build.sh check: patches/wine-opengl-winios.patch still reverse-applies to the wine tree')
check('"gl-backend"' in cat and '("wmgl", "WineMetalGL (experimental)")' in cat and 'WineMetalGL is experimental' in cat, 'catalog: gl-backend offers wmgl, labelled Experimental; unset = zink/gles (wmgl off by default)')
ver = re.search(r'^VERSION=(\S+)$', fetch, re.M)
check(ver is not None and f'**WineMetalGL** {ver.group(1)} | **LGPL-3.0-or-later**' in notices,
      'THIRD-PARTY-NOTICES: WineMetalGL, LGPL-3.0-or-later, the version fetch.sh pins')
lib = (root / 'app/Madeira/Library.swift').read_text()
check('static var glChoices: [(String, String)]' in lib and 'choicePicker("OpenGL", key: Self.glBackendKey' in lib
      and 'MADEIRA_GL_PICKER' in lib, 'wmgl-complete: Settings > Display and Graphics has the OpenGL picker (off: env.MADEIRA_GL_PICKER = 0)')
check(re.search(r'^SHA=[0-9a-f]{64}$', fetch, re.M) is not None and 'shasum -a 256 -c' in fetch, 'fetch.sh: release pinned by SHA-256 and checked')
sys.exit(1 if bad else 0)
