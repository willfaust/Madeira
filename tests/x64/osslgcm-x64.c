/* osslgcm-x64: AEAD round trips through OpenSSL 1.1.1i, the TLS library both
 * Steam clients embed, at TLS record sizes and buffer misalignments.
 *
 * 64-bit Steam receives the whole reply to its server-list request and never
 * treats it as a response. AES-GCM authenticates the CIPHERTEXT, so a bad
 * decryption still passes the tag check and hands the HTTP parser garbage.
 * This runs OpenSSL's own x86_64 assembly under FEX, once per CPU-capability
 * mask OpenSSL can pick a path from (AVX stitched GCM, AES-NI + PCLMUL, SSSE3
 * vpaes, plain integer AES), and prints one digest per case. Built natively on
 * the Mac against any OpenSSL, the same source gives the expected digests:
 * the cipher output is defined by the algorithm, not the implementation.
 *
 * Build (x64): OpenSSL 1.1.1i configured `mingw64 no-shared` with llvm-mingw,
 *   x86_64-w64-mingw32-clang -O1 -I<ossl>/include osslgcm-x64.c <ossl>/libcrypto.a -lws2_32 -o osslgcm-x64.exe
 * Build (reference): clang -O1 -I<brew openssl>/include osslgcm-x64.c -L<brew openssl>/lib -lcrypto
 * Output: osslgcm-result.txt in the current directory, plus a per-mask summary on stdout. */
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <openssl/evp.h>
#include <openssl/opensslv.h>

#if defined(_WIN32) && defined(__x86_64__)
extern unsigned int OPENSSL_ia32cap_P[4];
#define HAVE_IA32CAP 1
#endif

static const size_t sizes[] = { 1, 16, 63, 64, 95, 96, 97, 255, 287, 288, 289, 511, 1024, 4095, 4096, 8140, 8157, 16383, 16384 };
static const size_t offsets[] = { 0, 1, 5, 8, 13 };

static uint64_t fnv( const unsigned char *p, size_t n )
{
    uint64_t h = 1469598103934665603ull;
    while (n--) { h ^= *p++; h *= 1099511628211ull; }
    return h;
}

static unsigned char buf[16384 + 64], ctbuf[16384 + 64];

/* Encrypt the pattern at buf+off (in place or into ctbuf+off), then decrypt
 * that ciphertext in place, as TLS does. Returns a digest of ciphertext + tag. */
static uint64_t run_case( FILE *out, const char *mask, const EVP_CIPHER *c, const char *cname,
                          size_t n, size_t off, int inplace, unsigned *bad )
{
    unsigned char key[32], iv[12], aad[5], tag[16];
    unsigned char *pt = buf + off, *dst = inplace ? pt : ctbuf + off;
    EVP_CIPHER_CTX *x = EVP_CIPHER_CTX_new();
    int len, ok, ptok = 1;
    uint64_t h;
    size_t i;

    for (i = 0; i < sizeof(key); i++) key[i] = (unsigned char)(i * 7 + 1);
    for (i = 0; i < sizeof(iv); i++) iv[i] = (unsigned char)(i * 13 + 5);
    aad[0] = 0x17; aad[1] = 0x03; aad[2] = 0x03; aad[3] = (unsigned char)(n >> 8); aad[4] = (unsigned char)n;
    for (i = 0; i < n; i++) pt[i] = (unsigned char)(i * 31 + 7);

    EVP_EncryptInit_ex( x, c, NULL, NULL, NULL );
    EVP_CIPHER_CTX_ctrl( x, EVP_CTRL_AEAD_SET_IVLEN, 12, NULL );
    EVP_EncryptInit_ex( x, NULL, NULL, key, iv );
    EVP_EncryptUpdate( x, NULL, &len, aad, 5 );
    EVP_EncryptUpdate( x, dst, &len, pt, (int)n );
    EVP_EncryptFinal_ex( x, dst + len, &len );
    EVP_CIPHER_CTX_ctrl( x, EVP_CTRL_AEAD_GET_TAG, 16, tag );
    h = fnv( dst, n ) ^ (fnv( tag, 16 ) * 3);

    EVP_CIPHER_CTX_reset( x );
    EVP_DecryptInit_ex( x, c, NULL, NULL, NULL );
    EVP_CIPHER_CTX_ctrl( x, EVP_CTRL_AEAD_SET_IVLEN, 12, NULL );
    EVP_DecryptInit_ex( x, NULL, NULL, key, iv );
    EVP_DecryptUpdate( x, NULL, &len, aad, 5 );
    EVP_DecryptUpdate( x, dst, &len, dst, (int)n );
    EVP_CIPHER_CTX_ctrl( x, EVP_CTRL_AEAD_SET_TAG, 16, tag );
    ok = EVP_DecryptFinal_ex( x, dst + len, &len ) > 0;
    EVP_CIPHER_CTX_free( x );
    for (i = 0; i < n; i++) if (dst[i] != (unsigned char)(i * 31 + 7)) { ptok = 0; break; }
    if (!ok || !ptok) (*bad)++;

    fprintf( out, "%s %s n=%zu off=%zu %s ct=%016llx dec=%s pt=%s\n", mask, cname, n, off,
             inplace ? "inplace" : "copy", (unsigned long long)h, ok ? "OK" : "TAGFAIL",
             ptok ? "OK" : (i < n ? "BAD" : "OK") );
    if (!ptok) fprintf( out, "  first bad byte at %zu\n", i );
    return h;
}

static void run_mask( FILE *out, const char *mask )
{
    struct { const EVP_CIPHER *(*fn)(void); const char *name; } ciphers[] = {
        { EVP_aes_128_gcm, "aes128gcm" }, { EVP_aes_256_gcm, "aes256gcm" }, { EVP_chacha20_poly1305, "chacha20poly1305" },
    };
    unsigned bad = 0, cases = 0;
    uint64_t all = 0;
    size_t ci, si, oi;
    int inplace;

    for (ci = 0; ci < sizeof(ciphers) / sizeof(ciphers[0]); ci++)
        for (si = 0; si < sizeof(sizes) / sizeof(sizes[0]); si++)
            for (oi = 0; oi < sizeof(offsets) / sizeof(offsets[0]); oi++)
                for (inplace = 0; inplace < 2; inplace++)
                {
                    all = all * 1099511628211ull ^ run_case( out, mask, ciphers[ci].fn(), ciphers[ci].name,
                                                            sizes[si], offsets[oi], inplace, &bad );
                    cases++;
                }
    printf( "[osslgcm] mask=%s cases=%u roundtrip-failures=%u all-ciphertext-digest=%016llx\n",
            mask, cases, bad, (unsigned long long)all );
    fprintf( out, "SUMMARY mask=%s cases=%u roundtrip-failures=%u all-ciphertext-digest=%016llx\n",
             mask, cases, bad, (unsigned long long)all );
    fflush( stdout );
}

int main( void )
{
    FILE *out = fopen( "osslgcm-result.txt", "w" );
    if (!out) out = stdout;

#ifdef HAVE_IA32CAP
    {
        unsigned int saved[4];
        EVP_CIPHER_CTX_free( EVP_CIPHER_CTX_new() );   /* runs OPENSSL_cpuid_setup */
        memcpy( saved, OPENSSL_ia32cap_P, sizeof(saved) );
        printf( "[osslgcm] OpenSSL %s ia32cap=%08x %08x %08x %08x\n", OPENSSL_VERSION_TEXT,
                saved[0], saved[1], saved[2], saved[3] );
        fprintf( out, "ia32cap=%08x %08x %08x %08x\n", saved[0], saved[1], saved[2], saved[3] );

        run_mask( out, "full" );
        /* [1] = CPUID.1:ECX: bit 28 AVX; [2] = CPUID.7:EBX: bit 5 AVX2, bits 16+ AVX-512 */
        OPENSSL_ia32cap_P[1] = saved[1] & ~(1u << 28);
        OPENSSL_ia32cap_P[2] = saved[2] & ~((1u << 5) | 0xffff0000u);
        run_mask( out, "noavx" );
        /* bit 25 AES-NI, bit 1 PCLMULQDQ: vpaes (SSSE3) + table GHASH */
        OPENSSL_ia32cap_P[1] &= ~((1u << 25) | (1u << 1));
        run_mask( out, "noaesni" );
        /* bit 9 SSSE3: integer AES (aes-x86_64) */
        OPENSSL_ia32cap_P[1] &= ~(1u << 9);
        run_mask( out, "nossse3" );
        memcpy( OPENSSL_ia32cap_P, saved, sizeof(saved) );
    }
#else
    run_mask( out, "native" );
#endif
    if (out != stdout) fclose( out );
    printf( "[osslgcm] done\n" );
    return 0;
}
