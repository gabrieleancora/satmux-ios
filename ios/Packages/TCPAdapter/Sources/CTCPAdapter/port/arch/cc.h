#ifndef SATMUX_LWIP_CC_H
#define SATMUX_LWIP_CC_H
#include <stdint.h>
#include <stdlib.h>

uint32_t satmux_lwip_random(void);
#define LWIP_RAND() satmux_lwip_random()
#endif
