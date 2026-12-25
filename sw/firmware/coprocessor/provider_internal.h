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

/* A run of consecutive 32-bit provider registers that all receive one value. */
struct cyt_provider_fill {
    uint16_t offset;
    uint16_t words;
    uint32_t value;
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
    /* Optional background fills. fill_start registers the fills and may begin them;
     * fill_advance moves them on without waiting (all: issue everything left) and reports
     * whether any is still outstanding; fill_wait returns when all have completed, with
     * their status. With them, the provider stages the next response's constant words
     * between requests. */
    bool (*fill_start)(void *context, const struct cyt_provider_fill *fills, size_t count);
    bool (*fill_advance)(void *context, bool all);
    bool (*fill_wait)(void *context);
};

void cyt_provider_install_transport(const struct cyt_provider_transport *transport);

#endif
