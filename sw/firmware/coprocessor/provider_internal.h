#ifndef COYOTE_R5_PROVIDER_INTERNAL_H
#define COYOTE_R5_PROVIDER_INTERNAL_H

#include "provider.h"

struct cyt_provider_transport {
    void *context;
    bool (*read32)(void *context, uint16_t offset, uint32_t *value);
    bool (*write32)(void *context, uint16_t offset, uint32_t value);
    /* Optional, for the packet mover: the address at which the provider reaches
     * local memory (0 if it cannot), and a barrier that orders local memory accesses
     * against provider accesses. */
    uint32_t (*bus_address)(void *context, const volatile void *local, size_t bytes);
    void (*memory_barrier)(void *context);
};

void cyt_provider_install_transport(const struct cyt_provider_transport *transport);

#endif
