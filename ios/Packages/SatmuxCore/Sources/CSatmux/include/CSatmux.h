#ifndef C_SATMUX_H
#define C_SATMUX_H

#include <stddef.h>
#include <stdint.h>

// Return zero on success and leave output_size as the actual number written.
int satmux_deflate(const uint8_t *input, size_t input_size, uint8_t *output, size_t *output_size);
int satmux_inflate(const uint8_t *input, size_t input_size, uint8_t *output, size_t *output_size);
int satmux_hmac_sha256(const uint8_t *key, size_t key_size, const uint8_t *message,
                      size_t message_size, uint8_t output[32]);
int satmux_constant_time_equal(const uint8_t *left, const uint8_t *right, size_t size);

#endif
