#ifndef COYOTE_R5_PROVIDER_INTERNAL_H
#define COYOTE_R5_PROVIDER_INTERNAL_H

#include "provider.h"

/* A run of consecutive 32-bit provider registers and its 4-byte aligned memory image.
 * Writes only read data. */
struct cyt_provider_block {
    uint16_t offset;
    uint16_t words;
    uint32_t *data;
};

struct cyt_provider_transport {
    void *context;
    bool (*read32)(void *context, uint16_t offset, uint32_t *value);
    bool (*write32)(void *context, uint16_t offset, uint32_t value);
    /* Optional block copies, used for packet data, keep and attribute words. A
     * transport may copy the blocks in any order and with any bus transfers. Without
     * them, the provider makes one access per word. */
    bool (*read_blocks)(void *context, const struct cyt_provider_block *blocks, size_t count);
    bool (*write_blocks)(void *context, const struct cyt_provider_block *blocks, size_t count);
};

void cyt_provider_install_transport(const struct cyt_provider_transport *transport);

#endif
