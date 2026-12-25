#pragma once
#include <stdint.h>

/* The guest's network, host side: BSD sockets for the AF_INET and AF_INET6
 * sockets of the guest kernel (engine/kernel/linux/net.js, the only
 * requester). Plain C on public API (sockets, kqueue, getaddrinfo, dns_sd,
 * and Network.framework's path monitor for the gateway and for changes), the
 * same for iOS and for the Mac test runner (nethost.c).
 *
 * Everything on the wire is Linux's, little endian: errnos, option numbers
 * and values, address families. An address is always 28 bytes: Linux's
 * sockaddr_in6, or its sockaddr_in with zeros after it. An interface index
 * is the guest's: 1 lo, 2 eth0 (whatever this device's traffic goes through).
 *
 * net_request: one request, answered at once (no call here blocks but a rare
 * NAT64 prefix lookup). Both sides start with 16 bytes:
 *   request   u32 op, u32 sock, u32 a, u32 b, then the op's bytes
 *   response  i32 err (0 or a Linux errno), u32 flags, u32 v0, u32 v1, then bytes
 * It returns the response's length, or a negative errno for a request that
 * makes no sense.
 *
 * Readiness: an op that would block answers NET_F_DRAINED (reads: there is
 * no more for now) or NET_F_FULL (writes) and arms one event for it, which
 * net_wait returns once the socket is ready again. So nothing is reported
 * that the kernel doesn't wait for, and nothing it waits for is missed.
 *
 * net_wait blocks until there are events, or its timeout. It belongs in a
 * thread of its own (in the app: a request the page holds open).
 *   request   u32 session, u32 ack (the last batch's seq, 0 at first), u32 timeout ms
 *   response  u32 seq, u32 n, then n of { u32 sock, u32 events, i32 err, u32 0 }
 * n is 0 after a timeout. A batch that wasn't acknowledged comes again: an
 * answer can get lost on its way to the page. -125 (ECANCELED): another
 * session started (a new page), this one is over. */
int32_t net_request(const uint8_t *req, uint32_t len, uint8_t *resp, uint32_t cap);
int32_t net_wait(const uint8_t *req, uint32_t len, uint8_t *resp, uint32_t cap);

/* The quick way to net_wait while the network is busy, for a page: serves a
 * channel file (kernel/linux/web/chan_file.js) mapped at base until *run is 0. A
 * request over HTTP costs nothing while it waits, but its answer takes a
 * millisecond or more to arrive, each time, which a game would feel; a file has
 * to be looked at again and again. So the file is only looked at for
 * NET_BUSY_MS after net_wait had something to say, and the page does the same
 * (web/net_web.js); in between this thread sleeps. */
void net_events_serve(uint8_t *base, volatile int *run);
#define NET_BUSY_MS 300

/* What the guest sends to this IPv4 address goes to this device's own
 * 127.0.0.1 (the guest's 127.0.0.1 is its own and never gets here). For the
 * tests; NULL, the default: there is no way to it. */
void net_loopback_alias(const char *v4);

enum {
    NET_HELLO = 1,   /* a: session (not 0). Closes all of an earlier session's sockets. v0: NET_VERSION */
    NET_SOCKET,      /* a: family, b: type | protocol << 8. v0: the socket */
    NET_CLOSE,       /* a: 1 with a reset (unread data) */
    NET_BIND,        /* address -> the address it got */
    NET_CONNECT,     /* address -> the local address; EINPROGRESS: NET_EV_OUT when it's decided */
    NET_LISTEN,      /* a: backlog -> the local address */
    NET_ACCEPT,      /* a: at most -> v0 of { u32 sock, u32 0, local address, peer address } */
    NET_RECV,        /* stream; a: at most, b: NET_M_* -> v0 bytes; NET_F_EOF after them; an error after them too */
    NET_RECVMSG,     /* datagrams; a: at most (bytes), b: at most (count) -> v0 of struct net_dgram, data, padded to 4 */
    NET_SEND,        /* stream; b: NET_M_*; bytes -> v0: how many it took */
    NET_SENDTO,      /* a datagram; a: 1 an address comes first */
    NET_SHUTDOWN,    /* a: 0 read, 1 write, 2 both */
    NET_SETOPT,      /* a: level, b: option; its value */
    NET_GETOPT,      /* a: level, b: option -> its value */
    NET_NAME,        /* -> local address, peer address */
    NET_RESULT,      /* a connect's: err is SO_ERROR (EINPROGRESS: not yet) -> local address */
    NET_ARM,         /* a: NET_EV_IN | NET_EV_OUT: events wanted though nothing failed */
    NET_INFO,        /* -> struct net_info, then n6 of struct net_addr6 */
    NET_RESOLVE,     /* sock: the kernel's number for it (0x80000000 and up), a: DNS type; the name. NET_EV_DNS when done */
    NET_RESOLVED,    /* sock: that number -> v0: rcode, v1: records of { u16 type, u16 length, u32 ttl, data padded to 4 } */
};
#define NET_VERSION 1u

enum { NET_F_DRAINED = 1, NET_F_EOF = 2, NET_F_FULL = 4 };
enum { NET_M_OOB = 1 };
/* DNS: a lookup is done (sock: its number, 0x80000000 and up); PATH: another network, or none (sock 0) */
enum { NET_EV_IN = 1, NET_EV_OUT = 4, NET_EV_DNS = 0x100, NET_EV_PATH = 0x200 };

struct net_dgram {
    uint32_t len;        /* the data that follows */
    uint32_t flags;      /* 1: cut short */
    uint32_t ttl, tos;   /* (or hop limit and traffic class) */
    uint32_t ifindex;
    uint8_t dst[16];     /* the address it was sent to (4 bytes or 16) */
    uint8_t from[28];
};

struct net_info {
    uint32_t flags;      /* NET_I_* */
    uint32_t mtu;
    uint8_t v4[4], gw4[4];
    uint32_t prefix4;
    uint32_t n6;
    uint8_t gw6[16];
    uint64_t rx_bytes, tx_bytes, rx_packets, tx_packets;
};
struct net_addr6 { uint8_t addr[16]; uint32_t prefix, scope; };
enum { NET_I_UP = 1, NET_I_V4 = 2, NET_I_V6 = 4, NET_I_WIFI = 8, NET_I_CELLULAR = 16, NET_I_NAT64 = 32 };
