#include "satmux_tcp.h"

#include <arpa/inet.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "lwip/init.h"
#include "lwip/ip.h"
#include "lwip/ip4.h"
#include "lwip/ip6.h"
#include "lwip/netif.h"
#include "lwip/pbuf.h"
#include "lwip/priv/tcp_priv.h"
#include "lwip/tcp.h"
#include "lwip/timeouts.h"

enum { FLOW_LIMIT = 128, LISTENER_LIMIT = 128, MTU = 1280, LISTENER_IDLE_MS = 60000 };

struct flow {
    struct satmux_tcp *adapter;
    struct tcp_pcb *pcb;
    uint64_t id;
    size_t uncredited;
    bool local_finished;
    bool finish_queued;
};

struct listener {
    struct tcp_pcb *pcb;
    uint16_t port;
    uint32_t last_used;
};

struct satmux_tcp {
    struct netif interface;
    satmux_tcp_callbacks callbacks;
    void *context;
    uint64_t next_id;
    bool closing;
    struct flow flows[FLOW_LIMIT];
    struct listener listeners[LISTENER_LIMIT];
};

static satmux_tcp *active;
static bool initialized;
static u8_t flow_argument;

uint32_t satmux_lwip_random(void) {
    return arc4random();
}

u32_t sys_now(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint32_t)((uint64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000);
}

static err_t output(struct netif *interface, struct pbuf *packet, int32_t family) {
    satmux_tcp *adapter = interface->state;
    if (adapter->closing) return ERR_OK;
    uint8_t bytes[MTU];
    if (packet->tot_len > sizeof(bytes) ||
        pbuf_copy_partial(packet, bytes, packet->tot_len, 0) != packet->tot_len) {
        return ERR_BUF;
    }
    adapter->callbacks.packet(adapter->context, bytes, packet->tot_len, family);
    return ERR_OK;
}

static err_t output4(struct netif *netif, struct pbuf *packet, const ip4_addr_t *destination) {
    (void)destination;
    return output(netif, packet, AF_INET);
}

static err_t output6(struct netif *netif, struct pbuf *packet, const ip6_addr_t *destination) {
    (void)destination;
    return output(netif, packet, AF_INET6);
}

static err_t init_interface(struct netif *interface) {
    interface->name[0] = 's';
    interface->name[1] = 'm';
    interface->mtu = MTU;
    interface->output = output4;
    interface->output_ip6 = output6;
    return ERR_OK;
}

static struct flow *find_flow(satmux_tcp *adapter, uint64_t id) {
    for (size_t index = 0; index < FLOW_LIMIT; index++) {
        if (adapter->flows[index].pcb && adapter->flows[index].id == id) {
            return &adapter->flows[index];
        }
    }
    return NULL;
}

static void flow_destroyed(u8_t argument, void *context) {
    (void)argument;
    struct flow *flow = context;
    if (!flow) return;
    satmux_tcp *adapter = flow->adapter;
    uint64_t id = flow->id;
    bool should_notify = !(flow->local_finished && flow->finish_queued) && !adapter->closing;
    memset(flow, 0, sizeof(*flow));
    if (should_notify) adapter->callbacks.reset(adapter->context, id);
}

static const struct tcp_ext_arg_callbacks flow_callbacks = { .destroy = flow_destroyed };

static void release_finished_flow(struct flow *flow) {
    if (!flow->local_finished || !flow->finish_queued || flow->uncredited != 0) return;
    // Keep lwIP's FIN/TIME_WAIT state, while releasing our application-level slot.
    tcp_recv(flow->pcb, NULL);
    tcp_arg(flow->pcb, NULL);
    tcp_ext_arg_set(flow->pcb, flow_argument, NULL);
    memset(flow, 0, sizeof(*flow));
}

static err_t receive(void *context, struct tcp_pcb *pcb, struct pbuf *packet, err_t error) {
    (void)pcb;
    struct flow *flow = context;
    satmux_tcp *adapter = flow->adapter;
    if (error != ERR_OK) return error;
    if (packet == NULL) {
        flow->local_finished = true;
        adapter->callbacks.eof(adapter->context, flow->id);
        release_finished_flow(flow);
        return ERR_OK;
    }
    flow->uncredited += packet->tot_len;
    for (struct pbuf *part = packet; part; part = part->next) {
        if (part->len) adapter->callbacks.data(adapter->context, flow->id, part->payload, part->len);
    }
    pbuf_free(packet);
    return ERR_OK;
}

static err_t accept_flow(void *context, struct tcp_pcb *pcb, err_t error) {
    satmux_tcp *adapter = context;
    if (error != ERR_OK || !pcb) return error;
    struct flow *available = NULL;
    for (size_t index = 0; index < FLOW_LIMIT; index++) {
        if (!adapter->flows[index].pcb) {
            available = &adapter->flows[index];
            break;
        }
    }
    char host[INET6_ADDRSTRLEN];
    if (!available || !ipaddr_ntoa_r(&pcb->local_ip, host, sizeof(host))) return ERR_MEM;

    *available = (struct flow){ .adapter = adapter, .pcb = pcb, .id = adapter->next_id++ };
    tcp_arg(pcb, available);
    tcp_ext_arg_set(pcb, flow_argument, available);
    tcp_ext_arg_set_callbacks(pcb, flow_argument, &flow_callbacks);
    tcp_recv(pcb, receive);
    tcp_nagle_disable(pcb);
    adapter->callbacks.opened(adapter->context, available->id, host, pcb->local_port);
    return ERR_OK;
}

static void listen_at(satmux_tcp *adapter, uint16_t port) {
    struct listener *available = NULL;
    uint32_t time = sys_now();
    for (size_t index = 0; index < LISTENER_LIMIT; index++) {
        struct listener *item = &adapter->listeners[index];
        if (item->pcb && item->port == port) {
            item->last_used = time;
            return;
        }
        if (!item->pcb && !available) available = item;
    }
    if (!available) return;
    struct tcp_pcb *pcb = tcp_new_ip_type(IPADDR_TYPE_ANY);
    if (!pcb) return;
    ip_set_option(pcb, SOF_REUSEADDR);
    if (tcp_bind(pcb, IP_ANY_TYPE, port) != ERR_OK) {
        tcp_abort(pcb);
        return;
    }
    tcp_bind_netif(pcb, &adapter->interface);
    struct tcp_pcb *listener = tcp_listen_with_backlog(pcb, 16);
    if (!listener) {
        tcp_abort(pcb);
        return;
    }
    tcp_arg(listener, adapter);
    tcp_accept(listener, accept_flow);
    *available = (struct listener){ .pcb = listener, .port = port, .last_used = time };
}

satmux_tcp *satmux_tcp_create(satmux_tcp_callbacks callbacks, void *context) {
    if (active || !callbacks.packet || !callbacks.opened || !callbacks.data ||
        !callbacks.eof || !callbacks.reset) return NULL;
    if (!initialized) {
        lwip_init();
        flow_argument = tcp_ext_arg_alloc_id();
        initialized = true;
    }
    satmux_tcp *adapter = calloc(1, sizeof(*adapter));
    if (!adapter) return NULL;
    adapter->next_id = 1;
    adapter->callbacks = callbacks;
    adapter->context = context;
    ip4_addr_t no_address = {0};
    ip4_addr_t mask;
    IP4_ADDR(&mask, 255, 255, 255, 255);
    if (!netif_add(&adapter->interface, &no_address, &mask, &no_address,
                   adapter, init_interface, ip_input)) {
        free(adapter);
        return NULL;
    }
    netif_set_default(&adapter->interface);
    netif_set_up(&adapter->interface);
    netif_set_link_up(&adapter->interface);
    active = adapter;
    return adapter;
}

void satmux_tcp_destroy(satmux_tcp *adapter) {
    adapter->closing = true;
    // lwIP is process-local and only this adapter creates PCBs.
    while (tcp_active_pcbs) tcp_abort(tcp_active_pcbs);
    while (tcp_tw_pcbs) tcp_abort(tcp_tw_pcbs);
    for (size_t index = 0; index < LISTENER_LIMIT; index++) {
        if (adapter->listeners[index].pcb) tcp_close(adapter->listeners[index].pcb);
    }
    netif_remove(&adapter->interface);
    active = NULL;
    free(adapter);
}

static uint16_t read16(const uint8_t *p) {
    return (uint16_t)((uint16_t)p[0] << 8 | (uint16_t)p[1]);
}

void satmux_tcp_input(satmux_tcp *adapter, const uint8_t *bytes, size_t size, int32_t family) {
    if (!size || size > MTU) return;
    size_t offset;
    if (family == AF_INET && bytes[0] >> 4 == 4) {
        offset = (bytes[0] & 0xfu) * 4u;
        if (size < 20 || offset < 20 || offset > size || read16(bytes + 2) != size ||
            (read16(bytes + 6) & 0x3fffu) != 0 || (bytes[9] != 6 && bytes[9] != 17) ||
            bytes[16] >= 224) return;
        // lwIP accepts the destination on this transparent L3 interface.
        // Set the address directly so active TCP PCBs retain their original destination.
        memcpy(&ip_2_ip4(&adapter->interface.ip_addr)->addr, bytes + 16, 4);
    } else if (family == AF_INET6 && bytes[0] >> 4 == 6) {
        offset = 40;
        if (size < offset || read16(bytes + 4) != size - offset ||
            (bytes[6] != 6 && bytes[6] != 17) || bytes[24] == 0xff) return;
        ip6_addr_t address = {0};
        memcpy(address.addr, bytes + 24, 16);
        ip6_addr_assign_zone(&address, IP6_UNKNOWN, &adapter->interface);
        ip_addr_copy_from_ip6(adapter->interface.ip6_addr[0], address);
        adapter->interface.ip6_addr_state[0] = IP6_ADDR_PREFERRED;
    } else {
        return;
    }
    uint8_t protocol = family == AF_INET ? bytes[9] : bytes[6];
    if (protocol == 6) {
        if (size - offset < 20) return;
        uint8_t flags = bytes[offset + 13];
        uint16_t port = read16(bytes + offset + 2);
        if (!port) return;
        if ((flags & 0x12u) == 0x02u) listen_at(adapter, port);
    }
    struct pbuf *packet = pbuf_alloc(PBUF_RAW, (u16_t)size, PBUF_RAM);
    if (!packet) return;
    if (pbuf_take(packet, bytes, (u16_t)size) != ERR_OK) {
        pbuf_free(packet);
        return;
    }
    (void)ip_input(packet, &adapter->interface);
}

void satmux_tcp_tick(satmux_tcp *adapter) {
    sys_check_timeouts();
    uint32_t time = sys_now();
    for (size_t index = 0; index < LISTENER_LIMIT; index++) {
        struct listener *item = &adapter->listeners[index];
        if (item->pcb && time - item->last_used >= LISTENER_IDLE_MS) {
            tcp_close(item->pcb);
            *item = (struct listener){0};
        }
    }
}

size_t satmux_tcp_send(satmux_tcp *adapter, uint64_t id, const uint8_t *data, size_t size) {
    struct flow *flow = find_flow(adapter, id);
    if (!flow || !size || flow->finish_queued) return 0;
    u16_t available = tcp_sndbuf(flow->pcb);
    if (size < available) available = (u16_t)size;
    if (!available || tcp_write(flow->pcb, data, available, TCP_WRITE_FLAG_COPY) != ERR_OK) return 0;
    (void)tcp_output(flow->pcb);
    return available;
}

void satmux_tcp_acknowledge(satmux_tcp *adapter, uint64_t id, size_t size) {
    struct flow *flow = find_flow(adapter, id);
    if (!flow || size > flow->uncredited) return;
    flow->uncredited -= size;
    while (size) {
        u16_t count = size > UINT16_MAX ? UINT16_MAX : (u16_t)size;
        tcp_recved(flow->pcb, count);
        size -= count;
    }
    (void)tcp_output(flow->pcb);
    release_finished_flow(flow);
}

void satmux_tcp_finish(satmux_tcp *adapter, uint64_t id) {
    struct flow *flow = find_flow(adapter, id);
    if (!flow || flow->finish_queued) return;
    flow->finish_queued = true;
    if (tcp_shutdown(flow->pcb, 0, 1) != ERR_OK) {
        tcp_abort(flow->pcb);
        return;
    }
    release_finished_flow(flow);
}

void satmux_tcp_reset(satmux_tcp *adapter, uint64_t id) {
    struct flow *flow = find_flow(adapter, id);
    if (flow) tcp_abort(flow->pcb);
}
