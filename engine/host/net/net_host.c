/* See net_host.h. */
#define __APPLE_USE_RFC_3542 1
#include "net_host.h"
#include <arpa/inet.h>
#include <dns_sd.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/if_var.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/ip.h>
#include <netinet/tcp.h>
#include <Network/Network.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/ioctl.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <unistd.h>

#define ADDR 28
#define MAX_SOCKS 4096
#define LINUX_AF_INET6 10
#define MAX_LOOKUPS 32

/* --- Linux's numbers ------------------------------------------------------ */

static int lerr(int e) {
    switch (e) {
    case 0: return 0;
    case EAGAIN: return 11;
    case EDEADLK: return 35;
    case ENAMETOOLONG: return 36;
    case ELOOP: return 40;
    case ENOTSOCK: return 88;
    case EDESTADDRREQ: return 89;
    case EMSGSIZE: return 90;
    case EPROTOTYPE: return 91;
    case ENOPROTOOPT: return 92;
    case EPROTONOSUPPORT: return 93;
    case ESOCKTNOSUPPORT: return 94;
    case ENOTSUP: case EOPNOTSUPP: return 95;
    case EPFNOSUPPORT: return 96;
    case EAFNOSUPPORT: return 97;
    case EADDRINUSE: return 98;
    case EADDRNOTAVAIL: return 99;
    case ENETDOWN: return 100;
    case ENETUNREACH: return 101;
    case ENETRESET: return 102;
    case ECONNABORTED: return 103;
    case ECONNRESET: return 104;
    case ENOBUFS: return 105;
    case EISCONN: return 106;
    case ENOTCONN: return 107;
    case ESHUTDOWN: return 108;
    case ETIMEDOUT: return 110;
    case ECONNREFUSED: return 111;
    case EHOSTDOWN: return 112;
    case EHOSTUNREACH: return 113;
    case EALREADY: return 114;
    case EINPROGRESS: return 115;
    default: return e < 35 ? e : 5; /* (1 to 34 are the same but 11; the rest: EIO) */
    }
}

/* --- state ------------------------------------------------------------------ */

struct opt { int level, name; socklen_t len; uint8_t val[16]; };
struct sock {
    int fd;                /* -1: free */
    uint32_t id, gen;
    int fam, type, proto;  /* as the guest asked */
    bool over6;            /* an IPv4 socket carried by an IPv6 one (NAT64) */
    bool listening, connected;
    int backlog;
    struct sockaddr_storage bound; /* what bind was given, with the port it got */
    struct opt opts[12];   /* set so far, for a socket made again */
    int nopts;
};
struct lookup {
    struct lookup *next;
    uint32_t id, session;
    uint16_t type;
    char name[256];
    uint32_t rcode, count, len, cap;
    bool told;
    uint8_t *data;
};

static struct sock socks[MAX_SOCKS];
static struct {
    int kq;
    _Atomic uint32_t session;
    uint32_t v4_alias;     /* network order, 0: none */
    bool force64;          /* (testing: IPv4 always through the prefix) */
    bool have64;           /* nat64 is known for this path */
    uint32_t path64;       /* (looked up in this path generation) */
    uint8_t nat64[12];
    uint32_t hint;         /* where to look for a free slot */

    pthread_mutex_t lock;  /* what follows: other threads' news */
    struct lookup *done;
    int lookups;
    bool path_news;
    _Atomic uint32_t path_gen;
    uint32_t path_flags;
    uint8_t gw4[4], gw6[16];

    pthread_mutex_t waiter; /* held by the thread in net_wait */
    uint32_t seq, nbatch;
    struct { uint32_t sock, events; int32_t err; uint32_t zero; } batch[128];

    pthread_cond_t busy;    /* (with lock) */
    uint64_t busy_until;    /* net_events_serve looks at its file until then */
} g = { .lock = PTHREAD_MUTEX_INITIALIZER, .waiter = PTHREAD_MUTEX_INITIALIZER, .busy = PTHREAD_COND_INITIALIZER, .kq = -1 };

static void ring(void) { /* wakes net_wait */
    struct kevent ev;
    EV_SET(&ev, 1, EVFILT_USER, 0, NOTE_TRIGGER, 0, NULL);
    kevent(g.kq, &ev, 1, NULL, 0, NULL);
}

/* (one shot, looked at when armed: data that came before it isn't missed) */
static void arm(struct sock *s, int filter) {
    struct kevent ev;
    EV_SET(&ev, s->fd, filter, EV_ADD | EV_ENABLE | EV_DISPATCH, 0, 0, (void *)(uintptr_t)s->id);
    kevent(g.kq, &ev, 1, NULL, 0, NULL);
}

static struct sock *find(uint32_t id) {
    struct sock *s = &socks[id % MAX_SOCKS];
    return id && s->id == id && s->fd >= 0 ? s : NULL;
}

static struct sock *slot(int fd, int fam, int type, int proto) {
    for (int n = 0; n < MAX_SOCKS; n++) {
        struct sock *s = &socks[g.hint = (g.hint + 1) % MAX_SOCKS];
        if (s->fd >= 0) continue;
        uint32_t gen = (s->gen + 1) & 0x7ffff;
        if (!gen) gen = 1;
        memset(s, 0, sizeof *s);
        s->gen = gen;
        s->id = gen * MAX_SOCKS + g.hint;
        s->fd = fd; s->fam = fam; s->type = type; s->proto = proto;
        return s;
    }
    return NULL;
}

/* --- addresses ----------------------------------------------------------------- */

static uint32_t primary_index(void);
static uint32_t to_ifindex(uint32_t guest) { return guest == 1 ? if_nametoindex("lo0") : guest == 2 ? primary_index() : guest; }
static uint32_t from_ifindex(uint32_t host) { return !host ? 0 : host == if_nametoindex("lo0") ? 1 : 2; }

/* The guest's address as this socket takes it: its length, 0 if it makes no sense. */
static socklen_t to_host(const struct sock *s, const uint8_t *a, struct sockaddr_storage *out) {
    memset(out, 0, sizeof *out);
    uint16_t fam;
    memcpy(&fam, a, 2);
    if (fam == AF_INET) {
        uint32_t v4;
        memcpy(&v4, a + 4, 4);
        if (g.v4_alias && v4 == g.v4_alias) v4 = htonl(INADDR_LOOPBACK);
        if (s->over6 || s->fam == LINUX_AF_INET6) { /* (an IPv6 socket: through NAT64, or mapped) */
            struct sockaddr_in6 *in6 = (void *)out;
            in6->sin6_len = sizeof *in6;
            in6->sin6_family = AF_INET6;
            memcpy(&in6->sin6_port, a + 2, 2);
            if (v4 != INADDR_ANY) {
                if (s->over6) memcpy(&in6->sin6_addr, g.nat64, 12);
                else in6->sin6_addr.s6_addr[10] = in6->sin6_addr.s6_addr[11] = 0xff;
                memcpy((uint8_t *)&in6->sin6_addr + 12, &v4, 4);
            }
            return sizeof *in6;
        }
        struct sockaddr_in *in = (void *)out;
        in->sin_len = sizeof *in;
        in->sin_family = AF_INET;
        memcpy(&in->sin_port, a + 2, 2);
        in->sin_addr.s_addr = v4;
        return sizeof *in;
    }
    if (fam != LINUX_AF_INET6 || s->fam != LINUX_AF_INET6) return 0;
    struct sockaddr_in6 *in6 = (void *)out;
    in6->sin6_len = sizeof *in6;
    in6->sin6_family = AF_INET6;
    memcpy(&in6->sin6_port, a + 2, 2);
    memcpy(&in6->sin6_flowinfo, a + 4, 4);
    memcpy(&in6->sin6_addr, a + 8, 16);
    if (g.v4_alias && IN6_IS_ADDR_V4MAPPED(&in6->sin6_addr) && !memcmp(a + 20, &g.v4_alias, 4)) memcpy(&in6->sin6_addr.s6_addr[12], (const uint8_t[4]){ 127, 0, 0, 1 }, 4);
    uint32_t scope;
    memcpy(&scope, a + 24, 4);
    if (IN6_IS_ADDR_LINKLOCAL(&in6->sin6_addr) || IN6_IS_ADDR_MC_LINKLOCAL(&in6->sin6_addr)) in6->sin6_scope_id = to_ifindex(scope);
    return sizeof *in6;
}

static void put_v4(uint8_t *out, uint32_t v4, uint16_t port) {
    uint16_t fam = AF_INET;
    if (g.v4_alias && v4 == htonl(INADDR_LOOPBACK)) v4 = g.v4_alias;
    memcpy(out, &fam, 2);
    memcpy(out + 2, &port, 2);
    memcpy(out + 4, &v4, 4);
}
static void from_host(const struct sock *s, const struct sockaddr_storage *a, uint8_t *out) {
    memset(out, 0, ADDR);
    if (a->ss_family == AF_INET) {
        const struct sockaddr_in *in = (const void *)a;
        put_v4(out, in->sin_addr.s_addr, in->sin_port);
        return;
    }
    if (a->ss_family != AF_INET6) return;
    const struct sockaddr_in6 *in6 = (const void *)a;
    if (s->fam == AF_INET) { /* (over NAT64: the address after the prefix; its own address: none) */
        uint32_t v4 = 0;
        if (!memcmp(&in6->sin6_addr, g.nat64, 12)) memcpy(&v4, (const uint8_t *)&in6->sin6_addr + 12, 4);
        put_v4(out, v4, in6->sin6_port);
        return;
    }
    uint16_t fam = LINUX_AF_INET6;
    uint32_t scope = from_ifindex(in6->sin6_scope_id);
    memcpy(out, &fam, 2);
    memcpy(out + 2, &in6->sin6_port, 2);
    memcpy(out + 4, &in6->sin6_flowinfo, 4);
    memcpy(out + 8, &in6->sin6_addr, 16);
    if (g.v4_alias && IN6_IS_ADDR_V4MAPPED(&in6->sin6_addr) && !memcmp(out + 20, (const uint8_t[4]){ 127, 0, 0, 1 }, 4)) memcpy(out + 20, &g.v4_alias, 4);
    memcpy(out + 24, &scope, 4);
}
static void local_name(const struct sock *s, uint8_t *out) {
    struct sockaddr_storage a;
    socklen_t n = sizeof a;
    memset(out, 0, ADDR);
    if (!getsockname(s->fd, (void *)&a, &n)) from_host(s, &a, out);
}
static void peer_name(const struct sock *s, uint8_t *out) {
    struct sockaddr_storage a;
    socklen_t n = sizeof a;
    memset(out, 0, ADDR);
    if (!getpeername(s->fd, (void *)&a, &n)) from_host(s, &a, out);
}

/* --- making sockets -------------------------------------------------------------- */

static void set(int fd, int level, int name, int v) { setsockopt(fd, level, name, &v, sizeof v); }

static void prepare(int fd, int family, int type, int proto) {
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    set(fd, SOL_SOCKET, SO_NOSIGPIPE, 1);
    if (type != SOCK_DGRAM) return;
    /* (Darwin refuses datagrams above 9216 bytes with the default buffer) */
    set(fd, SOL_SOCKET, SO_SNDBUF, 256 << 10);
    set(fd, SOL_SOCKET, SO_RCVBUF, 1 << 20);
    /* what recvmsg may ask for, always: the kernel hands on what was asked */
    if (family == AF_INET6) {
        set(fd, IPPROTO_IPV6, IPV6_RECVPKTINFO, 1);
        set(fd, IPPROTO_IPV6, IPV6_RECVHOPLIMIT, 1);
        set(fd, IPPROTO_IPV6, IPV6_RECVTCLASS, 1);
    } else if (proto != IPPROTO_ICMP) {
        set(fd, IPPROTO_IP, IP_RECVPKTINFO, 1);
        set(fd, IPPROTO_IP, IP_RECVTTL, 1);
        set(fd, IPPROTO_IP, IP_RECVTOS, 1);
    }
}

/* Another socket in s's place: same options, same port. (IPv4 over IPv6, or
 * one iOS took away while the app was in the background.) */
static int replace(struct sock *s, bool over6) {
    int family = over6 || s->fam == LINUX_AF_INET6 ? AF_INET6 : AF_INET;
    int fd = socket(family, s->type, s->proto);
    if (fd < 0) return errno;
    prepare(fd, family, s->type, s->proto);
    if (over6) set(fd, IPPROTO_IPV6, IPV6_V6ONLY, 0);
    for (int i = 0; i < s->nopts; i++) {
        struct opt o = s->opts[i];
        if (over6 && !s->over6 && o.level == IPPROTO_IP) {
            if (o.name == IP_TTL) o.name = IPV6_UNICAST_HOPS;
            else if (o.name == IP_TOS) o.name = IPV6_TCLASS;
            else continue;
            o.level = IPPROTO_IPV6;
        }
        setsockopt(fd, o.level, o.name, o.val, o.len);
    }
    if (s->bound.ss_family) {
        struct sockaddr_storage a = s->bound;
        if (over6 && a.ss_family == AF_INET) {
            struct sockaddr_in6 in6 = { .sin6_len = sizeof in6, .sin6_family = AF_INET6, .sin6_port = ((struct sockaddr_in *)&a)->sin_port };
            memset(&a, 0, sizeof a);
            memcpy(&a, &in6, sizeof in6);
        }
        set(fd, SOL_SOCKET, SO_REUSEADDR, 1);
        close(s->fd); /* (its port first) */
        s->fd = -1;
        if (bind(fd, (void *)&a, a.ss_len)) { int e = errno; s->fd = fd; return e; }
        s->fd = fd;
    } else {
        close(s->fd);
        s->fd = fd;
    }
    s->over6 = over6;
    if (s->listening) listen(s->fd, s->backlog);
    if (s->listening || s->type == SOCK_DGRAM) arm(s, EVFILT_READ); /* (it may have been: events went with the old one) */
    return 0;
}

/* The NAT64 prefix of an IPv6-only network: what the system makes of an IPv4
 * address (App Store apps must work there; many programs know only IPv4). */
static bool find_nat64(void) {
    if (g.force64) return true;
    uint32_t gen = atomic_load(&g.path_gen);
    if (g.path64 == gen + 1) return g.have64;
    g.path64 = gen + 1;
    g.have64 = false;
    struct addrinfo hints = { .ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM, .ai_flags = AI_DEFAULT }, *list = NULL;
    static const uint8_t want[4] = { 192, 0, 0, 170 };
    if (getaddrinfo("192.0.0.170", "80", &hints, &list)) return false;
    for (struct addrinfo *a = list; a; a = a->ai_next) {
        if (a->ai_family != AF_INET6) continue;
        const uint8_t *b = ((struct sockaddr_in6 *)(void *)a->ai_addr)->sin6_addr.s6_addr;
        if (memcmp(b + 12, want, 4)) continue; /* (only the usual /96) */
        memcpy(g.nat64, b, 12);
        g.have64 = true;
        break;
    }
    freeaddrinfo(list);
    return g.have64;
}
/* Did an IPv4 destination fail for want of IPv4 here? Then s goes over IPv6. */
static bool try_nat64(struct sock *s, const uint8_t *addr, int err) {
    if (s->fam != AF_INET || s->over6 || s->proto == IPPROTO_ICMP) return false; /* (a ping would have to be made another kind) */
    if (err != ENETUNREACH && err != EHOSTUNREACH && err != EADDRNOTAVAIL && err != ENETDOWN) return false;
    if (addr[4] >= 224 || addr[4] == 127) return false; /* (multicast, broadcast) */
    return find_nat64() && !replace(s, true);
}

/* --- options ------------------------------------------------------------------------ */

enum { O_INT, O_LINGER, O_MREQ, O_MREQ_SOURCE, O_MREQ6, O_IFINDEX, O_IFADDR, O_INVERT, O_SYNCNT, O_MS, O_BYTE };
static const struct { short llevel, lname; int level, name, kind; } options[] = {
    { 1, 2, SOL_SOCKET, SO_REUSEADDR, O_INT },
    { 1, 5, SOL_SOCKET, SO_DONTROUTE, O_INT },
    { 1, 6, SOL_SOCKET, SO_BROADCAST, O_INT },
    { 1, 9, SOL_SOCKET, SO_KEEPALIVE, O_INT },
    { 1, 10, SOL_SOCKET, SO_OOBINLINE, O_INT },
    { 1, 13, SOL_SOCKET, SO_LINGER_SEC, O_LINGER },
    { 1, 15, SOL_SOCKET, SO_REUSEPORT, O_INT },
    { 0, 1, IPPROTO_IP, IP_TOS, O_INT },
    { 0, 2, IPPROTO_IP, IP_TTL, O_INT },
    { 0, 10, IPPROTO_IP, IP_DONTFRAG, O_INVERT }, /* (IP_MTU_DISCOVER: 0 may fragment) */
    { 0, 32, IPPROTO_IP, IP_MULTICAST_IF, O_IFADDR },
    { 0, 33, IPPROTO_IP, IP_MULTICAST_TTL, O_BYTE },
    { 0, 34, IPPROTO_IP, IP_MULTICAST_LOOP, O_BYTE },
    { 0, 35, IPPROTO_IP, IP_ADD_MEMBERSHIP, O_MREQ },
    { 0, 36, IPPROTO_IP, IP_DROP_MEMBERSHIP, O_MREQ },
    { 0, 37, IPPROTO_IP, IP_UNBLOCK_SOURCE, O_MREQ_SOURCE },
    { 0, 38, IPPROTO_IP, IP_BLOCK_SOURCE, O_MREQ_SOURCE },
    { 0, 39, IPPROTO_IP, IP_ADD_SOURCE_MEMBERSHIP, O_MREQ_SOURCE },
    { 0, 40, IPPROTO_IP, IP_DROP_SOURCE_MEMBERSHIP, O_MREQ_SOURCE },
    { 41, 16, IPPROTO_IPV6, IPV6_UNICAST_HOPS, O_INT },
    { 41, 17, IPPROTO_IPV6, IPV6_MULTICAST_IF, O_IFINDEX },
    { 41, 18, IPPROTO_IPV6, IPV6_MULTICAST_HOPS, O_INT },
    { 41, 19, IPPROTO_IPV6, IPV6_MULTICAST_LOOP, O_INT },
    { 41, 20, IPPROTO_IPV6, IPV6_JOIN_GROUP, O_MREQ6 },
    { 41, 21, IPPROTO_IPV6, IPV6_LEAVE_GROUP, O_MREQ6 },
    { 41, 23, IPPROTO_IPV6, IPV6_DONTFRAG, O_INVERT },
    { 41, 26, IPPROTO_IPV6, IPV6_V6ONLY, O_INT },
    { 41, 67, IPPROTO_IPV6, IPV6_TCLASS, O_INT },
    { 6, 1, IPPROTO_TCP, TCP_NODELAY, O_INT },
    { 6, 2, IPPROTO_TCP, TCP_MAXSEG, O_INT },
    { 6, 3, IPPROTO_TCP, TCP_NOPUSH, O_INT },
    { 6, 4, IPPROTO_TCP, TCP_KEEPALIVE, O_INT },
    { 6, 5, IPPROTO_TCP, TCP_KEEPINTVL, O_INT },
    { 6, 6, IPPROTO_TCP, TCP_KEEPCNT, O_INT },
    { 6, 7, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, O_SYNCNT },
    { 6, 18, IPPROTO_TCP, TCP_RXT_CONNDROPTIME, O_MS },
};

static void keep(struct sock *s, int level, int name, const void *v, socklen_t n) {
    int i;
    for (i = 0; i < s->nopts; i++) if (s->opts[i].level == level && s->opts[i].name == name) break;
    if (i == (int)(sizeof s->opts / sizeof *s->opts) || n > sizeof s->opts[0].val) return;
    if (i == s->nopts) s->nopts++;
    s->opts[i].level = level; s->opts[i].name = name; s->opts[i].len = n;
    memcpy(s->opts[i].val, v, n);
}

static int set_option(struct sock *s, uint32_t llevel, uint32_t lname, const uint8_t *v, uint32_t n) {
    for (size_t i = 0; i < sizeof options / sizeof *options; i++) {
        if ((uint32_t)options[i].llevel != llevel || (uint32_t)options[i].lname != lname) continue;
        int level = options[i].level, name = options[i].name, kind = options[i].kind, x = 0;
        uint8_t buf[24];
        socklen_t len = sizeof x;
        if (n >= 4) memcpy(&x, v, 4);
        else if (n) x = v[0];
        memset(buf, 0, sizeof buf);
        switch (kind) {
        case O_LINGER: { /* (only a reset on close: closing never waits here) */
            struct linger l = { 0, 0 };
            if (n < 8) return EINVAL;
            memcpy(&l.l_onoff, v, 4);
            memcpy(&l.l_linger, v + 4, 4);
            if (l.l_linger) l.l_onoff = 0;
            memcpy(buf, &l, len = sizeof l);
            break;
        }
        case O_MREQ: case O_IFADDR: { /* (ip_mreq, in_addr or ip_mreqn) */
            struct ip_mreqn m = { { 0 }, { 0 }, 0 };
            if (n >= 8) memcpy(&m, v, n < 12 ? 8 : 12);
            else if (kind == O_IFADDR && n >= 4) memcpy(&m.imr_address, v, 4);
            else return EINVAL;
            if (kind == O_IFADDR && ntohl(m.imr_address.s_addr) < 0x1000000) { m.imr_ifindex = (int)ntohl(m.imr_address.s_addr); m.imr_address.s_addr = 0; } /* (0.0.0.x: Windows' index x) */
            m.imr_ifindex = (int)to_ifindex((uint32_t)m.imr_ifindex);
            memcpy(buf, &m, len = sizeof m);
            break;
        }
        case O_MREQ_SOURCE: { /* struct ip_mreq_source: Linux has the interface before the source */
            if (n < 12) return EINVAL;
            struct ip_mreq_source m;
            memcpy(&m.imr_multiaddr, v, 4);
            memcpy(&m.imr_interface, v + 4, 4);
            memcpy(&m.imr_sourceaddr, v + 8, 4);
            memcpy(buf, &m, len = sizeof m);
            break;
        }
        case O_MREQ6: {
            struct ipv6_mreq m;
            if (n < 20) return EINVAL;
            memcpy(&m, v, 20);
            m.ipv6mr_interface = to_ifindex(m.ipv6mr_interface);
            memcpy(buf, &m, len = sizeof m);
            break;
        }
        case O_IFINDEX: x = (int)to_ifindex((uint32_t)x); memcpy(buf, &x, 4); break;
        case O_INVERT: x = x != 0 && x != 1; memcpy(buf, &x, 4); break; /* (1, WANT: as the path needs) */
        case O_SYNCNT: x = (2 << (x < 1 ? 1 : x > 6 ? 6 : x)) - 1; memcpy(buf, &x, 4); break; /* (retries, doubling from 1 s) */
        case O_MS: x = (x + 999) / 1000; memcpy(buf, &x, 4); break;
        case O_BYTE: buf[0] = (uint8_t)x; len = 1; break;
        default: memcpy(buf, &x, 4);
        }
        if (s->over6 && level == IPPROTO_IP) return 0;
        if (setsockopt(s->fd, level, name, buf, len)) return errno;
        if (kind != O_MREQ && kind != O_MREQ_SOURCE && kind != O_MREQ6) keep(s, level, name, buf, len);
        /* (on Linux SO_REUSEADDR lets datagram sockets share a port outright) */
        if (level == SOL_SOCKET && name == SO_REUSEADDR && s->type == SOCK_DGRAM) {
            setsockopt(s->fd, level, SO_REUSEPORT, buf, len);
            keep(s, level, SO_REUSEPORT, buf, len);
        }
        return 0;
    }
    return ENOPROTOOPT;
}

static int tcp_state(int darwin) { /* TCPS_* -> Linux's TCP_* */
    static const uint8_t map[] = { 7, 10, 2, 3, 1, 8, 4, 11, 9, 5, 6 };
    return darwin >= 0 && darwin < 11 ? map[darwin] : 7;
}

static int get_option(struct sock *s, uint32_t llevel, uint32_t lname, uint8_t *out, uint32_t cap, uint32_t *len) {
    if (llevel == 6 && lname == 11) { /* TCP_INFO */
        struct tcp_connection_info c;
        socklen_t n = sizeof c;
        if (cap < 104) return EINVAL;
        if (getsockopt(s->fd, IPPROTO_TCP, TCP_CONNECTION_INFO, &c, &n)) return errno;
        memset(out, 0, 104);
        out[0] = (uint8_t)tcp_state(c.tcpi_state);
        uint32_t w[] = { c.tcpi_rto * 1000, 0, c.tcpi_maxseg, c.tcpi_maxseg };
        memcpy(out + 8, w, sizeof w);
        uint32_t rtt[] = { c.tcpi_srtt * 1000, c.tcpi_rttvar * 1000, c.tcpi_snd_ssthresh, c.tcpi_maxseg ? c.tcpi_snd_cwnd / c.tcpi_maxseg : 0 };
        memcpy(out + 68, rtt, sizeof rtt);
        *len = 104;
        return 0;
    }
    for (size_t i = 0; i < sizeof options / sizeof *options; i++) {
        if ((uint32_t)options[i].llevel != llevel || (uint32_t)options[i].lname != lname) continue;
        int x = 0;
        socklen_t n = sizeof x;
        if (options[i].kind != O_INT && options[i].kind != O_BYTE) return ENOPROTOOPT; /* (the kernel knows what was set) */
        if (getsockopt(s->fd, options[i].level, options[i].name, &x, &n)) return errno;
        if (n == 1) x = *(uint8_t *)&x;
        if (options[i].level == SOL_SOCKET && options[i].name != SO_LINGER_SEC) x = x != 0;
        memcpy(out, &x, 4);
        *len = 4;
        return 0;
    }
    return ENOPROTOOPT;
}

/* --- the network this device is on -------------------------------------------------- */

static bool local_for(int family, struct sockaddr_storage *out) { /* (connecting a datagram socket sends nothing) */
    int fd = socket(family, SOCK_DGRAM, 0);
    if (fd < 0) return false;
    struct sockaddr_storage a = { 0 };
    if (family == AF_INET) {
        struct sockaddr_in *in = (void *)&a;
        in->sin_len = sizeof *in; in->sin_family = AF_INET; in->sin_port = htons(53);
        inet_pton(AF_INET, "8.8.8.8", &in->sin_addr);
    } else {
        struct sockaddr_in6 *in = (void *)&a;
        in->sin6_len = sizeof *in; in->sin6_family = AF_INET6; in->sin6_port = htons(53);
        inet_pton(AF_INET6, "2001:4860:4860::8888", &in->sin6_addr);
    }
    socklen_t n = sizeof *out;
    bool ok = !connect(fd, (void *)&a, a.ss_len) && !getsockname(fd, (void *)out, &n);
    close(fd);
    return ok;
}
static uint32_t prefix_of(const uint8_t *mask, int n) {
    uint32_t p = 0;
    for (int i = 0; i < n; i++) p += (uint32_t)__builtin_popcount(mask[i]);
    return p;
}

static uint32_t primary; /* (as of the last NET_INFO) */
static uint32_t network_info(uint8_t *out, uint32_t cap) {
    struct net_info ni;
    memset(&ni, 0, sizeof ni);
    ni.mtu = 1500;
    struct sockaddr_storage l4, l6;
    bool v4 = !g.force64 && local_for(AF_INET, &l4), v6 = local_for(AF_INET6, &l6);
    struct ifaddrs *list = NULL;
    char name[IFNAMSIZ] = "";
    uint32_t len = sizeof ni;
    getifaddrs(&list);
    /* the interface that has the address traffic leaves from */
    for (struct ifaddrs *i = list; i; i = i->ifa_next) {
        if (!i->ifa_addr) continue;
        if (v4 && i->ifa_addr->sa_family == AF_INET && ((struct sockaddr_in *)(void *)i->ifa_addr)->sin_addr.s_addr == ((struct sockaddr_in *)&l4)->sin_addr.s_addr) {
            strlcpy(name, i->ifa_name, sizeof name);
            memcpy(ni.v4, &((struct sockaddr_in *)&l4)->sin_addr, 4);
            ni.prefix4 = i->ifa_netmask ? prefix_of((uint8_t *)&((struct sockaddr_in *)(void *)i->ifa_netmask)->sin_addr, 4) : 24;
            ni.flags |= NET_I_V4 | NET_I_UP;
            break;
        }
    }
    if (v6 && !name[0])
        for (struct ifaddrs *i = list; i; i = i->ifa_next)
            if (i->ifa_addr && i->ifa_addr->sa_family == AF_INET6 && !memcmp(&((struct sockaddr_in6 *)(void *)i->ifa_addr)->sin6_addr, &((struct sockaddr_in6 *)&l6)->sin6_addr, 16)) {
                strlcpy(name, i->ifa_name, sizeof name);
                break;
            }
    if (v6) ni.flags |= NET_I_V6 | NET_I_UP;
    primary = name[0] ? if_nametoindex(name) : 0;
    for (struct ifaddrs *i = list; i; i = i->ifa_next) {
        if (!i->ifa_addr || strcmp(i->ifa_name, name)) continue;
        if (i->ifa_addr->sa_family == AF_LINK && i->ifa_data) {
            const struct if_data *d = i->ifa_data;
            if (d->ifi_mtu) ni.mtu = d->ifi_mtu;
            ni.rx_bytes = d->ifi_ibytes; ni.tx_bytes = d->ifi_obytes;
            ni.rx_packets = d->ifi_ipackets; ni.tx_packets = d->ifi_opackets;
        }
        if (i->ifa_addr->sa_family == AF_INET6 && len + sizeof(struct net_addr6) <= cap && ni.n6 < 16) {
            const struct sockaddr_in6 *in6 = (void *)i->ifa_addr;
            struct net_addr6 a;
            memcpy(a.addr, &in6->sin6_addr, 16);
            if (IN6_IS_ADDR_LINKLOCAL(&in6->sin6_addr)) a.addr[2] = a.addr[3] = 0; /* (KAME puts the index there) */
            a.prefix = i->ifa_netmask ? prefix_of((uint8_t *)&((struct sockaddr_in6 *)(void *)i->ifa_netmask)->sin6_addr, 16) : 64;
            a.scope = IN6_IS_ADDR_LINKLOCAL(&in6->sin6_addr) ? 2 : 0;
            memcpy(out + len, &a, sizeof a);
            len += sizeof a;
            ni.n6++;
        }
    }
    if (list) freeifaddrs(list);
    if (!(ni.flags & NET_I_V4) && v6 && find_nat64()) {
        /* IPv4 through NAT64: the address 464XLAT gives a host (RFC 7335) */
        static const uint8_t host[4] = { 192, 0, 0, 2 }, gate[4] = { 192, 0, 0, 1 };
        memcpy(ni.v4, host, 4);
        memcpy(ni.gw4, gate, 4);
        ni.prefix4 = 29;
        ni.flags |= NET_I_NAT64;
    }
    pthread_mutex_lock(&g.lock);
    ni.flags |= g.path_flags;
    if (ni.flags & NET_I_V4) memcpy(ni.gw4, g.gw4, 4);
    memcpy(ni.gw6, g.gw6, 16);
    pthread_mutex_unlock(&g.lock);
    memcpy(out, &ni, sizeof ni);
    return len;
}
static uint32_t primary_index(void) {
    if (!primary) {
        uint8_t tmp[sizeof(struct net_info) + 16 * sizeof(struct net_addr6)];
        network_info(tmp, sizeof tmp);
    }
    return primary;
}

/* The gateways, and word of every change of network. */
static void watch_path(void) {
    static bool started;
    if (started) return;
    started = true;
    nw_path_monitor_t m = nw_path_monitor_create();
    nw_path_monitor_set_queue(m, dispatch_queue_create("guest-net-path", DISPATCH_QUEUE_SERIAL));
    nw_path_monitor_set_update_handler(m, ^(nw_path_t path) {
        __block struct in_addr gw4 = { 0 };
        __block struct in6_addr gw6 = IN6ADDR_ANY_INIT;
        __block bool has4 = false, has6 = false;
        nw_path_enumerate_gateways(path, ^bool(nw_endpoint_t e) {
            const struct sockaddr *a = nw_endpoint_get_type(e) == nw_endpoint_type_address ? nw_endpoint_get_address(e) : NULL;
            if (a && a->sa_family == AF_INET && !has4) { gw4 = ((const struct sockaddr_in *)(const void *)a)->sin_addr; has4 = true; }
            if (a && a->sa_family == AF_INET6 && !has6) {
                gw6 = ((const struct sockaddr_in6 *)(const void *)a)->sin6_addr;
                if (IN6_IS_ADDR_LINKLOCAL(&gw6)) gw6.s6_addr[2] = gw6.s6_addr[3] = 0; /* (KAME puts the index there) */
                has6 = true;
            }
            return true;
        });
        uint32_t flags = (nw_path_uses_interface_type(path, nw_interface_type_wifi) ? NET_I_WIFI : 0) |
            (nw_path_uses_interface_type(path, nw_interface_type_cellular) ? NET_I_CELLULAR : 0);
        pthread_mutex_lock(&g.lock);
        memcpy(g.gw4, &gw4, 4);
        memcpy(g.gw6, &gw6, 16);
        g.path_flags = flags;
        g.path_news = true;
        atomic_fetch_add(&g.path_gen, 1);
        pthread_mutex_unlock(&g.lock);
        ring();
    });
    nw_path_monitor_start(m);
}

/* --- names ------------------------------------------------------------------------------ */

static void add_record(struct lookup *q, uint16_t type, uint32_t ttl, const void *data, uint16_t n) {
    uint32_t need = 8 + ((n + 3u) & ~3u);
    if (q->len + need > 60000 || q->count == 256) return;
    if (q->len + need > q->cap) {
        uint8_t *p = realloc(q->data, q->cap = (q->len + need) * 2);
        if (!p) return;
        q->data = p;
    }
    uint8_t *r = q->data + q->len;
    memset(r, 0, need);
    memcpy(r, &type, 2);
    memcpy(r + 2, &n, 2);
    memcpy(r + 4, &ttl, 4);
    memcpy(r + 8, data, n);
    q->len += need;
    q->count++;
}

struct query { struct lookup *q; bool more, over; DNSServiceErrorType err; };
static void DNSSD_API query_reply(DNSServiceRef ref, DNSServiceFlags flags, uint32_t ifi, DNSServiceErrorType err, const char *name,
                                  uint16_t type, uint16_t class_, uint16_t n, const void *data, uint32_t ttl, void *context) {
    (void)ref; (void)ifi; (void)name; (void)class_;
    struct query *c = context;
    if (err) c->err = err;
    else if (flags & kDNSServiceFlagsAdd) add_record(c->q, type, ttl, data, n);
    /* (a CNAME comes first, alone: what was asked for follows) */
    c->over = !(flags & kDNSServiceFlagsMoreComing) && (err || type == c->q->type);
}

/* A and AAAA with getaddrinfo (type 0: both), what else with dns_sd. */
static void *lookup_thread(void *arg) {
    struct lookup *q = arg;
    if (!q->type) {
        struct addrinfo hints = { .ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM }, *list = NULL;
        int e = getaddrinfo(q->name, NULL, &hints, &list);
        q->rcode = !e ? 0 : e == EAI_NONAME || e == EAI_NODATA ? 3 : 2;
        for (struct addrinfo *a = list; a; a = a->ai_next) {
            if (a->ai_family == AF_INET) add_record(q, 1, 60, &((struct sockaddr_in *)(void *)a->ai_addr)->sin_addr, 4);
            if (a->ai_family == AF_INET6) {
                const struct sockaddr_in6 *in6 = (void *)a->ai_addr;
                if (!IN6_IS_ADDR_LINKLOCAL(&in6->sin6_addr)) add_record(q, 28, 60, &in6->sin6_addr, 16); /* (a DNS answer has no scope) */
            }
        }
        if (list) freeaddrinfo(list);
    } else {
        struct query c = { .q = q };
        DNSServiceRef ref = NULL;
        DNSServiceErrorType e = DNSServiceQueryRecord(&ref, kDNSServiceFlagsReturnIntermediates | kDNSServiceFlagsTimeout, 0, q->name, q->type, kDNSServiceClass_IN, query_reply, &c);
        for (int i = 0; !e && !c.over && i < 16; i++) {
            struct pollfd p = { .fd = DNSServiceRefSockFD(ref), .events = POLLIN };
            if (poll(&p, 1, 500) > 0) e = DNSServiceProcessResult(ref);
        }
        if (ref) DNSServiceRefDeallocate(ref);
        if (e || !c.over || (c.err && c.err != kDNSServiceErr_NoSuchRecord && c.err != kDNSServiceErr_NoSuchName)) q->rcode = 2;
        else if (c.err == kDNSServiceErr_NoSuchName) q->rcode = 3;
    }
    pthread_mutex_lock(&g.lock);
    g.lookups--;
    q->next = g.done;
    g.done = q;
    pthread_mutex_unlock(&g.lock);
    ring();
    return NULL;
}
static int start_lookup(uint32_t id, uint16_t type, const uint8_t *name, uint32_t n) {
    if (!n || n > 255) return EINVAL;
    struct lookup *q = calloc(1, sizeof *q);
    if (!q) return ENOMEM;
    q->id = id;
    q->type = type == 1 || type == 28 ? 0 : type;
    q->session = atomic_load(&g.session);
    memcpy(q->name, name, n);
    pthread_mutex_lock(&g.lock);
    bool room = g.lookups < MAX_LOOKUPS;
    if (room) g.lookups++;
    pthread_mutex_unlock(&g.lock);
    pthread_attr_t at;
    pthread_t th;
    pthread_attr_init(&at);
    pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
    int e = room ? pthread_create(&th, &at, lookup_thread, q) : EAGAIN;
    pthread_attr_destroy(&at);
    if (!e) return 0;
    if (room) { pthread_mutex_lock(&g.lock); g.lookups--; pthread_mutex_unlock(&g.lock); }
    free(q);
    return e;
}
static struct lookup *take_lookup(uint32_t id) {
    pthread_mutex_lock(&g.lock);
    struct lookup **p = &g.done, *q;
    while ((q = *p) && q->id != id) p = &q->next;
    if (q) *p = q->next;
    pthread_mutex_unlock(&g.lock);
    return q;
}

/* --- data ----------------------------------------------------------------------------------- */

static bool again(int e) { return e == EAGAIN || e == EWOULDBLOCK; }

/* One datagram into r, if there is one: its record's length, 0 with errno. */
static uint32_t recv_dgram(struct sock *s, uint8_t *r, uint32_t cap) {
    struct net_dgram d;
    struct sockaddr_storage from;
    union { struct cmsghdr h; uint8_t b[256]; } ctl;
    struct iovec v = { r + sizeof d, cap - sizeof d };
    struct msghdr m = { .msg_name = &from, .msg_namelen = sizeof from, .msg_iov = &v, .msg_iovlen = 1, .msg_control = &ctl, .msg_controllen = sizeof ctl };
    ssize_t n;
    memset(&from, 0, sizeof from);
    while ((n = recvmsg(s->fd, &m, 0)) < 0 && errno == EINTR) {}
    if (n < 0) return 0;
    memset(&d, 0, sizeof d);
    d.flags = m.msg_flags & MSG_TRUNC ? 1 : 0;
    d.ttl = 64;
    for (struct cmsghdr *c = CMSG_FIRSTHDR(&m); c; c = CMSG_NXTHDR(&m, c)) {
        const void *p = CMSG_DATA(c);
        int x;
        if (c->cmsg_level == IPPROTO_IP) {
            if (c->cmsg_type == IP_PKTINFO) {
                const struct in_pktinfo *i = p;
                d.ifindex = from_ifindex(i->ipi_ifindex);
                memcpy(d.dst, &i->ipi_addr, 4);
            } else if (c->cmsg_type == IP_RECVTTL) d.ttl = *(const uint8_t *)p;
            else if (c->cmsg_type == IP_RECVTOS) d.tos = *(const uint8_t *)p;
        } else if (c->cmsg_level == IPPROTO_IPV6) {
            if (c->cmsg_type == IPV6_PKTINFO) {
                const struct in6_pktinfo *i = p;
                d.ifindex = from_ifindex(i->ipi6_ifindex);
                if (s->fam == AF_INET) memcpy(d.dst, (const uint8_t[4]){ 192, 0, 0, 2 }, 4);
                else memcpy(d.dst, &i->ipi6_addr, 16);
            } else if (c->cmsg_type == IPV6_HOPLIMIT) { memcpy(&x, p, 4); d.ttl = (uint32_t)x; }
            else if (c->cmsg_type == IPV6_TCLASS) { memcpy(&x, p, 4); d.tos = (uint32_t)x; }
        }
    }
    if (s->proto == IPPROTO_ICMP && s->fam == AF_INET && n >= 20) { /* (Darwin's comes with its IP header, Linux's doesn't) */
        uint8_t *ip = r + sizeof d;
        uint32_t h = (ip[0] & 15u) * 4;
        if (h <= n) {
            d.tos = ip[1];
            d.ttl = ip[8];
            memcpy(d.dst, ip + 16, 4);
            n -= h;
            memmove(ip, ip + h, (size_t)n);
        }
    }
    from_host(s, &from, d.from);
    d.len = (uint32_t)n;
    memcpy(r, &d, sizeof d);
    return (uint32_t)(sizeof d + ((n + 3) & ~3));
}

static struct sockaddr_storage last_peer; /* (scratch) */

int32_t net_request(const uint8_t *req, uint32_t len, uint8_t *resp, uint32_t cap) {
    if (len < 16 || cap < 4096) return -22;
    uint32_t h[4], out[4] = { 0, 0, 0, 0 }, n = 0;
    memcpy(h, req, 16);
    const uint8_t *p = req + 16;
    uint8_t *r = resp + 16;
    uint32_t op = h[0], a = h[2], b = h[3];
    int err = 0;
    len -= 16;
    cap -= 16;

    if (op == NET_HELLO) {
        if (g.kq < 0) {
            struct rlimit rl; /* (an iOS app starts with 256 files) */
            if (!getrlimit(RLIMIT_NOFILE, &rl) && rl.rlim_cur < 4096) {
                rl.rlim_cur = rl.rlim_max < 4096 ? rl.rlim_max : 4096;
                setrlimit(RLIMIT_NOFILE, &rl);
            }
            for (int i = 0; i < MAX_SOCKS; i++) socks[i].fd = -1;
            g.kq = kqueue();
            struct kevent ev;
            EV_SET(&ev, 1, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, NULL);
            kevent(g.kq, &ev, 1, NULL, 0, NULL);
            const char *f = getenv("NET_FORCE_NAT64"); /* (testing: a prefix, ::ffff:0:0 for plain IPv4 behind it) */
            struct in6_addr pre;
            if (f && inet_pton(AF_INET6, f, &pre) == 1) { memcpy(g.nat64, &pre, 12); g.force64 = true; }
        }
        for (int i = 0; i < MAX_SOCKS; i++) if (socks[i].fd >= 0) { close(socks[i].fd); socks[i].fd = -1; }
        atomic_store(&g.session, a);
        ring();
        watch_path();
        out[2] = NET_VERSION;
        goto done;
    }
    if (g.kq < 0) return -22;

    if (op == NET_SOCKET) {
        int type = b & 0xff, proto = (int)(b >> 8), family = a == LINUX_AF_INET6 ? AF_INET6 : AF_INET;
        int fd = socket(family, type, proto);
        if (fd < 0) { err = errno; goto done; }
        prepare(fd, family, type, proto);
        struct sock *s = slot(fd, a == LINUX_AF_INET6 ? LINUX_AF_INET6 : AF_INET, type, proto);
        if (!s) { close(fd); err = ENFILE; goto done; }
        if (g.force64 && s->fam == AF_INET && proto != IPPROTO_ICMP) replace(s, true);
        out[2] = s->id;
        goto done;
    }
    if (op == NET_INFO) { n = network_info(r, cap); goto done; }
    if (op == NET_RESOLVE) { err = start_lookup(h[1], (uint16_t)a, p, len); goto done; }
    if (op == NET_RESOLVED) {
        struct lookup *q = take_lookup(h[1]);
        if (!q) { err = ENOENT; goto done; }
        out[2] = q->rcode;
        out[3] = q->count;
        if (q->len <= cap) { n = q->len; if (n) memcpy(r, q->data, n); } else { out[2] = 2; out[3] = 0; }
        free(q->data);
        free(q);
        goto done;
    }

    struct sock *s = find(h[1]);
    if (!s) { err = EBADF; goto done; }
    struct sockaddr_storage addr;
    socklen_t alen;
    switch (op) {
    case NET_CLOSE:
        if (a) { struct linger l = { 1, 0 }; setsockopt(s->fd, SOL_SOCKET, SO_LINGER_SEC, &l, sizeof l); }
        close(s->fd); /* (its events go with it) */
        s->fd = -1;
        break;
    case NET_BIND:
        if (len < ADDR || !(alen = to_host(s, p, &addr))) { err = EINVAL; break; }
        /* (over NAT64 the guest's own address isn't one of this device's) */
        if (s->over6) ((struct sockaddr_in6 *)&addr)->sin6_addr = in6addr_any;
        else if (addr.ss_family == AF_INET && !memcmp(p + 4, (const uint8_t[4]){ 192, 0, 0, 2 }, 4)) ((struct sockaddr_in *)&addr)->sin_addr.s_addr = INADDR_ANY;
        if (bind(s->fd, (void *)&addr, alen)) { err = errno; break; }
        alen = sizeof s->bound;
        getsockname(s->fd, (void *)&s->bound, &alen);
        local_name(s, r);
        n = ADDR;
        break;
    case NET_CONNECT:
        for (;;) {
            if (len < ADDR || !(alen = to_host(s, p, &addr))) { err = EINVAL; break; }
            err = connect(s->fd, (void *)&addr, alen) ? errno : 0;
            if (err == EINTR) err = EINPROGRESS;
            if (!err || err == EINPROGRESS || !try_nat64(s, p, err)) break;
        }
        if (err == EINPROGRESS) arm(s, EVFILT_WRITE);
        s->connected = !err;
        local_name(s, r);
        n = ADDR;
        break;
    case NET_LISTEN:
        if (listen(s->fd, s->backlog = (int)a)) { err = errno; break; }
        s->listening = true;
        if (!s->bound.ss_family) { alen = sizeof s->bound; getsockname(s->fd, (void *)&s->bound, &alen); }
        arm(s, EVFILT_READ);
        local_name(s, r);
        n = ADDR;
        break;
    case NET_ACCEPT:
        for (int tries = 0; out[2] < a && n + 8 + 2 * ADDR <= cap;) {
            alen = sizeof last_peer;
            int fd = accept(s->fd, (void *)&last_peer, &alen);
            if (fd < 0) {
                if (errno == EINTR || errno == ECONNABORTED) { if (++tries < 64) continue; }
                else if (!again(errno)) {
                    /* (iOS may take a listening socket from an app in the background) */
                    int e = errno;
                    if (e != EMFILE && e != ENFILE && !tries++ && !replace(s, s->over6)) continue;
                    if (!out[2]) err = e;
                }
                out[1] |= NET_F_DRAINED;
                arm(s, EVFILT_READ);
                break;
            }
            prepare(fd, last_peer.ss_family, s->type, s->proto);
            struct sock *c = slot(fd, s->fam, s->type, s->proto);
            if (!c) { close(fd); err = out[2] ? 0 : ENFILE; break; }
            c->over6 = s->over6;
            c->connected = true;
            memcpy(r + n, &c->id, 4);
            memset(r + n + 4, 0, 4);
            local_name(c, r + n + 8);
            from_host(c, &last_peer, r + n + 8 + ADDR);
            n += 8 + 2 * ADDR;
            out[2]++;
        }
        break;
    case NET_RECV:
        if (a > cap) a = cap;
        while (n < a) {
            ssize_t k = recv(s->fd, r + n, a - n, b & NET_M_OOB ? MSG_OOB : 0);
            if (k > 0) { n += (uint32_t)k; if (b & NET_M_OOB) break; continue; }
            if (k < 0 && errno == EINTR) continue;
            if (k < 0 && b & NET_M_OOB) { if (!n) err = errno; }
            else if (k == 0) out[1] |= NET_F_EOF;
            else if (again(errno)) { out[1] |= NET_F_DRAINED; arm(s, EVFILT_READ); }
            else err = errno == ENOTCONN && s->connected ? ECONNRESET : errno; /* (one iOS took away) */
            break;
        }
        out[2] = n;
        break;
    case NET_RECVMSG:
        if (a > cap) a = cap;
        /* (65535 bytes of room for each: which size comes next isn't known) */
        for (int tries = 0; out[2] < b && (n == 0 || n + sizeof(struct net_dgram) + 65536 <= a);) {
            uint32_t k = recv_dgram(s, r + n, cap - n);
            if (!k) {
                if (again(errno)) { out[1] |= NET_F_DRAINED; arm(s, EVFILT_READ); }
                else if (errno == ENOTCONN && !s->connected && !tries++ && !replace(s, s->over6)) continue;
                else err = errno;
                break;
            }
            n += k;
            out[2]++;
        }
        break;
    case NET_SEND: {
        uint32_t k = 0;
        while (k < len) {
            ssize_t w = send(s->fd, p + k, len - k, b & NET_M_OOB ? MSG_OOB : 0);
            if (w >= 0) { k += (uint32_t)w; continue; }
            if (errno == EINTR) continue;
            if (again(errno) || errno == ENOBUFS) { out[1] |= NET_F_FULL; arm(s, EVFILT_WRITE); }
            else if (!k) err = errno == ENOTCONN && s->connected ? ECONNRESET : errno;
            break;
        }
        out[2] = k;
        break;
    }
    case NET_SENDTO:
        for (;;) {
            alen = 0;
            if (a & 1) { if (len < ADDR || !(alen = to_host(s, p, &addr))) { err = EINVAL; break; } }
            uint32_t skip = a & 1 ? ADDR : 0;
            err = sendto(s->fd, p + skip, len - skip, 0, alen ? (void *)&addr : NULL, alen) < 0 ? errno : 0;
            if (err == EINTR) continue;
            if (err && alen && try_nat64(s, p, err)) continue;
            if (err == ENOBUFS) err = 0; /* (the interface's queue is full: a lost datagram, as on Linux) */
            if (again(err)) { out[1] |= NET_F_FULL; arm(s, EVFILT_WRITE); }
            break;
        }
        break;
    case NET_SHUTDOWN:
        if (shutdown(s->fd, a == 0 ? SHUT_RD : a == 1 ? SHUT_WR : SHUT_RDWR)) err = errno;
        break;
    case NET_SETOPT: err = set_option(s, a, b, p, len); break;
    case NET_GETOPT: err = get_option(s, a, b, r, cap, &n); break;
    case NET_NAME: local_name(s, r); peer_name(s, r + ADDR); n = 2 * ADDR; break;
    case NET_RESULT: {
        int e = 0;
        alen = sizeof e;
        getsockopt(s->fd, SOL_SOCKET, SO_ERROR, &e, &alen);
        if (!e) { /* connected, or not decided yet */
            alen = sizeof last_peer;
            if (getpeername(s->fd, (void *)&last_peer, &alen)) {
                struct pollfd w = { .fd = s->fd, .events = POLLOUT };
                if (poll(&w, 1, 0) <= 0) { e = EINPROGRESS; arm(s, EVFILT_WRITE); }
                else e = ECONNREFUSED;
            } else s->connected = true;
        }
        err = e;
        local_name(s, r);
        n = ADDR;
        break;
    }
    case NET_ARM:
        if (a & NET_EV_IN) arm(s, EVFILT_READ);
        if (a & NET_EV_OUT) arm(s, EVFILT_WRITE);
        break;
    default: return -22;
    }
done:
    out[0] = (uint32_t)lerr(err);
    memcpy(resp, out, 16);
    return (int32_t)(16 + n);
}

/* --- waiting ------------------------------------------------------------------------------------ */

static void event(uint32_t sock, uint32_t events) {
    for (uint32_t i = 0; i < g.nbatch; i++) if (g.batch[i].sock == sock && sock) { g.batch[i].events |= events; return; }
    g.batch[g.nbatch].sock = sock;
    g.batch[g.nbatch].events = events;
    g.batch[g.nbatch].err = 0;
    g.batch[g.nbatch++].zero = 0;
}

int32_t net_wait(const uint8_t *req, uint32_t len, uint8_t *resp, uint32_t cap) {
    uint32_t h[3];
    if (len < 12 || cap < 8 + sizeof g.batch || g.kq < 0) return -22;
    memcpy(h, req, 12);
    int32_t ret = -125;
    pthread_mutex_lock(&g.waiter);
    struct timespec ts = { h[2] / 1000, (long)(h[2] % 1000) * 1000000 };
    if (atomic_load(&g.session) != h[0]) goto out;
    if (!g.nbatch || g.seq == h[1]) { /* (else: the last answer never came, it goes again) */
        g.nbatch = 0;
        static uint32_t dns_session;
        for (;;) {
            struct kevent ev[64];
            int k = kevent(g.kq, NULL, 0, ev, 64, &ts);
            for (int i = 0; i < k; i++) {
                if (ev[i].filter == EVFILT_READ) event((uint32_t)(uintptr_t)ev[i].udata, NET_EV_IN);
                else if (ev[i].filter == EVFILT_WRITE) event((uint32_t)(uintptr_t)ev[i].udata, NET_EV_OUT);
            }
            dns_session = atomic_load(&g.session);
            pthread_mutex_lock(&g.lock);
            for (struct lookup **p = &g.done, *q; (q = *p);) {
                if (q->session != dns_session) { *p = q->next; free(q->data); free(q); continue; } /* (a page that's gone asked) */
                if (!q->told && g.nbatch < 120) { event(q->id, NET_EV_DNS); q->told = true; }
                p = &q->next;
            }
            if (g.path_news) { g.path_news = false; event(0, NET_EV_PATH); }
            pthread_mutex_unlock(&g.lock);
            if (dns_session != h[0]) { g.seq++; goto out; } /* (what it holds is the new session's: sent again to it) */
            if (g.nbatch || k == 0) break;
        }
        if (g.nbatch) g.seq++;
    }
    if (g.nbatch) {
        pthread_mutex_lock(&g.lock);
        g.busy_until = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + NET_BUSY_MS * 1000000ull;
        pthread_cond_signal(&g.busy);
        pthread_mutex_unlock(&g.lock);
    }
    memcpy(resp, &g.seq, 4);
    memcpy(resp + 4, &g.nbatch, 4);
    memcpy(resp + 8, g.batch, g.nbatch * sizeof g.batch[0]);
    ret = (int32_t)(8 + g.nbatch * sizeof g.batch[0]);
out:
    pthread_mutex_unlock(&g.waiter);
    return ret;
}

void net_events_serve(uint8_t *base, volatile int *run) {
    volatile uint32_t *req_seq = (volatile uint32_t *)(void *)(base + 64), *req_len = (volatile uint32_t *)(void *)(base + 68);
    volatile uint32_t *resp_seq = (volatile uint32_t *)(void *)(base + 128);
    volatile int32_t *resp_len = (volatile int32_t *)(void *)(base + 132);
    uint32_t last = __atomic_load_n(req_seq, __ATOMIC_ACQUIRE);
    while (__atomic_load_n(run, __ATOMIC_RELAXED)) {
        uint32_t s = __atomic_load_n(req_seq, __ATOMIC_ACQUIRE);
        if (s != last) {
            *resp_len = net_wait(base + 4096, *req_len, base + 4096 + (32u << 20), 32u << 20);
            __atomic_store_n(resp_seq, last = s, __ATOMIC_RELEASE);
            continue;
        }
        pthread_mutex_lock(&g.lock);
        bool idle = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) > g.busy_until;
        if (idle) {
            struct timespec second = { 1, 0 };
            pthread_cond_timedwait_relative_np(&g.busy, &g.lock, &second);
        }
        pthread_mutex_unlock(&g.lock);
        if (!idle) usleep(50);
    }
}

void net_loopback_alias(const char *v4) {
    struct in_addr a = { 0 };
    if (v4) inet_pton(AF_INET, v4, &a);
    g.v4_alias = a.s_addr;
}
