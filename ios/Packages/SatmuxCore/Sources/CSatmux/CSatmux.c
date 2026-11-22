#include "CSatmux.h"

#if defined(__APPLE__)
#include <zlib.h>

int satmux_deflate(const uint8_t *input, size_t input_size, uint8_t *output, size_t *output_size) {
    unsigned long written = *output_size;
    int result = compress2(output, &written, input, input_size, 6);
    *output_size = written;
    return result;
}

int satmux_inflate(const uint8_t *input, size_t input_size, uint8_t *output, size_t *output_size) {
    z_stream stream = {0};
    stream.next_in = (Bytef *)input;
    stream.avail_in = (uInt)input_size;
    stream.next_out = output;
    stream.avail_out = (uInt)*output_size;
    if (inflateInit(&stream) != Z_OK) {
        return -1;
    }
    int result = inflate(&stream, Z_FINISH);
    int complete = result == Z_STREAM_END && stream.avail_in == 0;
    *output_size = stream.total_out;
    inflateEnd(&stream);
    return complete ? 0 : -1;
}

int satmux_hmac_sha256(const uint8_t *key, size_t key_size, const uint8_t *message,
                      size_t message_size, uint8_t output[32]) {
    // Apple callers use CryptoKit.
    return -1;
}

int satmux_constant_time_equal(const uint8_t *left, const uint8_t *right, size_t size) {
    // Apple callers use CryptoKit.
    return 0;
}
#elif defined(__linux__)
#include <dlfcn.h>
#include <limits.h>
#include <pthread.h>

typedef int (*deflate_fn)(uint8_t *, unsigned long *, const uint8_t *, unsigned long, int);
typedef int (*inflate_fn)(uint8_t *, unsigned long *, const uint8_t *, unsigned long *);
typedef struct evp_md_st EVP_MD;
typedef const EVP_MD *(*sha256_fn)(void);
typedef uint8_t *(*hmac_fn)(const EVP_MD *, const void *, int, const uint8_t *, size_t,
                           uint8_t *, unsigned int *);
typedef int (*compare_fn)(const void *, const void *, size_t);

static pthread_once_t load_libraries_once = PTHREAD_ONCE_INIT;
static deflate_fn deflate_library;
static inflate_fn inflate_library;
static sha256_fn sha256_library;
static hmac_fn hmac_library;
static compare_fn compare_library;

static void load_libraries(void) {
    void *zlib = dlopen("libz.so.1", RTLD_LOCAL | RTLD_NOW);
    if (zlib) {
        deflate_library = (deflate_fn)dlsym(zlib, "compress2");
        inflate_library = (inflate_fn)dlsym(zlib, "uncompress2");
    }
    void *crypto = dlopen("libcrypto.so.3", RTLD_LOCAL | RTLD_NOW);
    if (crypto) {
        sha256_library = (sha256_fn)dlsym(crypto, "EVP_sha256");
        hmac_library = (hmac_fn)dlsym(crypto, "HMAC");
        compare_library = (compare_fn)dlsym(crypto, "CRYPTO_memcmp");
    }
}

int satmux_deflate(const uint8_t *input, size_t input_size, uint8_t *output, size_t *output_size) {
    pthread_once(&load_libraries_once, load_libraries);
    if (!deflate_library) {
        return -1;
    }
    unsigned long written = *output_size;
    int result = deflate_library(output, &written, input, input_size, 6);
    *output_size = written;
    return result;
}

int satmux_inflate(const uint8_t *input, size_t input_size, uint8_t *output, size_t *output_size) {
    pthread_once(&load_libraries_once, load_libraries);
    if (!inflate_library) {
        return -1;
    }
    unsigned long available = input_size;
    unsigned long written = *output_size;
    int result = inflate_library(output, &written, input, &available);
    *output_size = written;
    return result == 0 && available == input_size ? 0 : -1;
}

int satmux_hmac_sha256(const uint8_t *key, size_t key_size, const uint8_t *message,
                      size_t message_size, uint8_t output[32]) {
    pthread_once(&load_libraries_once, load_libraries);
    if (!hmac_library || !sha256_library || key_size > INT_MAX) {
        return -1;
    }
    unsigned int written = 0;
    return hmac_library(sha256_library(), key, (int)key_size, message, message_size,
                        output, &written) && written == 32 ? 0 : -1;
}

int satmux_constant_time_equal(const uint8_t *left, const uint8_t *right, size_t size) {
    pthread_once(&load_libraries_once, load_libraries);
    return compare_library && compare_library(left, right, size) == 0;
}
#else
#error Unsupported SatmuxCore platform
#endif
