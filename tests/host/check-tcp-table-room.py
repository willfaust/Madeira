#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_TCP_TABLE_ROOM: a socket that changes state between the two passes of a connection list ends nothing.

Runs enum_tcp_connections and the get_tcp_connections handler of wine/server/sock.c, cut out of the source.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
text = (root / 'wine/server/sock.c').read_text(errors='surrogateescape')
def cut(head):
    a = text.index(head); return text[a:text.index('\n}', a) + 3]
code = '''
#include <arpa/inet.h>
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define WS_AF_INET 2
#define WS_AF_INET6 23
#define WS_SOCK_STREAM 1
#define STATUS_BUFFER_TOO_SMALL 1
typedef int MIB_TCP_STATE; typedef unsigned data_size_t;
struct object_ops { int x; } sock_ops;
struct object { struct object_ops *ops; };
struct process { unsigned id; } proc = { 8 };
union addr { struct { unsigned short sa_family; } addr; struct { unsigned short f, sin_port; struct { unsigned WS_s_addr; } sin_addr; } in;
             struct { unsigned short f, sin6_port; char sin6_addr[16]; unsigned sin6_scope_id; } in6; };
struct sock { struct object obj; int type, family, fd; union addr addr, peer_addr; int peer_addr_len; } socks[4];
union tcp_connection { struct { int family; unsigned owner; int state; } common;
    struct { int family; unsigned owner; int state; unsigned local_addr, local_port, remote_addr, remote_port; } ipv4;
    struct { int family; unsigned owner; int state; char local_addr[16], remote_addr[16]; unsigned local_scope_id, local_port, remote_scope_id, remote_port; } ipv6; };
static int states[2][4], pass; static union tcp_connection out[8];
static int get_unix_fd( int fd ) { return fd; }
static MIB_TCP_STATE get_tcp_socket_state( int fd ) { return states[pass][fd]; }
static void enum_handles_of_type( struct object_ops *ops, int (*cb)( struct process *, struct object *, void * ), void *user )
{ for (int i = 0; i < 4; i++) cb( &proc, &socks[i].obj, user ); pass++; }
static data_size_t get_reply_max_size(void) { return sizeof(out); }
static void set_error( int e ) {}
static void *set_reply_data_size( data_size_t s ) { memset( out, 0xaa, sizeof(out) ); return s ? out : NULL; }
struct { int state_filter; } reqs, *req = &reqs; struct { unsigned count; } replys, *reply = &replys;
''' + cut('struct enum_tcp_connection_info\n') + ';\n' + cut('static int enum_tcp_connections(') + cut('DECL_HANDLER(get_tcp_connections)').replace('DECL_HANDLER(get_tcp_connections)', 'static void handler(void)') + '''
int main( int argc, char **argv )
{
    for (int i = 0; i < 4; i++) { socks[i] = (struct sock){ { &sock_ops }, WS_SOCK_STREAM, WS_AF_INET, i }; for (int p = 0; p < 2; p++) states[p][i] = argv[p + 1][i] - '0'; }
    reqs.state_filter = 5; handler();
    int filled = 0; for (int i = 0; i < 4; i++) filled += out[i].common.owner == 8;
    printf( "count %u filled %d", reply->count, filled );
}
'''
bad = 0
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(code, errors='surrogateescape')
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    for value, a, b, want, what in ((None, '5511', '5511', 'count 2 filled 2', 'nothing changes'),
                                    (None, '5511', '5551', 'count 2 filled 2', 'one more matches: left out'),
                                    (None, '5551', '5511', 'count 2 filled 2', 'one fewer matches: count follows'),
                                    ('0', '5511', '5551', 'ended', 'switch off: the assert, as before')):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_TCP_TABLE_ROOM'}
        if value is not None: env['MADEIRA_TCP_TABLE_ROOM'] = value
        r = subprocess.run([f'{t}/t', a, b], env=env, capture_output=True, text=True, timeout=20)
        got = r.stdout if r.returncode == 0 else 'ended'
        bad += got != want
        print(('PASS' if got == want else 'FAIL') + f': {what}: {got}')
sys.exit(1 if bad else 0)
