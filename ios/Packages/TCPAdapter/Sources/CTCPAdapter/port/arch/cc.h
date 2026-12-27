#ifndef SATMUX_LWIP_CC_H
#define SATMUX_LWIP_CC_H
#include <stdint.h>
#include <stdlib.h>

#ifdef __APPLE__
/* Import Darwin before aliasing these private lwIP struct tags. The SDK's\n * modular netinet headers define their own incompatible tags with these\n * names. All lwIP translation units include this port header. */
#include <arpa/inet.h>
#define ip6_hdr satmux_lwip_ip6_hdr
#define icmp6_hdr satmux_lwip_icmp6_hdr
#endif

uint32_t satmux_lwip_random(void);
#define LWIP_RAND() satmux_lwip_random()
#endif
