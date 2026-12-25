/* The guest's sockets to the outside, through the host (host/net): run by
 * tests/net-test.js, which has the servers this talks to.
 *   netremote ip tcp udp closed [MB] [name to look up] */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/ip_icmp.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <resolv.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static int failed, checks;
#define CHECK(c, ...) do { int ok_ = !!(c); int e_ = errno; checks++; if (!ok_) failed++; printf("%s ", ok_ ? "ok  " : "FAIL"); printf(__VA_ARGS__); if (!ok_) printf("   [line %d, errno %d %s]", __LINE__, e_, strerror(e_)); printf("\n"); fflush(stdout); } while (0)
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static const char *ip;
static int tcp, udp, closed;
static struct sockaddr_in at(int port) { struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons(port) }; inet_pton(AF_INET, ip, &a.sin_addr); return a; }
static int dial(const char *cmd) { /* the server does what the first line says */
    struct sockaddr_in a = at(tcp);
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (connect(fd, (void *)&a, sizeof a)) { close(fd); return -1; }
    write(fd, cmd, strlen(cmd));
    write(fd, "\n", 1);
    return fd;
}

static size_t echoed;
static void *reader(void *arg) {
    int fd = (int)(long)arg;
    static unsigned char b[100000];
    ssize_t n;
    while ((n = read(fd, b, sizeof b)) > 0) for (ssize_t i = 0; i < n; i++, echoed++) if (b[i] != (unsigned char)(echoed * 7 >> 3)) return (void *)1;
    return 0;
}

static void connecting(void) {
    struct sockaddr_in a = at(tcp), no = at(closed), me;
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0), err = -1;
    socklen_t n = sizeof err;
    int r = connect(fd, (void *)&a, sizeof a);
    CHECK(r == -1 && errno == EINPROGRESS, "nonblocking connect: EINPROGRESS");
    CHECK(connect(fd, (void *)&a, sizeof a) == -1 && (errno == EALREADY || errno == EISCONN), "again: EALREADY");
    struct pollfd p = { fd, POLLOUT, 0 };
    CHECK(poll(&p, 1, 5000) == 1 && p.revents == POLLOUT, "poll: connected");
    CHECK(!getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &n) && !err, "SO_ERROR 0");
    n = sizeof me;
    CHECK(!getpeername(fd, (void *)&me, &n) && me.sin_port == a.sin_port && me.sin_addr.s_addr == a.sin_addr.s_addr, "getpeername");
    CHECK(!getsockname(fd, (void *)&me, &n) && me.sin_port, "getsockname %s:%d", inet_ntoa(me.sin_addr), ntohs(me.sin_port));
    close(fd);
    fd = socket(AF_INET, SOCK_STREAM, 0);
    CHECK(connect(fd, (void *)&no, sizeof no) == -1 && errno == ECONNREFUSED, "a closed port: ECONNREFUSED");
    CHECK(!connect(fd, (void *)&a, sizeof a), "the same socket to an open one");
    close(fd);
    fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
    connect(fd, (void *)&no, sizeof no);
    p.fd = fd;
    CHECK(poll(&p, 1, 5000) == 1 && p.revents & POLLERR, "nonblocking: POLLERR");
    n = sizeof err;
    getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &n);
    CHECK(err == ECONNREFUSED, "SO_ERROR ECONNREFUSED");
    close(fd);
}

static void streams(size_t mb) {
    char b[64], *big = malloc(4 << 20);
    int fd = dial("echo");
    CHECK(fd >= 0 && write(fd, "hello", 5) == 5 && recv(fd, b, 5, MSG_WAITALL) == 5 && !memcmp(b, "hello", 5), "echo");
    CHECK(recv(fd, b, 5, MSG_DONTWAIT) == -1 && errno == EAGAIN, "nothing more: EAGAIN");
    struct pollfd p = { fd, POLLIN, 0 };
    double t0 = now();
    CHECK(poll(&p, 1, 100) == 0 && now() - t0 > 0.08, "poll times out");
    write(fd, "abc", 3);
    CHECK(poll(&p, 1, 5000) == 1 && p.revents == POLLIN && recv(fd, b, 1, MSG_PEEK) == 1 && read(fd, b, 9) == 3, "poll, peek, read");
    shutdown(fd, SHUT_WR);
    CHECK(read(fd, b, 9) == 0, "half closed: the other side ends too");
    close(fd);

    fd = dial("echo");
    pthread_t t;
    size_t n = 12 << 20;
    for (size_t i = 0; i < n; ) { /* 12 MB there and back, at once */
        if (!i) pthread_create(&t, 0, reader, (void *)(long)fd);
        size_t k = n - i < 777777 ? n - i : 777777;
        for (size_t j = 0; j < k; j++) big[j] = (char)((i + j) * 7 >> 3);
        for (size_t w = 0; w < k;) { ssize_t r = write(fd, big + w, k - w); if (r <= 0) break; w += r; }
        i += k;
    }
    shutdown(fd, SHUT_WR);
    void *bad;
    pthread_join(t, &bad);
    CHECK(!bad && echoed == n, "12 MB through an echo, every byte right (%zu)", echoed);
    close(fd);

    static const int sizes[] = { 5, 16384, 65536, 1 << 20 };
    for (int s = 0; s < 4; s++) {
        size_t want = s ? mb << 20 : 100000, got = 0;
        sprintf(b, "source %zu", want);
        fd = dial(b);
        t0 = now();
        ssize_t k;
        while ((k = recv(fd, big, sizes[s], 0)) > 0) got += k;
        double d = now() - t0;
        CHECK(got == want && k == 0, "download %zu KB, %d bytes a read: %.0f MB/s", want >> 10, sizes[s], want / 1048576.0 / d);
        close(fd);
    }
    fd = dial("discard");
    t0 = now();
    size_t sent = 0;
    while (sent < mb << 20) { ssize_t k = send(fd, big, 256 << 10, 0); if (k <= 0) break; sent += k; }
    shutdown(fd, SHUT_WR);
    memset(b, 0, sizeof b);
    read(fd, b, sizeof b);
    double d = now() - t0;
    CHECK(strtoul(b, 0, 10) == sent, "upload %zu MB: %.0f MB/s (it says %s)", mb, mb / d, b);
    close(fd);

    fd = dial("reset");
    CHECK(read(fd, b, 1) == -1 && errno == ECONNRESET, "a reset: ECONNRESET");
    close(fd);
    free(big);
}

static void nonblocking(size_t mb) { /* as Wine does it: epoll, then read until EAGAIN */
    char cmd[32], *b = malloc(1 << 20);
    sprintf(cmd, "source %zu", mb << 20);
    int fd = dial(cmd), ep = epoll_create1(0), waits = 0;
    fcntl(fd, F_SETFL, O_NONBLOCK);
    struct epoll_event e = { EPOLLIN, { .fd = fd } }, g;
    epoll_ctl(ep, EPOLL_CTL_ADD, fd, &e);
    size_t got = 0;
    ssize_t k = -1;
    double t0 = now();
    while (k) {
        if (epoll_wait(ep, &g, 1, 5000) != 1) break;
        waits++;
        while ((k = recv(fd, b, 1 << 20, 0)) > 0) got += k;
    }
    double d = now() - t0;
    CHECK(got == mb << 20 && k == 0, "epoll download %zu MB: %.0f MB/s, %d waits", mb, mb / d, waits);
    close(fd); close(ep);
    free(b);
}

static void incoming(void) { /* the server connects to us */
    int l = socket(AF_INET, SOCK_STREAM, 0), one = 1;
    struct sockaddr_in any = { .sin_family = AF_INET }, who;
    socklen_t n = sizeof who;
    setsockopt(l, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    CHECK(!bind(l, (void *)&any, sizeof any) && !listen(l, 8) && !getsockname(l, (void *)&any, &n), "listen on any address, port %d", ntohs(any.sin_port));
    char cmd[32], b[8] = { 0 };
    sprintf(cmd, "call %d", ntohs(any.sin_port));
    int c = dial(cmd);
    struct pollfd p = { l, POLLIN, 0 };
    CHECK(poll(&p, 1, 5000) == 1 && p.revents == POLLIN, "poll: somebody calls");
    n = sizeof who;
    int s = accept(l, (void *)&who, &n);
    CHECK(s >= 0 && read(s, b, 5) == 5 && !strcmp(b, "hello"), "accepted from %s", inet_ntoa(who.sin_addr));
    /* and the same listener over our own loopback */
    struct sockaddr_in self = { .sin_family = AF_INET, .sin_port = any.sin_port, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    int a = socket(AF_INET, SOCK_STREAM, 0);
    CHECK(!connect(a, (void *)&self, sizeof self) && (s = accept(l, 0, 0)) >= 0 && write(a, "x", 1) == 1 && read(s, b, 1) == 1, "and over 127.0.0.1");
    close(a); close(s); close(c); close(l);
}

static void datagrams(void) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0), on = 1;
    struct sockaddr_in a = at(udp), from;
    socklen_t n = sizeof from;
    static char b[65536], c[65536];
    char ctl[128];
    setsockopt(fd, IPPROTO_IP, IP_PKTINFO, &on, sizeof on);
    CHECK(sendto(fd, "ping", 4, 0, (void *)&a, sizeof a) == 4, "UDP to the server");
    struct pollfd p = { fd, POLLIN, 0 };
    CHECK(poll(&p, 1, 5000) == 1, "poll: an answer");
    struct iovec v = { b, sizeof b };
    struct msghdr m = { .msg_name = &from, .msg_namelen = sizeof from, .msg_iov = &v, .msg_iovlen = 1, .msg_control = ctl, .msg_controllen = sizeof ctl };
    CHECK(recvmsg(fd, &m, 0) == 4 && !memcmp(b, "ping", 4) && from.sin_port == a.sin_port && from.sin_addr.s_addr == a.sin_addr.s_addr, "recvmsg: from the server");
    CHECK(m.msg_controllen >= sizeof(struct cmsghdr) && CMSG_FIRSTHDR(&m)->cmsg_type == IP_PKTINFO, "IP_PKTINFO");
    for (int i = 0; i < 60000; i++) c[i] = i;
    CHECK(sendto(fd, c, 60000, 0, (void *)&a, n) == 60000 && poll(&p, 1, 5000) == 1 && recv(fd, b, sizeof b, 0) == 60000 && !memcmp(b, c, 60000), "60000 bytes in one datagram");
    CHECK(!connect(fd, (void *)&a, sizeof a), "connect");
    int got = 0;
    for (int i = 0; i < 100; i++) send(fd, &i, 4, 0);
    while (got < 100 && poll(&p, 1, 1000) == 1) { int x; if (recv(fd, &x, 4, 0) == 4) got++; }
    CHECK(got > 90, "%d of 100 datagrams came back", got);
    double t0 = now();
    int rounds = 0;
    while (now() - t0 < 1) { send(fd, &rounds, 4, 0); if (poll(&p, 1, 1000) != 1) break; recv(fd, b, 4, 0); rounds++; }
    CHECK(rounds > 100, "UDP round trip %.2f ms", 1000.0 / rounds);
    close(fd);
    fd = socket(AF_INET, SOCK_DGRAM, 0);
    a = at(closed);
    connect(fd, (void *)&a, sizeof a);
    send(fd, "x", 1, 0);
    CHECK(poll(&p, 0, 200) == 0 && recv(fd, b, 1, MSG_DONTWAIT) == -1 && errno == ECONNREFUSED, "nobody there: ECONNREFUSED");
    close(fd);
    /* a ping, as Wine sends one */
    fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP);
    struct { struct icmphdr h; char d[8]; } e = { { .type = ICMP_ECHO, .un.echo = { htons(7), htons(1) } }, "madeira" };
    unsigned sum = 0;
    for (size_t i = 0; i < sizeof e / 2; i++) sum += ((unsigned short *)&e)[i];
    while (sum >> 16) sum = (sum & 0xffff) + (sum >> 16);
    e.h.checksum = ~sum;
    a = at(0);
    p.fd = fd;
    CHECK(sendto(fd, &e, sizeof e, 0, (void *)&a, sizeof a) == sizeof e && poll(&p, 1, 2000) == 1 && recv(fd, b, sizeof b, 0) == sizeof e && b[0] == ICMP_ECHOREPLY && !strcmp(b + 8, "madeira"), "an ICMP echo");
    close(fd);
}

static void lookup(const char *name) {
    struct addrinfo hint = { .ai_socktype = SOCK_STREAM }, *l = 0;
    double t0 = now();
    int e = getaddrinfo(name, "https", &hint, &l), n4 = 0, n6 = 0;
    for (struct addrinfo *a = l; a; a = a->ai_next) { n4 += a->ai_family == AF_INET; n6 += a->ai_family == AF_INET6; }
    CHECK(!e && n4 + n6, "getaddrinfo %s: %d IPv4, %d IPv6 in %.0f ms (%s)", name, n4, n6, 1000 * (now() - t0), e ? gai_strerror(e) : "ok");
    if (l) freeaddrinfo(l);
    t0 = now();
    e = getaddrinfo(name, "https", &hint, &l);
    CHECK(!e, "again: %.1f ms", 1000 * (now() - t0));
    if (!e) freeaddrinfo(l);
    e = getaddrinfo("no-such-name.invalid", 0, &hint, &l);
    CHECK(e == EAI_NONAME, "no-such-name.invalid: %s", gai_strerror(e));
    unsigned char ans[4096];
    ns_msg msg;
    int len = res_query(name, ns_c_in, ns_t_ns, ans, sizeof ans);
    CHECK(len > 12 && !ns_initparse(ans, len, &msg) && ns_msg_count(msg, ns_s_an) > 0, "res_query NS: %d bytes, %d records", len, len > 12 ? ns_msg_count(msg, ns_s_an) : 0);
}

int main(int argc, char **argv) {
    if (argc < 5) return 2;
    ip = argv[1]; tcp = atoi(argv[2]); udp = atoi(argv[3]); closed = atoi(argv[4]);
    size_t mb = argc > 5 ? atoi(argv[5]) : 64;
    connecting();
    streams(mb);
    nonblocking(mb);
    incoming();
    datagrams();
    if (argc > 6) lookup(argv[6]);
    printf("%d checks, %d failed\n", checks, failed);
    return failed;
}
