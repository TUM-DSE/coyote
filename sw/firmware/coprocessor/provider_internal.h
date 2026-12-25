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
    /* Optional: reads `words` consecutive registers without read side effects in one
     * access sequence (for example one load-multiple). */
    bool (*read_registers)(void *context, uint16_t offset, size_t words, uint32_t *values);
    /* Optional asynchronous block reads (as read_blocks): start_read_blocks starts the
     * copies, finish_read_blocks, called with the same blocks, completes them. The block
     * memory is undefined in between. finish_read_blocks alone reads the blocks of a
     * partial receive synchronously at finish. */
    bool (*start_read_blocks)(void *context, const struct cyt_provider_block *blocks,
                              size_t count);
    bool (*finish_read_blocks)(void *context, const struct cyt_provider_block *blocks,
                               size_t count);
    /* Optional asynchronous read of one block of an even number of words or more, apart
     * from the blocks above and from write_blocks (cyt_provider_receive_words_start):
     * finish_read_words, called with the same block, completes it. */
    bool (*start_read_words)(void *context, const struct cyt_provider_block *block);
    bool (*finish_read_words)(void *context, const struct cyt_provider_block *block);
};

void cyt_provider_install_transport(const struct cyt_provider_transport *transport);

#endif
