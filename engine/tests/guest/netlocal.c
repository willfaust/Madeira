/* The guest's own loopback, which never leaves the kernel (kernel/linux/net.js):
 * TCP and UDP between threads and processes, readiness, and what Linux does at
 * the edges. Prints one line a check; exit status: how many failed. */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/ioctl.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int failed, checks;
#define CHECK(c, ...) do { int ok_ = !!(c); int e_ = errno; checks++; if (!ok_) failed++; printf("%s ", ok_ ? "ok  " : "FAIL"); printf(__VA_ARGS__); if (!ok_) printf("   [line %d, errno %d %s]", __LINE__, e_, strerror(e_)); printf("\n"); fflush(stdout); } while (0)

static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static struct sockaddr_in lo(int port) { struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK) }; return a; }
static int port_of(int fd) { struct sockaddr_in6 a; socklen_t n = sizeof a; getsockname(fd, (void *)&a, &n); return ntohs(a.sin6_port); }
static int listener(int *port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = lo(0);
    if (bind(fd, (void *)&a, sizeof a) || listen(fd, 16)) return -1;
    *port = port_of(fd);
    return fd;
}
static int events(int fd, int want) { struct pollfd p = { fd, want, 0 }; return poll(&p, 1, 0) < 0 ? -1 : p.revents; }
static void pair(int *a, int *b) {
    int port, l = listener(&port);
    struct sockaddr_in to = lo(port);
    *a = socket(AF_INET, SOCK_STREAM, 0);
    if (connect(*a, (void *)&to, sizeof to)) *a = -1;
    *b = accept(l, 0, 0);
    close(l);
}

static void *echo(void *arg) {
    int fd = accept((int)(long)arg, 0, 0);
    char b[4096];
    ssize_t n;
    while ((n = read(fd, b, sizeof b)) > 0) for (ssize_t o = 0; o < n;) o += write(fd, b + o, n - o);
    close(fd);
    return 0;
}

struct flow { int fd; size_t size; unsigned sum; };
static void *pour(void *arg) {
    struct flow *f = arg;
    size_t k = 300000;
    unsigned char *b = malloc(k);
    unsigned x = 1;
    for (size_t o = 0; o < f->size;) {
        size_t n = f->size - o < k ? f->size - o : k;
        for (size_t i = 0; i < n; i += 64) { b[i] = x = x * 1103515245 + 12345; f->sum += b[i]; }
        for (size_t w = 0; w < n;) { ssize_t r = send(f->fd, b + w, n - w, 0); if (r <= 0) { perror("send"); return 0; } w += r; }
        o += n;
    }
    shutdown(f->fd, SHUT_WR);
    free(b);
    return 0;
}

static volatile int usr1;
static void on_usr1(int s) { (void)s; usr1++; }
struct late { int fd; pthread_t t; int ms; int what; };
static void *later(void *arg) {
    struct late *l = arg;
    usleep(l->ms * 1000);
    if (l->what == 0) write(l->fd, "x", 1);
    if (l->what == 1) pthread_kill(l->t, SIGUSR1);
    if (l->what == 2) { static char b[1 << 20]; size_t got = 0; ssize_t n; while ((n = read(l->fd, b, sizeof b)) > 0) got += n; return (void *)got; }
    return 0;
}

static void tcp(void) {
    int port, l = listener(&port), a, b;
    struct sockaddr_in to = lo(port), me;
    socklen_t n = sizeof me;
    char buf[64] = { 0 };
    pthread_t t;
    CHECK(l >= 0 && port, "listen on 127.0.0.1:%d", port);
    CHECK(events(l, POLLIN) == 0, "a listener with nobody isn't readable");
    pthread_create(&t, 0, echo, (void *)(long)l);
    a = socket(AF_INET, SOCK_STREAM, 0);
    CHECK((events(a, POLLIN | POLLOUT) & (POLLOUT | POLLHUP)) == (POLLOUT | POLLHUP), "a new socket polls as closed");
    CHECK(!connect(a, (void *)&to, sizeof to), "connect");
    CHECK(connect(a, (void *)&to, sizeof to) == -1 && errno == EISCONN, "again: EISCONN");
    CHECK(send(a, "hello", 5, 0) == 5 && recv(a, buf, 5, MSG_WAITALL) == 5 && !memcmp(buf, "hello", 5), "echo");
    CHECK(!getpeername(a, (void *)&me, &n) && me.sin_port == htons(port) && me.sin_addr.s_addr == to.sin_addr.s_addr, "getpeername");
    CHECK(!getsockname(a, (void *)&me, &n) && me.sin_port && me.sin_addr.s_addr == to.sin_addr.s_addr, "getsockname 127.0.0.1:%d", ntohs(me.sin_port));
    shutdown(a, SHUT_WR);
    CHECK(recv(a, buf, 5, 0) == 0, "the end after shutdown");
    CHECK((events(a, POLLIN | POLLRDHUP) & (POLLIN | POLLRDHUP | POLLHUP)) == (POLLIN | POLLRDHUP | POLLHUP), "both sides done: POLLHUP");
    pthread_join(t, 0);
    close(a);
    close(l);

    a = socket(AF_INET, SOCK_STREAM, 0);
    CHECK(connect(a, (void *)&to, sizeof to) == -1 && errno == ECONNREFUSED, "nobody listens: ECONNREFUSED");
    close(a);

    pair(&a, &b);
    CHECK(write(a, "abcdef", 6) == 6, "write");
    int q = 0;
    ioctl(b, FIONREAD, &q);
    CHECK(q == 6, "FIONREAD %d", q);
    CHECK(recv(b, buf, 3, MSG_PEEK) == 3 && recv(b, buf + 3, 6, 0) == 6 && !memcmp(buf, "abcabcdef", 9), "MSG_PEEK leaves it");
    CHECK(recv(b, buf, 1, MSG_DONTWAIT) == -1 && errno == EAGAIN, "MSG_DONTWAIT: EAGAIN");
    struct iovec v[2] = { { buf, 2 }, { buf + 32, 10 } };
    struct msghdr m = { .msg_iov = v, .msg_iovlen = 2 };
    write(a, "0123456", 7);
    CHECK(recvmsg(b, &m, 0) == 7 && buf[1] == '1' && buf[36] == '6' && !m.msg_flags, "recvmsg into two buffers");
    struct late w = { a, 0, 50, 0 };
    pthread_create(&t, 0, later, &w);
    double t0 = now();
    CHECK(read(b, buf, 10) == 1 && now() - t0 > 0.03, "a blocking read waits");
    pthread_join(t, 0);
    struct timeval tv = { 0, 80000 };
    setsockopt(b, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    t0 = now();
    CHECK(recv(b, buf, 10, 0) == -1 && errno == EAGAIN && now() - t0 > 0.06 && now() - t0 < 2, "SO_RCVTIMEO: %.0f ms", 1000 * (now() - t0));
    /* a closed end with unread data resets the other */
    write(a, "unread", 6);
    close(b);
    int err = 0; n = sizeof err;
    CHECK(events(a, POLLIN) & POLLERR, "reset: POLLERR");
    CHECK(!getsockopt(a, SOL_SOCKET, SO_ERROR, &err, &n) && err == ECONNRESET, "SO_ERROR is ECONNRESET");
    signal(SIGPIPE, SIG_IGN);
    CHECK(write(a, "x", 1) == -1 && errno == EPIPE, "and then writes get EPIPE");
    close(a);

    /* a signal in the middle of a blocking send: how much went is the result */
    pair(&a, &b);
    struct sigaction sa = { .sa_handler = on_usr1, .sa_flags = SA_RESTART };
    sigaction(SIGUSR1, &sa, 0);
    size_t big = 6 << 20;
    char *mem = calloc(1, big);
    struct late sig = { a, pthread_self(), 100, 1 }, rd = { b, 0, 300, 2 };
    pthread_t t2;
    pthread_create(&t, 0, later, &sig);
    pthread_create(&t2, 0, later, &rd);
    ssize_t first = send(a, mem, big, 0), all = first;
    while (all < (ssize_t)big) { ssize_t k = send(a, mem + all, big - all, 0); if (k <= 0) break; all += k; }
    shutdown(a, SHUT_WR);
    void *got;
    pthread_join(t, 0);
    pthread_join(t2, &got);
    CHECK(usr1 == 1 && first > 0 && first < (ssize_t)big && (size_t)got == big, "a signal cuts a send short at %zd of %zu, nothing sent twice (%zu came)", first, big, (size_t)got);
    free(mem);
    close(a); close(b);
}

static void bulk(size_t mb) {
    int a, b;
    pair(&a, &b);
    struct flow f = { a, mb << 20, 0 };
    pthread_t t;
    static unsigned char buf[1 << 18];
    size_t got = 0;
    unsigned sum = 0;
    ssize_t n;
    double t0 = now();
    pthread_create(&t, 0, pour, &f);
    /* (the sum: every 64th byte of each 300000 that were sent together) */
    while ((n = recv(b, buf, sizeof buf, 0)) > 0) { for (ssize_t i = 0; i < n; i++) if (((got + i) % 300000) % 64 == 0) sum += buf[i]; got += n; }
    double s = now() - t0;
    pthread_join(t, 0);
    CHECK(got == mb << 20 && sum == f.sum, "%zu MB between two threads: %.0f MB/s", mb, mb / s);
    close(a); close(b);
}

static void udp(void) {
    int a = socket(AF_INET, SOCK_DGRAM, 0), b = socket(AF_INET, SOCK_DGRAM, 0), on = 1;
    struct sockaddr_in at = lo(0), from;
    socklen_t n = sizeof from;
    char buf[32], ctl[128];
    CHECK(!bind(b, (void *)&at, sizeof at), "UDP bind");
    at.sin_port = htons(port_of(b));
    CHECK(events(b, POLLIN | POLLOUT) == POLLOUT, "writable, nothing to read");
    CHECK(sendto(a, "one", 3, 0, (void *)&at, sizeof at) == 3 && sendto(a, "three", 5, 0, (void *)&at, sizeof at) == 5, "two datagrams");
    CHECK(events(b, POLLIN) == POLLIN, "readable");
    CHECK(recvfrom(b, buf, sizeof buf, 0, (void *)&from, &n) == 3 && from.sin_port == htons(port_of(a)) && ntohl(from.sin_addr.s_addr) == INADDR_LOOPBACK, "recvfrom says who");
    CHECK(sendto(b, "back", 4, 0, (void *)&from, n) == 4 && recv(a, buf, sizeof buf, 0) == 4, "and back");
    setsockopt(b, IPPROTO_IP, IP_PKTINFO, &on, sizeof on);
    setsockopt(b, IPPROTO_IP, IP_RECVTTL, &on, sizeof on);
    struct iovec v = { buf, 2 };
    struct msghdr m = { .msg_iov = &v, .msg_iovlen = 1, .msg_control = ctl, .msg_controllen = sizeof ctl };
    CHECK(recvmsg(b, &m, 0) == 2 && m.msg_flags == MSG_TRUNC, "cut short: MSG_TRUNC");
    int info = 0, ttl = 0;
    for (struct cmsghdr *c = CMSG_FIRSTHDR(&m); c; c = CMSG_NXTHDR(&m, c)) {
        if (c->cmsg_level == IPPROTO_IP && c->cmsg_type == IP_PKTINFO) info = ((struct in_pktinfo *)CMSG_DATA(c))->ipi_addr.s_addr == at.sin_addr.s_addr;
        if (c->cmsg_level == IPPROTO_IP && c->cmsg_type == IP_TTL) ttl = *(int *)CMSG_DATA(c);
    }
    CHECK(info && ttl == 64, "IP_PKTINFO and the TTL (%d)", ttl);
    connect(a, (void *)&at, sizeof at);
    CHECK(send(a, "", 0, 0) == 0 && recv(b, buf, sizeof buf, 0) == 0, "an empty datagram");
    close(b);
    send(a, "x", 1, 0);
    CHECK(send(a, "x", 1, 0) == -1 && errno == ECONNREFUSED, "a closed port: ECONNREFUSED for a connected socket");
    close(a);
}

static void multi(void) {
    int port, l = listener(&port), ep = epoll_create1(0), fl;
    struct sockaddr_in to = lo(port);
    struct epoll_event e = { EPOLLIN, { .fd = l } }, got[8];
    epoll_ctl(ep, EPOLL_CTL_ADD, l, &e);
    CHECK(epoll_wait(ep, got, 8, 0) == 0, "epoll: nothing yet");
    int a = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
    int r = connect(a, (void *)&to, sizeof to);
    CHECK(!r || errno == EINPROGRESS, "nonblocking connect");
    CHECK(epoll_wait(ep, got, 8, 1000) == 1 && got[0].data.fd == l, "epoll: a connection");
    int b = accept4(l, 0, 0, SOCK_NONBLOCK | SOCK_CLOEXEC);
    fl = fcntl(b, F_GETFL);
    CHECK(b >= 0 && fl & O_NONBLOCK && fcntl(b, F_GETFD) == FD_CLOEXEC, "accept4's flags");
    CHECK(accept(a, 0, 0) == -1 && errno == EINVAL, "accept on a connection: EINVAL");
    e.data.fd = b;
    e.events = EPOLLIN | EPOLLOUT;
    epoll_ctl(ep, EPOLL_CTL_ADD, b, &e);
    CHECK(epoll_wait(ep, got, 8, 0) == 1 && got[0].events == EPOLLOUT, "epoll: writable only");
    static char fill[65536];
    size_t sent = 0;
    ssize_t n;
    while ((n = send(b, fill, sizeof fill, 0)) > 0) sent += n;
    CHECK(n == -1 && errno == EAGAIN && sent > 100000, "full after %zu bytes: EAGAIN", sent);
    CHECK(epoll_wait(ep, got, 8, 0) == 0, "epoll: not writable");
    size_t back = 0;
    while ((n = recv(a, fill, sizeof fill, 0)) > 0) back += n;
    CHECK(back == sent && epoll_wait(ep, got, 8, 0) == 1 && got[0].events == EPOLLOUT, "read all of it: writable again");
    fd_set rs, ws;
    FD_ZERO(&rs); FD_ZERO(&ws); FD_SET(a, &rs); FD_SET(a, &ws);
    struct timeval tv = { 0, 0 };
    CHECK(select(a + 1, &rs, &ws, 0, &tv) == 1 && FD_ISSET(a, &ws) && !FD_ISSET(a, &rs), "select");
    close(a); close(b); close(l); close(ep);
}

static void processes(void) {
    int port, l = listener(&port), sv[2], st;
    socketpair(AF_UNIX, SOCK_STREAM, 0, sv);
    pid_t pid = fork();
    if (!pid) { /* the child takes the listener by SCM_RIGHTS and serves one connection */
        close(l);
        char c, ctl[CMSG_SPACE(sizeof(int))];
        struct iovec v = { &c, 1 };
        struct msghdr m = { .msg_iov = &v, .msg_iovlen = 1, .msg_control = ctl, .msg_controllen = sizeof ctl };
        recvmsg(sv[1], &m, 0);
        int fd = *(int *)CMSG_DATA(CMSG_FIRSTHDR(&m)), s = accept(fd, 0, 0);
        char b[16] = { 0 };
        read(s, b, 4);
        write(s, "pong", 4);
        _exit(strcmp(b, "ping") ? 1 : 0);
    }
    char c = 0, ctl[CMSG_SPACE(sizeof(int))] = { 0 }, b[8] = { 0 };
    struct iovec v = { &c, 1 };
    struct msghdr m = { .msg_iov = &v, .msg_iovlen = 1, .msg_control = ctl, .msg_controllen = sizeof ctl };
    struct cmsghdr *h = CMSG_FIRSTHDR(&m);
    h->cmsg_level = SOL_SOCKET; h->cmsg_type = SCM_RIGHTS; h->cmsg_len = CMSG_LEN(sizeof(int));
    *(int *)CMSG_DATA(h) = l;
    sendmsg(sv[0], &m, 0);
    close(l);
    struct sockaddr_in to = lo(port);
    int a = socket(AF_INET, SOCK_STREAM, 0), d;
    CHECK(!connect(a, (void *)&to, sizeof to), "another process has the listener");
    d = dup(a);
    close(a);
    write(d, "ping", 4);
    CHECK(read(d, b, 4) == 4 && !strcmp(b, "pong"), "and answers, through a dup");
    waitpid(pid, &st, 0);
    CHECK(!st, "the child agrees");
    close(d);
}

static void names(void) {
    int s6 = socket(AF_INET6, SOCK_STREAM, 0), a = socket(AF_INET, SOCK_STREAM, 0), v = -1, off = 0;
    struct sockaddr_in6 any = { .sin6_family = AF_INET6, .sin6_addr = in6addr_loopback }, who;
    socklen_t n = sizeof v;
    CHECK(!getsockopt(s6, IPPROTO_IPV6, IPV6_V6ONLY, &v, &n) && v == 0, "IPV6_V6ONLY is off");
    CHECK(!bind(s6, (void *)&any, sizeof any) && !listen(s6, 4), "listen on ::1");
    int c = socket(AF_INET6, SOCK_STREAM, 0);
    any.sin6_port = htons(port_of(s6));
    CHECK(!connect(c, (void *)&any, sizeof any), "connect to ::1");
    n = sizeof who;
    int s = accept(s6, (void *)&who, &n);
    CHECK(s >= 0 && n == sizeof who && who.sin6_family == AF_INET6 && IN6_IS_ADDR_LOOPBACK(&who.sin6_addr), "from ::1");
    close(s); close(c); close(s6); close(a);
    (void)off;
    int port, l = listener(&port), l2 = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in same = lo(port);
    CHECK(bind(l2, (void *)&same, sizeof same) == -1 && errno == EADDRINUSE, "a port in use: EADDRINUSE");
    close(l); close(l2);
    int one = 1, size = 50000, t = 0;
    l = socket(AF_INET, SOCK_STREAM, 0);
    setsockopt(l, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    setsockopt(l, SOL_SOCKET, SO_RCVBUF, &size, sizeof size);
    n = sizeof t;
    CHECK(!getsockopt(l, IPPROTO_TCP, TCP_NODELAY, &t, &n) && t == 1 && !getsockopt(l, SOL_SOCKET, SO_RCVBUF, &t, &n) && t == 100000, "options read back");
    CHECK(!getsockopt(l, SOL_SOCKET, SO_TYPE, &t, &n) && t == SOCK_STREAM && !getsockopt(l, SOL_SOCKET, SO_PROTOCOL, &t, &n) && t == IPPROTO_TCP, "SO_TYPE, SO_PROTOCOL");
    CHECK(setsockopt(l, SOL_SOCKET, 9999, &t, sizeof t) == -1 && errno == ENOPROTOOPT, "an unknown option: ENOPROTOOPT");
    CHECK(socket(AF_INET, SOCK_RAW, IPPROTO_ICMP) == -1 && errno == EPERM, "raw sockets: EPERM");
    close(l);
    struct addrinfo hint = { .ai_family = AF_INET, .ai_socktype = SOCK_STREAM }, *ai = 0;
    int e = getaddrinfo("localhost", "https", &hint, &ai);
    CHECK(!e && ((struct sockaddr_in *)ai->ai_addr)->sin_port == htons(443) && ((struct sockaddr_in *)ai->ai_addr)->sin_addr.s_addr == htonl(INADDR_LOOPBACK), "getaddrinfo localhost, https");
    if (!e) freeaddrinfo(ai);
}

static void adapters(void) {
    struct ifaddrs *l = 0;
    int eth = 0, lop = 0;
    CHECK(!getifaddrs(&l), "getifaddrs");
    for (struct ifaddrs *i = l; i; i = i->ifa_next) {
        char b[64] = "";
        if (!i->ifa_addr || (i->ifa_addr->sa_family != AF_INET && i->ifa_addr->sa_family != AF_INET6)) continue;
        inet_ntop(i->ifa_addr->sa_family, i->ifa_addr->sa_family == AF_INET ? (void *)&((struct sockaddr_in *)i->ifa_addr)->sin_addr : (void *)&((struct sockaddr_in6 *)i->ifa_addr)->sin6_addr, b, sizeof b);
        if (i->ifa_addr->sa_family == AF_INET) { eth |= !strcmp(i->ifa_name, "eth0"); lop |= !strcmp(i->ifa_name, "lo"); }
        printf("     %s %s flags %x\n", i->ifa_name, b, i->ifa_flags);
    }
    if (l) freeifaddrs(l);
    CHECK(lop, "lo has an IPv4 address (eth0: %s)", eth ? "too" : "no");
    CHECK(if_nametoindex("eth0") == 2, "eth0 is 2");
    char name[IF_NAMESIZE] = "";
    CHECK(if_indextoname(1, name) && !strcmp(name, "lo"), "1 is lo");
    static const char *files[] = { "/etc/resolv.conf", "/proc/net/route", "/proc/net/if_inet6", "/proc/net/ipv6_route", "/proc/net/dev", "/proc/net/arp", "/proc/net/snmp", "/sys/class/net/eth0/carrier" };
    for (int i = 0; i < 8; i++) {
        FILE *f = fopen(files[i], "r");
        char b[512];
        CHECK(f, "%s", files[i]);
        while (f && fgets(b, sizeof b, f)) if (i < 4 || i == 7) printf("     %s", b);
        if (f) fclose(f);
    }
}

int main(int argc, char **argv) {
    tcp();
    udp();
    multi();
    processes();
    names();
    adapters();
    bulk(argc > 1 ? atoi(argv[1]) : 64);
    printf("%d checks, %d failed\n", checks, failed);
    return failed;
}
