/* The network as Windows programs use it, through Wine: Winsock (blocking,
 * select, events, overlapped with a completion port), the adapter, names, and
 * HTTP with WinHTTP. Run by tests/net-test.js --wine.
 *   netwin.exe ip tcp udp closed [MB] [url ...]   (-url: whoever signed it; +url: must be refused) */
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#include <mswsock.h>
#include <windows.h>
#include <iphlpapi.h>
#include <windns.h>
#include <winhttp.h>
#include <stdio.h>
#include <stdlib.h>

static int failed, checks;
#define CHECK(c, ...) do { int ok_ = !!(c), e_ = WSAGetLastError(); checks++; if (!ok_) failed++; printf("%s ", ok_ ? "ok  " : "FAIL"); printf(__VA_ARGS__); if (!ok_) printf("   [line %d, error %d]", __LINE__, e_); printf("\n"); fflush(stdout); } while (0)
static double now(void) { LARGE_INTEGER c, f; QueryPerformanceCounter(&c); QueryPerformanceFrequency(&f); return (double)c.QuadPart / f.QuadPart; }
static const char *ip;
static int tcp, udp, closed;
static struct sockaddr_in at(int port) { struct sockaddr_in a = { AF_INET, htons(port) }; a.sin_addr.s_addr = inet_addr(ip); return a; }
static SOCKET dial(const char *cmd) {
    struct sockaddr_in a = at(tcp);
    SOCKET s = socket(AF_INET, SOCK_STREAM, 0);
    if (connect(s, (void *)&a, sizeof a)) { closesocket(s); return INVALID_SOCKET; }
    send(s, cmd, (int)strlen(cmd), 0);
    send(s, "\n", 1, 0);
    return s;
}

static void basics(void) {
    struct sockaddr_in a = at(tcp), no = at(closed), me;
    int n = sizeof me;
    char b[32];
    SOCKET s = dial("echo");
    CHECK(s != INVALID_SOCKET && send(s, "hello", 5, 0) == 5 && recv(s, b, 5, MSG_WAITALL) == 5 && !memcmp(b, "hello", 5), "connect, send, recv");
    CHECK(!getsockname(s, (void *)&me, &n) && me.sin_port, "getsockname %s:%d", inet_ntoa(me.sin_addr), ntohs(me.sin_port));
    CHECK(!getpeername(s, (void *)&me, &n) && me.sin_port == htons(tcp), "getpeername");
    int ms = 200;
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, (void *)&ms, sizeof ms);
    CHECK(recv(s, b, 5, 0) == SOCKET_ERROR && WSAGetLastError() == WSAETIMEDOUT, "SO_RCVTIMEO: WSAETIMEDOUT");
    shutdown(s, SD_SEND);
    ms = 5000;
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, (void *)&ms, sizeof ms);
    CHECK(recv(s, b, 5, 0) == 0, "the end after shutdown");
    closesocket(s);

    s = socket(AF_INET, SOCK_STREAM, 0);
    u_long on = 1;
    ioctlsocket(s, FIONBIO, &on);
    CHECK(connect(s, (void *)&a, sizeof a) == SOCKET_ERROR && WSAGetLastError() == WSAEWOULDBLOCK, "nonblocking connect: WSAEWOULDBLOCK");
    fd_set w, x;
    FD_ZERO(&w); FD_ZERO(&x); FD_SET(s, &w); FD_SET(s, &x);
    struct timeval tv = { 5, 0 };
    CHECK(select(0, 0, &w, &x, &tv) == 1 && FD_ISSET(s, &w), "select: connected");
    CHECK(recv(s, b, 1, 0) == SOCKET_ERROR && WSAGetLastError() == WSAEWOULDBLOCK, "nothing to read: WSAEWOULDBLOCK");
    closesocket(s);

    s = socket(AF_INET, SOCK_STREAM, 0);
    ioctlsocket(s, FIONBIO, &on);
    connect(s, (void *)&no, sizeof no);
    FD_ZERO(&w); FD_ZERO(&x); FD_SET(s, &w); FD_SET(s, &x);
    CHECK(select(0, 0, &w, &x, &tv) == 1 && FD_ISSET(s, &x), "select: refused");
    int err = 0;
    n = sizeof err;
    getsockopt(s, SOL_SOCKET, SO_ERROR, (void *)&err, &n);
    CHECK(err == WSAECONNREFUSED, "SO_ERROR WSAECONNREFUSED (%d)", err);
    closesocket(s);

    WSAEVENT ev = WSACreateEvent();
    WSANETWORKEVENTS ne = { 0 };
    s = socket(AF_INET, SOCK_STREAM, 0);
    WSAEventSelect(s, ev, FD_CONNECT | FD_READ | FD_CLOSE);
    connect(s, (void *)&a, sizeof a);
    CHECK(WSAWaitForMultipleEvents(1, &ev, FALSE, 5000, FALSE) == WSA_WAIT_EVENT_0 && !WSAEnumNetworkEvents(s, ev, &ne) && ne.lNetworkEvents & FD_CONNECT, "WSAEventSelect: FD_CONNECT");
    send(s, "echo\nabc", 8, 0);
    CHECK(WSAWaitForMultipleEvents(1, &ev, FALSE, 5000, FALSE) == WSA_WAIT_EVENT_0 && !WSAEnumNetworkEvents(s, ev, &ne) && ne.lNetworkEvents & FD_READ && recv(s, b, 8, 0) == 3, "FD_READ");
    closesocket(s);
    WSACloseEvent(ev);
}

static DWORD WINAPI caller(void *arg) { /* connects to our own listener */
    struct sockaddr_in a = { AF_INET, htons((u_short)(ULONG_PTR)arg) };
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    SOCKET s = socket(AF_INET, SOCK_STREAM, 0);
    char b[8] = { 0 };
    int ok = !connect(s, (void *)&a, sizeof a) && send(s, "ping", 4, 0) == 4 && recv(s, b, 4, MSG_WAITALL) == 4 && !strcmp(b, "pong");
    closesocket(s);
    return ok;
}
static void server(void) {
    SOCKET l = socket(AF_INET, SOCK_STREAM, 0), s;
    struct sockaddr_in a = { AF_INET }, who;
    int n = sizeof a;
    char b[128] = { 0 }, buf[128];
    CHECK(!bind(l, (void *)&a, sizeof a) && !listen(l, SOMAXCONN) && !getsockname(l, (void *)&a, &n), "listen on port %d", ntohs(a.sin_port));
    HANDLE t = CreateThread(0, 0, caller, (void *)(ULONG_PTR)ntohs(a.sin_port), 0, 0);
    n = sizeof who;
    s = accept(l, (void *)&who, &n);
    CHECK(s != INVALID_SOCKET && who.sin_addr.s_addr == htonl(INADDR_LOOPBACK) && recv(s, b, 4, 0) == 4 && !strcmp(b, "ping"), "a client over 127.0.0.1");
    send(s, "pong", 4, 0);
    DWORD ok = 0;
    WaitForSingleObject(t, 5000);
    GetExitCodeThread(t, &ok);
    CHECK(ok == 1, "and its answer");
    closesocket(s);
    /* AcceptEx, and the outside calling */
    LPFN_ACCEPTEX accept_ex = 0;
    GUID g = WSAID_ACCEPTEX;
    DWORD got = 0;
    WSAIoctl(l, SIO_GET_EXTENSION_FUNCTION_POINTER, &g, sizeof g, &accept_ex, sizeof accept_ex, &got, 0, 0);
    OVERLAPPED o = { 0 };
    o.hEvent = CreateEventA(0, TRUE, FALSE, 0);
    s = socket(AF_INET, SOCK_STREAM, 0);
    accept_ex(l, s, buf, 0, 32, 32, &got, &o);
    sprintf(b, "call %d", ntohs(a.sin_port));
    SOCKET c = dial(b);
    CHECK(WaitForSingleObject(o.hEvent, 5000) == WAIT_OBJECT_0 && recv(s, b, 5, 0) == 5 && !memcmp(b, "hello", 5), "AcceptEx: a caller from outside");
    closesocket(c); closesocket(s); closesocket(l);
}

/* A download the way launchers do it: several overlapped reads on a completion port. */
static void overlapped(size_t mb) {
    enum { READS = 4, SIZE = 65536 };
    char cmd[32];
    static char buf[READS][SIZE];
    OVERLAPPED o[READS] = { 0 };
    HANDLE port = CreateIoCompletionPort(INVALID_HANDLE_VALUE, 0, 0, 1);
    sprintf(cmd, "source %llu", (unsigned long long)mb << 20);
    SOCKET s = dial(cmd);
    CreateIoCompletionPort((HANDLE)s, port, 1, 0);
    size_t got = 0;
    int out = 0;
    double t0 = now();
    for (int i = 0; i < READS; i++) { WSABUF w = { SIZE, buf[i] }; DWORD f = 0; if (!WSARecv(s, &w, 1, 0, &f, &o[i], 0) || WSAGetLastError() == WSA_IO_PENDING) out++; }
    while (out) {
        DWORD n = 0;
        ULONG_PTR key;
        OVERLAPPED *p = 0;
        if (!GetQueuedCompletionStatus(port, &n, &key, &p, 10000) && !p) break;
        out--;
        got += n;
        if (!n) continue;
        WSABUF w = { SIZE, buf[p - o] };
        DWORD f = 0;
        if (!WSARecv(s, &w, 1, 0, &f, p, 0) || WSAGetLastError() == WSA_IO_PENDING) out++;
    }
    double d = now() - t0;
    CHECK(got == mb << 20, "overlapped download of %u MB: %.0f MB/s", (unsigned)mb, mb / d);
    closesocket(s);
    CloseHandle(port);
    sprintf(cmd, "source %llu", (unsigned long long)mb << 20);
    s = dial(cmd);
    got = 0;
    int k;
    t0 = now();
    while ((k = recv(s, buf[0], SIZE, 0)) > 0) got += k;
    d = now() - t0;
    CHECK(got == mb << 20, "blocking download: %.0f MB/s", mb / d);
    closesocket(s);
}

static void datagrams(void) {
    SOCKET s = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in a = at(udp), from;
    int n = sizeof from;
    char b[2048];
    CHECK(sendto(s, "ping", 4, 0, (void *)&a, sizeof a) == 4 && recvfrom(s, b, sizeof b, 0, (void *)&from, &n) == 4 && from.sin_port == a.sin_port, "UDP there and back");
    int rounds = 0;
    double t0 = now();
    while (now() - t0 < 1) { if (sendto(s, "ping", 4, 0, (void *)&a, sizeof a) != 4 || recvfrom(s, b, sizeof b, 0, 0, 0) != 4) break; rounds++; }
    CHECK(rounds > 50, "UDP round trip %.2f ms", 1000.0 / (rounds ? rounds : 1));
    closesocket(s);
}

static void adapter(void) {
    ULONG size = 65536;
    IP_ADAPTER_ADDRESSES *l = malloc(size);
    int up = 0, gw = 0, dns = 0, v4 = 0;
    ULONG e = GetAdaptersAddresses(AF_UNSPEC, GAA_FLAG_INCLUDE_GATEWAYS, 0, l, &size);
    CHECK(!e, "GetAdaptersAddresses (%lu)", e);
    for (IP_ADAPTER_ADDRESSES *a = e ? 0 : l; a; a = a->Next) {
        char t[64] = "";
        DWORD n = sizeof t;
        printf("     %ls: type %lu, status %d, mtu %lu, mac %02x-%02x-%02x-%02x-%02x-%02x\n", a->FriendlyName, a->IfType, a->OperStatus, a->Mtu, a->PhysicalAddress[0], a->PhysicalAddress[1], a->PhysicalAddress[2], a->PhysicalAddress[3], a->PhysicalAddress[4], a->PhysicalAddress[5]);
        for (IP_ADAPTER_UNICAST_ADDRESS *u = a->FirstUnicastAddress; u; u = u->Next) { n = sizeof t; WSAAddressToStringA(u->Address.lpSockaddr, u->Address.iSockaddrLength, 0, t, &n); printf("       address %s/%d\n", t, u->OnLinkPrefixLength); if (a->IfType == IF_TYPE_ETHERNET_CSMACD && u->Address.lpSockaddr->sa_family == AF_INET) v4++; }
        for (IP_ADAPTER_GATEWAY_ADDRESS *g = a->FirstGatewayAddress; g; g = g->Next) { n = sizeof t; WSAAddressToStringA(g->Address.lpSockaddr, g->Address.iSockaddrLength, 0, t, &n); printf("       gateway %s\n", t); gw++; }
        for (IP_ADAPTER_DNS_SERVER_ADDRESS *d = a->FirstDnsServerAddress; d; d = d->Next) { n = sizeof t; WSAAddressToStringA(d->Address.lpSockaddr, d->Address.iSockaddrLength, 0, t, &n); printf("       DNS %s\n", t); dns++; }
        if (a->IfType == IF_TYPE_ETHERNET_CSMACD && a->OperStatus == IfOperStatusUp) up++;
    }
    CHECK(up == 1 && v4 && gw && dns, "one adapter up, with an address, a gateway and a DNS server");
    IP_ADAPTER_INFO *i = malloc(size = 65536);
    CHECK(!GetAdaptersInfo(i, &size) && strcmp(i->IpAddressList.IpAddress.String, "0.0.0.0"), "GetAdaptersInfo %s, gateway %s", i->IpAddressList.IpAddress.String, i->GatewayList.IpAddress.String);
    FIXED_INFO *f = malloc(size = 65536);
    CHECK(!GetNetworkParams(f, &size) && f->DnsServerList.IpAddress.String[0], "GetNetworkParams: DNS %s, host %s", f->DnsServerList.IpAddress.String, f->HostName);
    MIB_TCPTABLE *t = malloc(size = 65536);
    CHECK(!GetTcpTable(t, &size, TRUE), "GetTcpTable: %lu", t->dwNumEntries);
    char h[256] = "";
    struct hostent *me = 0;
    CHECK(!gethostname(h, sizeof h) && (me = gethostbyname(h)) && me->h_addr_list[0], "our own name %s is %s", h, me ? inet_ntoa(*(struct in_addr *)me->h_addr_list[0]) : "?");
}

enum { TRUSTED, ANYONE, UNTRUSTED }; /* the certificate must be good, may be anyone's, must be refused */
static void http(const WCHAR *url, int who) {
    WCHAR host[256], path[1024];
    URL_COMPONENTS u = { sizeof u };
    u.lpszHostName = host; u.dwHostNameLength = 256; u.lpszUrlPath = path; u.dwUrlPathLength = 1024;
    WinHttpCrackUrl(url, 0, 0, &u);
    double t0 = now();
    HINTERNET s = WinHttpOpen(L"Mozilla/5.0", WINHTTP_ACCESS_TYPE_NO_PROXY, 0, 0, 0), c = WinHttpConnect(s, host, u.nPort, 0);
    HINTERNET r = WinHttpOpenRequest(c, L"GET", path, 0, 0, 0, u.nScheme == INTERNET_SCHEME_HTTPS ? WINHTTP_FLAG_SECURE : 0);
    DWORD flags = SECURITY_FLAG_IGNORE_UNKNOWN_CA | SECURITY_FLAG_IGNORE_CERT_CN_INVALID | SECURITY_FLAG_IGNORE_CERT_DATE_INVALID | SECURITY_FLAG_IGNORE_CERT_WRONG_USAGE;
    if (who == ANYONE) WinHttpSetOption(r, WINHTTP_OPTION_SECURITY_FLAGS, &flags, sizeof flags);
    BOOL ok = WinHttpSendRequest(r, 0, 0, 0, 0, 0, 0);
    DWORD e = ok ? 0 : GetLastError(), code = 0, n = sizeof code, got = 0, k;
    if (ok && !(ok = WinHttpReceiveResponse(r, 0))) e = GetLastError();
    double t1 = now();
    if (ok) WinHttpQueryHeaders(r, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, 0, &code, &n, 0);
    static char b[65536];
    while (ok && WinHttpReadData(r, b, sizeof b, &k) && k) got += k;
    double d = now() - t1;
    if (who == UNTRUSTED) CHECK(!ok && (e == ERROR_WINHTTP_SECURE_FAILURE || e == ERROR_WINHTTP_SECURE_CHANNEL_ERROR), /* (Wine: the second) */
         "WinHTTP %ls, signed by nobody: refused (%lu)", url, e);
    else CHECK(ok && code == 200 && got, "WinHTTP %ls: %lu, %lu bytes, answered in %.0f ms, %.1f MB/s (error %lu)", url, code, got, 1000 * (t1 - t0), got / 1048576.0 / d, e);
    WinHttpCloseHandle(r); WinHttpCloseHandle(c); WinHttpCloseHandle(s);
}

int main(int argc, char **argv) {
    WSADATA w;
    if (argc < 5) return 2;
    ip = argv[1]; tcp = atoi(argv[2]); udp = atoi(argv[3]); closed = atoi(argv[4]);
    CHECK(!WSAStartup(MAKEWORD(2, 2), &w), "WSAStartup");
    basics();
    server();
    datagrams();
    overlapped(argc > 5 ? atoi(argv[5]) : 32);
    adapter();
    for (int i = 6; i < argc; i++) {
        WCHAR url[1024];
        int who = argv[i][0] == '-' ? ANYONE : argv[i][0] == '+' ? UNTRUSTED : TRUSTED; /* (-https://..., +https://...) */
        MultiByteToWideChar(CP_UTF8, 0, argv[i] + !!who, -1, url, 1024);
        http(url, who);
        if (strncmp(argv[i], "https://", 8)) continue;
        char *name = strdup(argv[i] + 8);
        name[strcspn(name, "/:")] = 0;
        DNS_RECORDA *rec = 0;
        DNS_STATUS st = DnsQuery_A(name, DNS_TYPE_NS, DNS_QUERY_STANDARD, 0, (void *)&rec, 0);
        CHECK(!st && rec, "DnsQuery NS %s: %s", name, rec ? rec->Data.NS.pNameHost : "none");
    }
    printf("%d checks, %d failed\n", checks, failed);
    return failed;
}
