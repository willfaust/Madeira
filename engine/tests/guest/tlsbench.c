/* GnuTLS in the guest (guest/build-gnutls.sh), without Wine: that it starts,
 * how fast each cipher is, and a handshake with itself. Linked by
 * tests/build-guest-tests.sh when the sysroot has libgnutls. */
#include <gnutls/gnutls.h>
#include <gnutls/crypto.h>
#include <gnutls/x509.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }

static void cipher(gnutls_cipher_algorithm_t c) {
    static unsigned char key[32], iv[16], buf[16384 + 32], aad[13];
    gnutls_datum_t k = { key, gnutls_cipher_get_key_size(c) };
    gnutls_aead_cipher_hd_t h;
    if (gnutls_aead_cipher_init(&h, c, &k)) { printf("FAIL %s\n", gnutls_cipher_get_name(c)); return; }
    size_t tag = gnutls_cipher_get_tag_size(c), n, bytes = 0;
    double t0 = now(), warm = t0 + 1.5;
    /* (the first second and a half compiles the code) */
    for (int measuring = 0;;) {
        n = sizeof buf;
        gnutls_aead_cipher_encrypt(h, iv, 12, aad, sizeof aad, tag, buf, 16384, buf, &n);
        bytes += 16384;
        double t = now();
        if (!measuring && t > warm) { measuring = 1; bytes = 0; t0 = t; }
        else if (measuring && t > t0 + 1) { printf("     %-20s %6.1f MB/s\n", gnutls_cipher_get_name(c), bytes / 1048576.0 / (t - t0)); break; }
    }
    gnutls_aead_cipher_deinit(h);
}

struct pipe { char b[2][65536]; size_t n[2], r[2]; } p;
struct end { int side; };
static ssize_t push(gnutls_transport_ptr_t t, const void *d, size_t n) { int s = ((struct end *)t)->side; memcpy(p.b[s] + p.n[s], d, n); p.n[s] += n; return n; }
static ssize_t pull(gnutls_transport_ptr_t t, void *d, size_t n) {
    int s = !((struct end *)t)->side;
    if (p.r[s] == p.n[s]) { p.r[s] = p.n[s] = 0; errno = EAGAIN; return -1; }
    if (n > p.n[s] - p.r[s]) n = p.n[s] - p.r[s];
    memcpy(d, p.b[s] + p.r[s], n);
    p.r[s] += n;
    return n;
}
static int ready(gnutls_transport_ptr_t t, unsigned ms) { int s = !((struct end *)t)->side; (void)ms; return p.r[s] < p.n[s]; }

static void handshake(int bits, gnutls_pk_algorithm_t pk, const char *what) {
    gnutls_certificate_credentials_t cc, sc;
    gnutls_x509_privkey_t key;
    gnutls_x509_crt_t crt;
    gnutls_x509_privkey_init(&key);
    gnutls_x509_crt_init(&crt);
    int e = gnutls_x509_privkey_generate(key, pk, bits, 0);
    gnutls_x509_crt_set_version(crt, 3);
    gnutls_x509_crt_set_serial(crt, "\1", 1);
    gnutls_x509_crt_set_dn(crt, "CN=test", 0);
    gnutls_x509_crt_set_issuer_dn(crt, "CN=test", 0);
    gnutls_x509_crt_set_key(crt, key);
    gnutls_x509_crt_set_activation_time(crt, time(0) - 3600);
    gnutls_x509_crt_set_expiration_time(crt, time(0) + 86400);
    if (!e) e = gnutls_x509_crt_sign2(crt, crt, key, GNUTLS_DIG_SHA256, 0);
    gnutls_certificate_allocate_credentials(&cc);
    gnutls_certificate_allocate_credentials(&sc);
    if (!e) e = gnutls_certificate_set_x509_key(sc, &crt, 1, key);
    if (e) { printf("FAIL %s: %s\n", what, gnutls_strerror(e)); return; }
    double best = 1e9;
    for (int i = 0; i < 8; i++) {
        gnutls_session_t c, s;
        struct end ce = { 0 }, se = { 1 };
        memset(&p, 0, sizeof p);
        gnutls_init(&c, GNUTLS_CLIENT | GNUTLS_NONBLOCK);
        gnutls_init(&s, GNUTLS_SERVER | GNUTLS_NONBLOCK);
        gnutls_set_default_priority(c);
        gnutls_set_default_priority(s);
        gnutls_credentials_set(c, GNUTLS_CRD_CERTIFICATE, cc);
        gnutls_credentials_set(s, GNUTLS_CRD_CERTIFICATE, sc);
        gnutls_session_t both[2] = { c, s };
        for (int k = 0; k < 2; k++) {
            gnutls_transport_set_ptr(both[k], k ? &se : &ce);
            gnutls_transport_set_push_function(both[k], push);
            gnutls_transport_set_pull_function(both[k], pull);
            gnutls_transport_set_pull_timeout_function(both[k], ready);
        }
        double t0 = now();
        int a = GNUTLS_E_AGAIN, b = GNUTLS_E_AGAIN;
        for (int k = 0; k < 50 && (a == GNUTLS_E_AGAIN || b == GNUTLS_E_AGAIN); k++) {
            if (a == GNUTLS_E_AGAIN) a = gnutls_handshake(c);
            if (b == GNUTLS_E_AGAIN) b = gnutls_handshake(s);
        }
        double t = now() - t0;
        if (a || b) { printf("FAIL %s: %s, %s\n", what, gnutls_strerror(a), gnutls_strerror(b)); return; }
        if (!i) printf("ok   %s: %s; the first %.0f ms", what, gnutls_session_get_desc(c), 1000 * t);
        if (t < best) best = t;
        gnutls_deinit(c);
        gnutls_deinit(s);
    }
    printf(", then %.0f ms (both sides)\n", 1000 * best);
}

int main(void) {
    int e = gnutls_global_init();
    printf("%s GnuTLS %s: %s\n", e ? "FAIL" : "ok  ", gnutls_check_version(0), gnutls_strerror(e));
    fflush(stdout);
    if (e) return 1;
    handshake(256, GNUTLS_PK_ECDSA, "ECDSA P-256");
    handshake(2048, GNUTLS_PK_RSA, "RSA 2048");
    fflush(stdout);
    cipher(GNUTLS_CIPHER_AES_128_GCM);
    cipher(GNUTLS_CIPHER_AES_256_GCM);
    cipher(GNUTLS_CIPHER_CHACHA20_POLY1305);
    return 0;
}
