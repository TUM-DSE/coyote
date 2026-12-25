/*
 * This file is part of the Coyote <https://github.com/fpgasystems/Coyote>
 *
 * MIT Licence
 * Copyright (c) 2026, Systems Group, ETH Zurich
 * All rights reserved.
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */

/* Host test of the R5 provider transport with LPD DMA block copies. It models the
 * provider register window, the ADMA channels and DMA-reachable memory, and checks that
 * receive and send move the same bytes as the one-access-per-word path. */
#define CYT_PROVIDER_R5_HOST_MODEL 1
#define CYT_PROVIDER_R5_BLOCKS 2
#include "../../sw/firmware/coprocessor/provider_transport_r5.c"

#include "provider.h"
#include "provider_protocol.h"

#include <assert.h>
#include <stdio.h>
#include <string.h>

#define WINDOW_BYTES UINT32_C(0x5000)
/* DMA-reachable host buffers get bus addresses MEMORY_BASE + slot * MEMORY_SLOT_BYTES. */
#define MEMORY_BASE UINT32_C(0xffe00000)
#define MEMORY_SLOT_BYTES UINT32_C(0x10000)
#define MEMORY_SLOTS 8u
#define ADMA_REGISTER_BYTES UINT32_C(0x300)
#define REQUEST_BYTES 808u
#define RESPONSE_BYTES 3566u

static struct {
    uint32_t window[WINDOW_BYTES / 4u];
    uint32_t last_command;
    uint32_t endpoint_generation;
    uint32_t single_accesses;
    uint32_t dma_words;
    bool fail_dma;
    bool memory_unreachable;
} provider;

static uint8_t *memory_slot[MEMORY_SLOTS];
static unsigned next_memory_slot;
static uint32_t adma[ADMA_CHANNELS][ADMA_REGISTER_BYTES / 4u];

static uint32_t window_read(uint32_t offset) {
    switch (offset) {
    case CYT_REG_MAGIC:
        return CYT_PROVIDER_MAGIC;
    case CYT_REG_VERSION:
        return CYT_PROVIDER_VERSION;
    case CYT_REG_STREAM_SHAPE:
        return (UINT32_C(6) << 24u) | (UINT32_C(64) << 16u) | (UINT32_C(16) << 8u) | 64u;
    case CYT_REG_QUEUE_SHAPE:
        return (UINT32_C(16) << 24u) | (UINT32_C(4) << 16u) | (UINT32_C(4) << 8u) | 64u;
    case CYT_REG_STATUS:
        return CYT_STATUS_AVAILABLE | CYT_STATUS_HEALTHY | CYT_STATUS_SELECTED |
               CYT_STATUS_GENERATION_ACK;
    case CYT_REG_ACTIVE_GENERATION:
    case CYT_REG_RX_GENERATION:
        return 7u;
    case CYT_REG_ENDPOINT_GENERATION:
        return provider.endpoint_generation;
    case CYT_REG_LAST_COMMAND:
        return provider.last_command;
    case CYT_REG_TX_TOKEN:
        return 1u;
    default:
        assert(offset < WINDOW_BYTES && (offset & 3u) == 0u);
        return provider.window[offset / 4u];
    }
}

static void window_write(uint32_t offset, uint32_t value) {
    assert(offset < WINDOW_BYTES && (offset & 3u) == 0u);
    provider.window[offset / 4u] = value;
    if (offset == CYT_REG_IDENTITY_COMMIT) {
        ++provider.endpoint_generation;
    }
    if (offset == CYT_REG_IDENTITY_COMMIT || offset == CYT_REG_TX_COMMIT ||
        offset == CYT_REG_RX_POP || offset == CYT_REG_COMMAND_GENERATION) {
        provider.last_command = CYT_COMMAND_OK;
    }
}

static bool in_window(uint32_t address) {
    return address >= PROVIDER_BASE && address < PROVIDER_BASE + WINDOW_BYTES;
}

static uint8_t *memory(uint32_t address, uint32_t bytes) {
    const uint32_t slot = (address - MEMORY_BASE) / MEMORY_SLOT_BYTES;
    if (address < MEMORY_BASE || slot >= MEMORY_SLOTS ||
        (address - MEMORY_BASE) % MEMORY_SLOT_BYTES + bytes > MEMORY_SLOT_BYTES) {
        return NULL;
    }
    return memory_slot[slot] + (address - MEMORY_BASE) % MEMORY_SLOT_BYTES;
}

/* Word copy between the modelled address spaces. A write into the provider must be
 * whole 64-bit beats (8-byte aligned and sized), or the 32-bit boundary would see a
 * beat without strobes. */
static bool dma_copy(uint32_t source, uint32_t target, uint32_t bytes) {
    uint32_t index;
    if (provider.fail_dma || (bytes & 7u) != 0u) {
        return false;
    }
    if (in_window(target) && (target & 7u) != 0u) {
        return false;
    }
    if (!(in_window(source) && memory(target, bytes) != NULL) &&
        !(memory(source, bytes) != NULL && in_window(target))) {
        return false;
    }
    for (index = 0u; index < bytes; index += 4u) {
        uint32_t value;
        if (in_window(source)) {
            value = window_read(source - PROVIDER_BASE + index);
        } else {
            memcpy(&value, memory(source + index, 4u), 4u);
        }
        if (in_window(target)) {
            window_write(target - PROVIDER_BASE + index, value);
        } else {
            memcpy(memory(target + index, 4u), &value, 4u);
        }
    }
    provider.dma_words += bytes / 4u;
    return true;
}

static uint32_t *adma_slot(uint32_t address, unsigned *channel) {
    const uint32_t relative = address - ADMA_BASE;
    *channel = relative / ADMA_CHANNEL_STRIDE;
    assert(*channel < ADMA_CHANNELS);
    assert(relative % ADMA_CHANNEL_STRIDE < ADMA_REGISTER_BYTES);
    return &adma[*channel][(relative % ADMA_CHANNEL_STRIDE) / 4u];
}

uint32_t cyt_r5_bus_read32(uint32_t address) {
    unsigned channel;
    if (in_window(address)) {
        ++provider.single_accesses;
        return window_read(address - PROVIDER_BASE);
    }
    return *adma_slot(address, &channel);
}

void cyt_r5_bus_write32(uint32_t address, uint32_t value) {
    unsigned channel;
    uint32_t *slot;
    if (in_window(address)) {
        ++provider.single_accesses;
        window_write(address - PROVIDER_BASE, value);
        return;
    }
    slot = adma_slot(address, &channel);
    if (address == adma_register(channel, ADMA_ISR)) {
        *slot &= ~value;
        return;
    }
    *slot = value;
    if (address == adma_register(channel, ADMA_CTRL2) && value == 1u) {
        uint32_t *regs = adma[channel];
        assert(regs[ADMA_CTRL0 / 4u] == 0u);
        assert(regs[ADMA_DATA_ATTR / 4u] == ADMA_DATA_ATTR_VALUE);
        assert(regs[ADMA_SRC_WORD2 / 4u] == regs[ADMA_DST_WORD2 / 4u]);
        regs[ADMA_ISR / 4u] |= dma_copy(regs[ADMA_SRC_WORD0 / 4u], regs[ADMA_DST_WORD0 / 4u],
                                        regs[ADMA_SRC_WORD2 / 4u])
                                   ? ADMA_ISR_DONE
                                   : UINT32_C(0x200);
        *slot = 0u;
    }
}

uint32_t cyt_r5_dma_address(const void *pointer) {
    const unsigned slot = next_memory_slot++ % MEMORY_SLOTS;
    if (provider.memory_unreachable) {
        return 0u;
    }
    memory_slot[slot] = (uint8_t *)(uintptr_t)pointer;
    return MEMORY_BASE + slot * MEMORY_SLOT_BYTES;
}

static bool word_read32(void *context, uint16_t offset, uint32_t *value) {
    return r5_read32(context, offset, value);
}

static bool word_write32(void *context, uint16_t offset, uint32_t value) {
    return r5_write32(context, offset, value);
}

static cyt_provider *open_provider(bool blocks) {
    static const struct cyt_provider_firmware_identity firmware = {
        .runtime_abi = 1, .firmware_abi = 1, .image_identity = {1, 2, 3, 4, 5, 6, 7, 8},
    };
    struct cyt_provider_identity identity;
    cyt_provider *opened = NULL;
    memset(&provider, 0, sizeof(provider));
    memset(adma, 0, sizeof(adma));
    if (blocks) {
        cyt_provider_install_r5_transport();
    } else {
        const struct cyt_provider_transport transport = {
            .read32 = word_read32, .write32 = word_write32,
        };
        cyt_provider_install_transport(&transport);
    }
    assert(cyt_provider_open(&firmware, &opened, &identity) == CYT_PROVIDER_OK);
    assert(cyt_provider_refresh_binding(opened) == CYT_PROVIDER_OK);
    return opened;
}

static uint8_t pattern(size_t index, unsigned seed) {
    return (uint8_t)(index * 131u + seed * 17u + (index >> 7u));
}

static void load_request(size_t bytes) {
    const size_t beats = (bytes + 63u) / 64u;
    size_t index;
    provider.window[CYT_REG_RX_STATUS / 4u] = 0u;
    provider.window[CYT_REG_RX_TOKEN / 4u] = 9u;
    provider.window[CYT_REG_RX_BEATS / 4u] = (uint32_t)beats;
    provider.window[CYT_REG_RX_BYTES / 4u] = (uint32_t)bytes;
    for (index = 0u; index < beats; ++index) {
        provider.window[(CYT_RX_ATTR_BASE / 4u) + index] =
            5u | (index + 1u == beats ? UINT32_C(1) << 6u : 0u);
    }
    for (index = 0u; index < beats * 64u; index += 4u) {
        uint32_t word = 0u;
        size_t lane;
        for (lane = 0u; lane < 4u; ++lane) {
            if (index + lane < bytes) {
                word |= (uint32_t)pattern(index + lane, 1u) << (lane * 8u);
            }
        }
        provider.window[(CYT_RX_DATA_BASE + index) / 4u] = word;
    }
}

static void check_receive(size_t bytes, uint8_t *buffer, bool blocks, bool reachable,
                          uint32_t dma_words) {
    struct cyt_provider_packet_metadata metadata;
    struct cyt_provider_wait wait = {.polls_left = 1u};
    cyt_provider *opened = open_provider(blocks);
    size_t length = 0u;
    size_t index;
    provider.memory_unreachable = !reachable;
    load_request(bytes);
    memset(buffer, 0xa5, 4096u);
    assert(cyt_provider_receive(opened, buffer, 4096u, &length, &metadata, &wait) ==
           CYT_PROVIDER_OK);
    assert(length == bytes);
    assert(metadata.beat_count == (bytes + 63u) / 64u);
    for (index = 0u; index < bytes; ++index) {
        assert(buffer[index] == pattern(index, 1u));
    }
    assert(buffer[bytes] == 0xa5);
    for (index = 0u; index < metadata.beat_count; ++index) {
        assert(metadata.beat_id[index] == 5u);
    }
    assert(provider.window[CYT_REG_RX_POP / 4u] == 9u);
    assert(provider.dma_words == dma_words);
}

/* TX data, keep and attribute words that a send leaves in the window. */
static void sent_image(size_t bytes, const uint8_t *data, bool blocks, bool reachable,
                       uint32_t *image) {
    struct cyt_provider_packet_metadata metadata;
    struct cyt_provider_wait wait = {.polls_left = 1u};
    cyt_provider *opened = open_provider(blocks);
    provider.memory_unreachable = !reachable;
    memset(&metadata, 0, sizeof(metadata));
    metadata.beat_count = (bytes + 63u) / 64u;
    memset(metadata.beat_id, 3, sizeof(metadata.beat_id));
    memset(&provider.window[CYT_TX_DATA_BASE / 4u], 0xee, 0x1000u);
    memset(&provider.window[CYT_TX_KEEP_BASE / 4u], 0xee, 0x300u);
    assert(cyt_provider_send(opened, data, bytes, &metadata, &wait) == CYT_PROVIDER_OK);
    assert(provider.window[CYT_REG_TX_COMMIT / 4u] == 1u);
    assert(provider.window[CYT_REG_TX_BEATS / 4u] == metadata.beat_count);
    memcpy(image, &provider.window[CYT_TX_DATA_BASE / 4u], 0x1000u);
    memcpy(image + 0x400u, &provider.window[CYT_TX_KEEP_BASE / 4u], 0x300u);
}

static void check_send(size_t bytes, const uint8_t *data, bool reachable, uint32_t dma_words) {
    static uint32_t reference[0x4c0u];
    static uint32_t image[0x4c0u];
    const size_t beats = (bytes + 63u) / 64u;
    uint32_t single;
    size_t index;
    sent_image(bytes, data, false, true, reference);
    sent_image(bytes, data, true, reachable, image);
    assert(provider.dma_words == dma_words);
    single = provider.single_accesses;
    for (index = 0u; index < beats * 16u; ++index) {
        assert(image[index] == reference[index]);
    }
    for (index = 0u; index < beats * 3u; ++index) {
        const size_t word = index < beats * 2u ? 0x400u + index : 0x480u + index - beats * 2u;
        assert(image[word] == reference[word]);
    }
    for (index = 0u; index < bytes; ++index) {
        assert(((const uint8_t *)image)[index] == data[index]);
    }
    for (; index < beats * 64u; ++index) {
        assert(((const uint8_t *)image)[index] == 0u);
    }
    printf("send %zu B: %u DMA words, %u single accesses\n", bytes, dma_words, single);
}

int main(void) {
    static _Alignas(64) uint8_t buffer[4096];
    size_t index;

    /* 808 B: 202 data words and 13 attribute words, of which 12 move by DMA. */
    check_receive(REQUEST_BYTES, buffer, false, true, 0u);
    check_receive(REQUEST_BYTES, buffer, true, true, 214u);
    printf("receive %u B: %u DMA words, %u single accesses\n", REQUEST_BYTES,
           provider.dma_words, provider.single_accesses);
    check_receive(REQUEST_BYTES, buffer, true, false, 0u);
    check_receive(102u, buffer, true, true, 26u);
    check_receive(3u, buffer, true, true, 0u);

    for (index = 0u; index < sizeof(buffer); ++index) {
        buffer[index] = pattern(index, 2u);
    }
    /* 56 beats: 880 + 16 data words, 112 keep words and 56 attribute words. */
    check_send(RESPONSE_BYTES, buffer, true, 1064u);
    check_send(RESPONSE_BYTES, buffer, false, 0u);
    check_send(64u * 3u, buffer, true, 56u);
    check_send(70u, buffer, true, 38u);

    {
        struct cyt_provider_packet_metadata metadata;
        struct cyt_provider_wait wait = {.polls_left = 1u};
        size_t length;
        cyt_provider *opened = open_provider(true);
        load_request(REQUEST_BYTES);
        provider.fail_dma = true;
        assert(cyt_provider_receive(opened, buffer, sizeof(buffer), &length, &metadata,
                                    &wait) == CYT_PROVIDER_BUS_ERROR);
        assert(provider.window[CYT_REG_RX_POP / 4u] == 0u);
    }
    puts("firmware_r5_dma_test: PASS");
    return 0;
}
