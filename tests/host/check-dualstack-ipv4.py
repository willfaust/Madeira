#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_DUALSTACK_IPV4: an IPv4 option the host refuses on an IPv6 socket is set as its IPv6 option.

Runs host_setsockopt and host_getsockopt of wine/dlls/ntdll/unix/socket.c, cut out of the source, on two made-up
sockets (1 = IPv4, 2 = IPv6) that refuse as macOS does: EINVAL for every IPPROTO_IP option on the IPv6 one.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
text = (root / 'wine/dlls/ntdll/unix/socket.c').read_text(errors='surrogateescape')
part = text[text.index('static int dualstack_ipv6_option('):text.index('static NTSTATUS do_getsockopt(')]
assert 'host_setsockopt( fd, level' in text and text.count('host_getsockopt( fd,') == 2, 'the callers use them'
code = '''
#include <errno.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#ifndef IP_DONTFRAG
#define IP_DONTFRAG 900
#endif
static int v6[4096], v4[4096]; /* the options as the host holds them; -1 = never set */
static int apple_name( int fd, struct sockaddr *a, socklen_t *l ) { a->sa_family = fd == 2 ? AF_INET6 : AF_INET; return 0; }
static int bad( int fd, int level, int option ) { if ((level == IPPROTO_IP && fd == 2) || option == 999) { errno = EINVAL; return 1; } return 0; }
static int apple_set( int fd, int level, int option, const void *v, socklen_t l )
{ int n = 0; if (bad( fd, level, option )) return -1; memcpy( &n, v, l > 4 ? 4 : l ); (level == IPPROTO_IP ? v4 : v6)[option] = n; return 0; }
static int apple_get( int fd, int level, int option, void *v, socklen_t *l )
{ if (bad( fd, level, option )) return -1; memcpy( v, &(level == IPPROTO_IP ? v4 : v6)[option], 4 ); *l = 4; return 0; }
#define setsockopt apple_set
#define getsockopt apple_get
#define getsockname apple_name
''' + part + '''
int main(void)
{
    int v = 255, r, got = 0; unsigned char b = 7; socklen_t l = 4;
    memset( v6, 0xff, sizeof(v6) );
    r = host_getsockopt( 2, IPPROTO_IP, IP_TTL, &got, &l ); printf( "unset %d %d", r, got );
    r = host_setsockopt( 2, IPPROTO_IP, IP_TTL, &v, sizeof(v) ); printf( " ttl %d %d", r, v6[IPV6_UNICAST_HOPS] );
    r = host_setsockopt( 2, IPPROTO_IP, IP_MULTICAST_TTL, &b, 1 ); printf( " mttl %d %d", r, v6[IPV6_MULTICAST_HOPS] );
    v = 1; r = host_setsockopt( 2, IPPROTO_IP, IP_DONTFRAG, &v, sizeof(v) ); printf( " df %d %d", r, v6[IPV6_DONTFRAG] );
    v = 0; r = host_setsockopt( 2, IPPROTO_IP, IP_MULTICAST_LOOP, &v, sizeof(v) ); printf( " loop %d %d", r, v6[IPV6_MULTICAST_LOOP] );
    got = 0; l = 4; r = host_getsockopt( 2, IPPROTO_IP, IP_TTL, &got, &l ); printf( " get %d %d", r, got );
    r = host_setsockopt( 2, IPPROTO_IP, 999, &v, sizeof(v) ); printf( " other %d %d", r, errno == EINVAL );
    v = 9; r = host_setsockopt( 1, IPPROTO_IP, IP_TTL, &v, sizeof(v) ); printf( " v4 %d %d", r, v4[IP_TTL] );
    return 0;
}
'''
bad = 0
with tempfile.TemporaryDirectory() as t:
    Path(t, 't.c').write_text(code)
    subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-o', f'{t}/t', f'{t}/t.c'], check=True)
    on = 'unset 0 64 ttl 0 255 mttl 0 7 df 0 1 loop 0 0 get 0 255 other -1 1 v4 0 9'
    off = 'unset -1 0 ttl -1 -1 mttl -1 -1 df -1 -1 loop -1 -1 get -1 0 other -1 1 v4 0 9'
    for value, want in ((None, on), ('1', on), ('0', off)):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_DUALSTACK_IPV4'}
        if value is not None: env['MADEIRA_DUALSTACK_IPV4'] = value
        r = subprocess.run([f'{t}/t'], env=env, capture_output=True, text=True, timeout=20)
        ok = r.stdout == want and ('[dualstack-ipv4]' in r.stderr) == (want == on)
        bad += not ok
        print(('PASS' if ok else 'FAIL') + f': switch {value}: {r.stdout}')
sys.exit(1 if bad else 0)
