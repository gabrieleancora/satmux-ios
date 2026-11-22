#ifndef SATMUX_TCP_H
#define SATMUX_TCP_H
#include <stddef.h>
#include <stdint.h>

typedef struct satmux_tcp satmux_tcp;

typedef struct {
    void (*packet)(void *, const uint8_t *, size_t, int32_t);
    void (*opened)(void *, uint64_t, const char *, uint16_t);
    void (*data)(void *, uint64_t, const uint8_t *, size_t);
    void (*eof)(void *, uint64_t);
    void (*reset)(void *, uint64_t);
} satmux_tcp_callbacks;

satmux_tcp *satmux_tcp_create(satmux_tcp_callbacks callbacks, void *context);
void satmux_tcp_destroy(satmux_tcp *adapter);
void satmux_tcp_input(satmux_tcp *adapter, const uint8_t *packet, size_t size, int32_t family);
void satmux_tcp_tick(satmux_tcp *adapter);
size_t satmux_tcp_send(satmux_tcp *adapter, uint64_t id, const uint8_t *data, size_t size);
void satmux_tcp_acknowledge(satmux_tcp *adapter, uint64_t id, size_t size);
void satmux_tcp_finish(satmux_tcp *adapter, uint64_t id);
void satmux_tcp_reset(satmux_tcp *adapter, uint64_t id);
#endif
