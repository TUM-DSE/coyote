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
 * provider register window (with or without the stage-defaults and receive-occupancy
 * features), the ADMA channels and DMA-reachable memory, and checks that receive and send
 * move the same packets as the one-access-per-word path. */
#define CYT_PROVIDER_R5_HOST_MODEL 1
#define CYT_PROVIDER_R5_BLOCKS 2
#define CYT_PROVIDER_R5_ADMA_MIN_WORDS 8u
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
#define TX_WORDS ((UINT32_C(0x4300) - CYT_TX_DATA_BASE) / 4u)
#define UNWRITTEN UINT32_C(0xdeadbeef)

static struct {
    uint32_t window[WINDOW_BYTES / 4u];
    uint32_t last_command;
    uint32_t endpoint_generation;
    uint32_t single_accesses;
    uint32_t dma_words;
    bool fail_dma;
    bool memory_unreachable;
    uint32_t features;
    /* TX stage: which words were written since TX_BEATS, and the defaults setting. */
    bool tx_written[TX_WORDS];
    bool tx_defaults;
    uint32_t tx_default_id;
    uint32_t tx_writes;
    /* The packet a commit produces: data words, keep words, attribute words. */
    uint32_t committed[64u * 16u + 64u * 2u + 64u];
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
    case CYT_REG_PROVIDER_FEATURES:
        return provider.features;
    case CYT_REG_RX_NONZERO_BEATS_LO:
    case CYT_REG_RX_NONZERO_BEATS_HI: {
        uint32_t mask = 0u;
        uint32_t bit;
        assert(provider.features & CYT_PROVIDER_FEATURE_RX_NONZERO_BEATS);
        for (bit = 0u; bit < 32u; ++bit) {
            const uint32_t beat = bit + (offset == CYT_REG_RX_NONZERO_BEATS_HI ? 32u : 0u);
            uint32_t word;
            for (word = 0u; word < 16u && beat < provider.window[CYT_REG_RX_BEATS / 4u]; ++word) {
                if (provider.window[CYT_RX_DATA_BASE / 4u + beat * 16u + word] != 0u) {
                    mask |= UINT32_C(1) << bit;
                }
            }
        }
        return mask;
    }
    default:
        assert(offset < WINDOW_BYTES && (offset & 3u) == 0u);
        return provider.window[offset / 4u];
    }
}

/* The provider's commit: an unwritten word of a defaults stage is zero (data), all ones
 * (keep) or the stage identity with the implied last flag (attribute). */
static void commit_stage(void) {
    const uint32_t beats = provider.window[CYT_REG_TX_BEATS / 4u];
    uint32_t beat;
    uint32_t word;
    memset(provider.committed, 0, sizeof(provider.committed));
    for (beat = 0u; beat < beats; ++beat) {
        for (word = 0u; word < 19u; ++word) {
            const uint32_t index = word < 16u ? beat * 16u + word
                                 : word < 18u ? 0x400u + beat * 2u + word - 16u
                                              : 0x480u + beat;
            const uint32_t fill = !provider.tx_defaults ? UNWRITTEN
                                : word < 16u ? 0u
                                : word < 18u ? UINT32_MAX
                                             : provider.tx_default_id |
                                                   (beat + 1u == beats ? UINT32_C(1) << 6u : 0u);
            provider.committed[index] =
                provider.tx_written[index] ? provider.window[CYT_TX_DATA_BASE / 4u + index] : fill;
        }
    }
}

static void window_write(uint32_t offset, uint32_t value) {
    assert(offset < WINDOW_BYTES && (offset & 3u) == 0u);
    provider.window[offset / 4u] = value;
    if (offset >= CYT_TX_DATA_BASE && offset < CYT_TX_DATA_BASE + TX_WORDS * 4u) {
        provider.tx_written[(offset - CYT_TX_DATA_BASE) / 4u] = true;
        ++provider.tx_writes;
    } else if (offset == CYT_REG_TX_BEATS) {
        memset(provider.tx_written, 0, sizeof(provider.tx_written));
        provider.tx_defaults = false;
        provider.tx_writes = 0u;
    } else if (offset == CYT_REG_TX_DEFAULTS) {
        assert(provider.features & CYT_PROVIDER_FEATURE_TX_DEFAULTS);
        provider.tx_defaults = (value & CYT_TX_DEFAULTS_ENABLE) != 0u;
        provider.tx_default_id = value & UINT32_C(0x3f);
    } else if (offset == CYT_REG_TX_COMMIT) {
        commit_stage();
    }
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

static cyt_provider *open_provider(bool blocks, uint32_t features) {
    static const struct cyt_provider_firmware_identity firmware = {
        .runtime_abi = 1, .firmware_abi = 1, .image_identity = {1, 2, 3, 4, 5, 6, 7, 8},
    };
    struct cyt_provider_identity identity;
    cyt_provider *opened = NULL;
    memset(&provider, 0, sizeof(provider));
    memset(adma, 0, sizeof(adma));
    provider.features = features;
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

#define FEATURES (CYT_PROVIDER_FEATURE_PRESENT | CYT_PROVIDER_FEATURE_TX_DEFAULTS | \
                  CYT_PROVIDER_FEATURE_RX_NONZERO_BEATS)

static uint8_t request_byte(size_t index, uint64_t zero_beats) {
    return ((zero_beats >> (index / 64u)) & 1u) != 0u ? 0u : pattern(index, 1u);
}

static void load_request(size_t bytes, uint64_t zero_beats) {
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
                word |= (uint32_t)request_byte(index + lane, zero_beats) << (lane * 8u);
            }
        }
        provider.window[(CYT_RX_DATA_BASE + index) / 4u] = word;
    }
}

static void check_receive(size_t bytes, uint64_t zero_beats, uint32_t features, uint8_t *buffer,
                          bool blocks, bool reachable, uint32_t dma_words) {
    struct cyt_provider_packet_metadata metadata;
    struct cyt_provider_wait wait = {.polls_left = 1u};
    cyt_provider *opened = open_provider(blocks, features);
    size_t length = 0u;
    size_t index;
    provider.memory_unreachable = !reachable;
    load_request(bytes, zero_beats);
    memset(buffer, 0xa5, 4096u);
    assert(cyt_provider_receive(opened, buffer, 4096u, &length, &metadata, &wait) ==
           CYT_PROVIDER_OK);
    assert(length == bytes);
    assert(metadata.beat_count == (bytes + 63u) / 64u);
    for (index = 0u; index < bytes; ++index) {
        assert(buffer[index] == request_byte(index, zero_beats));
    }
    assert(buffer[bytes] == 0xa5);
    for (index = 0u; index < metadata.beat_count; ++index) {
        assert(metadata.beat_id[index] == 5u);
    }
    assert(provider.window[CYT_REG_RX_POP / 4u] == 9u);
    assert(provider.dma_words == dma_words);
    printf("receive %zu B%s: %u DMA words, %u single accesses\n", bytes,
           features != 0u ? " (occupancy)" : "", provider.dma_words, provider.single_accesses);
}

/* The packet a send commits: data, keep and attribute words. */
static void sent_packet(size_t bytes, const uint8_t *data, bool blocks, bool reachable,
                        uint32_t features, uint32_t *packet) {
    struct cyt_provider_packet_metadata metadata;
    struct cyt_provider_wait wait = {.polls_left = 1u};
    cyt_provider *opened = open_provider(blocks, features);
    provider.memory_unreachable = !reachable;
    memset(&metadata, 0, sizeof(metadata));
    metadata.beat_count = (bytes + 63u) / 64u;
    memset(metadata.beat_id, 3, sizeof(metadata.beat_id));
    memset(&provider.window[CYT_TX_DATA_BASE / 4u], 0xee, 0x1000u);
    memset(&provider.window[CYT_TX_KEEP_BASE / 4u], 0xee, 0x300u);
    assert(cyt_provider_send(opened, data, bytes, &metadata, &wait) == CYT_PROVIDER_OK);
    assert(provider.window[CYT_REG_TX_COMMIT / 4u] == 1u);
    assert(provider.window[CYT_REG_TX_BEATS / 4u] == metadata.beat_count);
    memcpy(packet, provider.committed, sizeof(provider.committed));
}

static void check_send(size_t bytes, const uint8_t *data, bool reachable, uint32_t features,
                       uint32_t dma_words, uint32_t tx_writes) {
    static uint32_t reference[sizeof(provider.committed) / 4u];
    static uint32_t packet[sizeof(provider.committed) / 4u];
    size_t index;
    sent_packet(bytes, data, false, true, 0u, reference);
    sent_packet(bytes, data, true, reachable, features, packet);
    assert(memcmp(packet, reference, sizeof(packet)) == 0);
    for (index = 0u; index < bytes; ++index) {
        assert(((const uint8_t *)packet)[index] == data[index]);
    }
    for (; index < (bytes + 63u) / 64u * 64u; ++index) {
        assert(((const uint8_t *)packet)[index] == 0u);
    }
    assert(provider.dma_words == dma_words);
    assert(provider.tx_writes == tx_writes);
    printf("send %zu B%s: %u DMA words, %u staged writes, %u single accesses\n", bytes,
           features != 0u ? " (defaults)" : "", provider.dma_words, provider.tx_writes,
           provider.single_accesses);
}

/* Words of a packet with a nonzero byte, counting a final partial word. */
static uint32_t nonzero_words(const uint8_t *data, size_t bytes) {
    uint32_t count = 0u;
    size_t index;
    for (index = 0u; index < bytes; index += 4u) {
        uint8_t any = 0u;
        size_t lane;
        for (lane = 0u; lane < 4u && index + lane < bytes; ++lane) {
            any |= data[index + lane];
        }
        count += any != 0u;
    }
    return count;
}

int main(void) {
    static _Alignas(64) uint8_t buffer[4096];
    static _Alignas(64) uint8_t sparse[4096];
    const uint64_t zero_middle = UINT64_C(0x0ff8); /* beats 3 to 11 */
    size_t index;

    /* 808 B: a 5-word status block (core), 13 attribute words (12 by DMA), 202 data words. */
    check_receive(REQUEST_BYTES, 0u, 0u, buffer, false, true, 0u);
    check_receive(REQUEST_BYTES, 0u, 0u, buffer, true, true, 214u);
    check_receive(REQUEST_BYTES, 0u, 0u, buffer, true, false, 0u);
    check_receive(102u, 0u, 0u, buffer, true, true, 24u);
    check_receive(3u, 0u, 0u, buffer, true, true, 0u);
    /* Occupancy: beats 0-2 (48 words) and the 10 words of beat 12 are read, 3-11 are not. */
    check_receive(REQUEST_BYTES, zero_middle, FEATURES, buffer, true, true, 12u + 48u + 10u);
    check_receive(REQUEST_BYTES, 0u, FEATURES, buffer, true, true, 214u);
    /* Beat 0 empty: beat 1 holds 9 whole words, 8 by DMA. */
    check_receive(102u, 1u, FEATURES, buffer, true, true, 8u);

    for (index = 0u; index < sizeof(buffer); ++index) {
        buffer[index] = pattern(index, 2u);
    }
    /* 56 beats: 880 + 16 data words, 112 keep words and 56 attribute words. */
    check_send(RESPONSE_BYTES, buffer, true, 0u, 1064u, 1064u);
    check_send(RESPONSE_BYTES, buffer, false, 0u, 0u, 1064u);
    check_send(64u * 3u, buffer, true, 0u, 48u, 57u);
    check_send(70u, buffer, true, 0u, 32u, 38u);

    /* A mostly zero response over the stage defaults: three full beats, scattered words
     * and a partial last word. Only the nonzero words and the final keep pair are staged. */
    memset(sparse, 0, sizeof(sparse));
    memcpy(sparse, buffer, 3u * 64u);
    for (index = 3u * 64u; index < RESPONSE_BYTES; index += 4u * 37u) {
        sparse[index] = 0x5au;
    }
    sparse[RESPONSE_BYTES - 1u] = 0x77u;
    check_send(RESPONSE_BYTES, sparse, true, FEATURES, 48u,
               nonzero_words(sparse, RESPONSE_BYTES) + 2u);
    /* Dense data: the zero words of the pattern split the runs; 890 words go by DMA. */
    check_send(RESPONSE_BYTES, buffer, true, FEATURES, 890u,
               nonzero_words(buffer, RESPONSE_BYTES) + 2u);
    check_send(64u * 3u, buffer, true, FEATURES, 48u, 48u);

    {
        struct cyt_provider_packet_metadata metadata;
        struct cyt_provider_wait wait = {.polls_left = 1u};
        size_t length;
        cyt_provider *opened = open_provider(true, 0u);
        load_request(REQUEST_BYTES, 0u);
        provider.fail_dma = true;
        assert(cyt_provider_receive(opened, buffer, sizeof(buffer), &length, &metadata,
                                    &wait) == CYT_PROVIDER_BUS_ERROR);
        assert(provider.window[CYT_REG_RX_POP / 4u] == 0u);
    }
    puts("firmware_r5_dma_test: PASS");
    return 0;
}
