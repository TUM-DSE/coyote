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
    /* Optional (may be null). After read32 returned false: the bus response of that read,
     * CYT_PROVIDER_SLVERR when the provider failed it closed because its transport epoch
     * stepped between the read's address and data phases (binding change, abort, recovery),
     * otherwise CYT_PROVIDER_BUS_ERROR. Such a read has no side effect, so the library repeats
     * it once in the new epoch; a second failure is returned as CYT_PROVIDER_SLVERR. A null
     * hook reports every failed read as CYT_PROVIDER_BUS_ERROR. Zero-initialize the structure
     * (or use designated initializers) so that transports without the hook leave it null. */
    enum cyt_provider_result (*read_error)(void *context);
};

void cyt_provider_install_transport(const struct cyt_provider_transport *transport);

#endif
