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
    uint32_t last_token;
    uint32_t endpoint_generation;
    uint32_t single_accesses;
    uint32_t dma_words;
    /* Reads of each RX data and attribute word of the head packet. */
    uint8_t rx_data_reads[0x1000u / 4u];
    uint8_t rx_attr_reads[0x100u / 4u];
    bool rx_present;
    bool rx_popped;
    bool pop_stale;
    bool fail_dma;
    bool memory_unreachable;
} provider;

static uint8_t *memory_slot[MEMORY_SLOTS];
static unsigned next_memory_slot;
static uint32_t adma[ADMA_USED_CHANNELS][ADMA_REGISTER_BYTES / 4u];

/* Registers the provider RTL answers with OKAY (read_register in
 * r5_packet_queue_provider.sv); any other read is a decode error, which would abort the
 * core. */
static bool readable(uint32_t offset) {
    if (offset >= CYT_RX_DATA_BASE) {
        return (offset >= CYT_RX_DATA_BASE && offset < CYT_RX_DATA_BASE + 0x1000u) ||
               (offset >= 0x2000u && offset < 0x2200u) ||
               (offset >= CYT_RX_ATTR_BASE && offset < CYT_RX_ATTR_BASE + 0x100u);
    }
    return offset <= 0x2cu || offset == 0x34u || (offset >= 0x3cu && offset <= 0x64u) ||
           offset == 0x6cu || (offset >= 0x100u && offset <= 0x110u) || offset == 0x118u ||
           offset == 0x11cu || (offset >= 0x140u && offset <= 0x148u) || offset == 0x154u ||
           (offset >= 0x180u && offset <= 0x1a8u && offset != 0x198u);
}

static uint32_t window_read(uint32_t offset) {
    assert((offset & 3u) == 0u && readable(offset));
    if (offset >= CYT_RX_DATA_BASE && offset < CYT_RX_ATTR_BASE + 0x100u) {
        /* Data must be read before the pop releases it; an empty queue reads as zero. */
        assert(!provider.rx_popped);
        if (!provider.rx_present) {
            return 0u;
        }
    }
    if (offset >= CYT_RX_DATA_BASE && offset < CYT_RX_DATA_BASE + 0x1000u) {
        ++provider.rx_data_reads[(offset - CYT_RX_DATA_BASE) / 4u];
    }
    if (offset >= CYT_RX_ATTR_BASE && offset < CYT_RX_ATTR_BASE + 0x100u) {
        ++provider.rx_attr_reads[(offset - CYT_RX_ATTR_BASE) / 4u];
    }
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
               CYT_STATUS_GENERATION_ACK |
               (provider.rx_present && !provider.rx_popped ? 0u : CYT_STATUS_RX_EMPTY);
    case CYT_REG_RX_STATUS:
        return provider.rx_present && !provider.rx_popped ? 0u : CYT_RX_EMPTY;
    case CYT_REG_ACTIVE_GENERATION:
        return 7u;
    case CYT_REG_RX_GENERATION:
        return provider.rx_present && !provider.rx_popped ? provider.window[offset / 4u] : 0u;
    case CYT_REG_ENDPOINT_GENERATION:
        return provider.endpoint_generation;
    case CYT_REG_LAST_COMMAND:
        return provider.last_command;
    case CYT_REG_LAST_TOKEN:
        return provider.last_token;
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
        offset == CYT_REG_COMMAND_GENERATION) {
        provider.last_command = CYT_COMMAND_OK;
        provider.last_token = value;
    }
    if (offset == CYT_REG_RX_POP) {
        /* The pop checks the binding and the head token only (REG_RX_POP in the RTL). */
        uint32_t result = CYT_COMMAND_OK;
        if (provider.pop_stale) {
            result = CYT_COMMAND_STALE;
        } else if (!provider.rx_present || provider.rx_popped) {
            result = CYT_COMMAND_EMPTY;
        } else if (value != provider.window[CYT_REG_RX_TOKEN / 4u]) {
            result = CYT_COMMAND_BAD_TOKEN;
        } else {
            provider.rx_popped = true;
        }
        provider.last_command = (CYT_OPCODE_RX_POP << 8u) | result;
        provider.last_token = value;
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
    assert(*channel < ADMA_USED_CHANNELS);
    assert(relative % ADMA_CHANNEL_STRIDE < ADMA_REGISTER_BYTES);
    return &adma[*channel][(relative % ADMA_CHANNEL_STRIDE) / 4u];
}

/* A started channel copies when its status is first read, so data is only valid after
 * the wait. */
static bool adma_pending[ADMA_USED_CHANNELS];

uint32_t cyt_r5_bus_read32(uint32_t address) {
    unsigned channel;
    uint32_t *slot;
    if (in_window(address)) {
        ++provider.single_accesses;
        return window_read(address - PROVIDER_BASE);
    }
    slot = adma_slot(address, &channel);
    if (address == adma_register(channel, ADMA_ISR) && adma_pending[channel]) {
        uint32_t *regs = adma[channel];
        adma_pending[channel] = false;
        *slot |= dma_copy(regs[ADMA_SRC_WORD0 / 4u], regs[ADMA_DST_WORD0 / 4u],
                          regs[ADMA_SRC_WORD2 / 4u])
                     ? ADMA_ISR_DONE
                     : UINT32_C(0x200);
    }
    return *slot;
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
        assert(regs[ADMA_DATA_ATTR / 4u] == ADMA_DATA_ATTR_VALUE ||
               regs[ADMA_DATA_ATTR / 4u] == ADMA_RECEIVE_DATA_ATTR);
        assert(regs[ADMA_SRC_WORD2 / 4u] == regs[ADMA_DST_WORD2 / 4u]);
        assert(!adma_pending[channel]);
        adma_pending[channel] = true;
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
    memset(adma_pending, 0, sizeof(adma_pending));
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
    provider.rx_present = true;
    provider.rx_popped = false;
    memset(provider.rx_data_reads, 0, sizeof(provider.rx_data_reads));
    memset(provider.rx_attr_reads, 0, sizeof(provider.rx_attr_reads));
    provider.window[CYT_REG_RX_TOKEN / 4u] = 9u;
    provider.window[CYT_REG_RX_GENERATION / 4u] = 7u;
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

static struct cyt_provider_word_range words(uint16_t first, uint16_t count) {
    return (struct cyt_provider_word_range){first, count};
}

/* Partial receive of an 808 B request: the syndrome words first, then the header and,
 * unless `header_only`, the rest asynchronously, then the pop. Words not asked for are
 * never read, and the pop is accepted without them. */
static void check_partial_receive(bool blocks, bool header_only, uint32_t dma_words) {
    static _Alignas(8) uint8_t buffer[4096];
    const struct cyt_provider_word_range all[2] = {words(0u, 12u), words(24u, 178u)};
    struct cyt_provider_status_block status;
    struct cyt_provider_receive receive;
    struct cyt_provider_packet_metadata metadata;
    cyt_provider *opened = open_provider(blocks);
    size_t index;

    assert(cyt_provider_read_status_block(opened, &status) == CYT_PROVIDER_OK);
    assert(!status.receive_pending && status.status.selected && status.status.healthy &&
           status.status.binding_generation == 7u);
    assert(cyt_provider_receive_head(opened, &receive) == CYT_PROVIDER_WOULD_BLOCK);
    load_request(REQUEST_BYTES);
    memset(buffer, 0xa5, sizeof(buffer));
    memset(&metadata, 0, sizeof(metadata));
    assert(cyt_provider_read_status_block(opened, &status) == CYT_PROVIDER_OK);
    assert(status.receive_pending);
    assert(cyt_provider_receive_head(opened, &receive) == CYT_PROVIDER_OK);
    assert(receive.token == 9u && receive.beats == 13u && receive.bytes == REQUEST_BYTES);
    assert(cyt_provider_receive_words(opened, &receive, buffer, words(12u, 12u)) ==
           CYT_PROVIDER_OK);
    for (index = 48u; index < 96u; ++index) {
        assert(buffer[index] == pattern(index, 1u));
    }
    assert(buffer[47] == 0xa5 && buffer[96] == 0xa5);
    /* Releasing the packet after only these words. */
    assert(cyt_provider_receive_pop(opened, &receive) == CYT_PROVIDER_OK);
    assert(cyt_provider_read_status_block(opened, &status) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive_popped(&status, &receive) == CYT_PROVIDER_OK);
    assert(provider.rx_popped && !status.receive_pending);
    for (index = 0u; index < 0x400u; ++index) {
        assert(provider.rx_data_reads[index] == (index >= 12u && index < 24u ? 1u : 0u));
    }

    load_request(REQUEST_BYTES);
    memset(buffer, 0xa5, sizeof(buffer));
    assert(cyt_provider_receive_head(opened, &receive) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive_words(opened, &receive, buffer, words(12u, 12u)) ==
           CYT_PROVIDER_OK);
    assert(cyt_provider_receive_start(opened, &receive, buffer, all, header_only ? 1u : 2u) ==
           CYT_PROVIDER_OK);
    assert(cyt_provider_receive_pop(opened, &receive) == CYT_PROVIDER_INVALID_ARGUMENT);
    assert(cyt_provider_receive_finish(opened, &receive, &metadata) == CYT_PROVIDER_OK);
    assert(metadata.beat_count == 13u);
    for (index = 0u; index < metadata.beat_count; ++index) {
        assert(metadata.beat_id[index] == 5u);
        assert(provider.rx_attr_reads[index] == 1u);
    }
    for (index = 0u; index < REQUEST_BYTES / 4u; ++index) {
        assert(provider.rx_data_reads[index] == (header_only && index >= 24u ? 0u : 1u));
    }
    for (; index < 0x400u; ++index) {
        assert(provider.rx_data_reads[index] == 0u);
    }
    assert(cyt_provider_receive_pop(opened, &receive) == CYT_PROVIDER_OK);
    assert(provider.rx_popped);
    assert(cyt_provider_read_status_block(opened, &status) == CYT_PROVIDER_OK);
    assert(!status.receive_pending);
    assert(cyt_provider_receive_popped(&status, &receive) == CYT_PROVIDER_OK);
    for (index = 0u; index < REQUEST_BYTES; ++index) {
        assert(buffer[index] == (header_only && index >= 96u ? 0xa5 : pattern(index, 1u)));
    }
    assert(buffer[REQUEST_BYTES] == 0xa5);
    /* Without receive DMA the blocks are read by the core. */
    assert(provider.dma_words == (CYT_PROVIDER_R5_RECEIVE_DMA ? dma_words : 0u));
    printf("partial receive (%s, %s): %u DMA words, %u single accesses\n",
           blocks ? "DMA" : "words", header_only ? "header and syndrome" : "whole packet",
           provider.dma_words, provider.single_accesses);
}

/* Words read out of order, some twice, and the pop result checks. */
static void check_receive_order_and_pop_results(bool blocks) {
    static _Alignas(8) uint8_t buffer[4096];
    struct cyt_provider_status_block status;
    struct cyt_provider_receive receive;
    struct cyt_provider_packet_metadata metadata;
    cyt_provider *opened = open_provider(blocks);
    size_t index;

    load_request(REQUEST_BYTES);
    memset(buffer, 0xa5, sizeof(buffer));
    assert(cyt_provider_receive_head(opened, &receive) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive_words(opened, &receive, buffer, words(200u, 2u)) ==
           CYT_PROVIDER_OK);
    assert(cyt_provider_receive_words(opened, &receive, buffer, words(13u, 1u)) ==
           CYT_PROVIDER_OK);
    assert(cyt_provider_receive_words(opened, &receive, buffer, words(0u, 7u)) ==
           CYT_PROVIDER_OK);
    assert(cyt_provider_receive_words(opened, &receive, buffer, words(0u, 3u)) ==
           CYT_PROVIDER_OK);
    for (index = 0u; index < REQUEST_BYTES; ++index) {
        const bool read = index < 28u || (index >= 52u && index < 56u) || index >= 800u;
        assert(buffer[index] == (read ? pattern(index, 1u) : 0xa5));
    }
    assert(provider.rx_data_reads[0] == 2u && provider.rx_data_reads[6] == 1u &&
           provider.rx_data_reads[7] == 0u && provider.rx_data_reads[201] == 1u);
    /* Ranges past the packet's whole words, odd asynchronous starts, unaligned buffers. */
    assert(cyt_provider_receive_words(opened, &receive, buffer, words(200u, 3u)) ==
           CYT_PROVIDER_INVALID_ARGUMENT);
    assert(cyt_provider_receive_words(opened, &receive, buffer, words(4u, 0u)) ==
           CYT_PROVIDER_INVALID_ARGUMENT);
    assert(cyt_provider_receive_words(opened, &receive, buffer + 2, words(4u, 1u)) ==
           CYT_PROVIDER_INVALID_ARGUMENT);
    {
        const struct cyt_provider_word_range odd = words(13u, 2u);
        assert(cyt_provider_receive_start(opened, &receive, buffer, &odd, 1u) ==
               CYT_PROVIDER_INVALID_ARGUMENT);
    }
    assert(cyt_provider_receive_finish(opened, &receive, &metadata) ==
           CYT_PROVIDER_INVALID_ARGUMENT);
    /* Attributes only. */
    assert(cyt_provider_receive_start(opened, &receive, buffer, NULL, 0u) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive_finish(opened, &receive, &metadata) == CYT_PROVIDER_OK);
    assert(metadata.beat_count == 13u && metadata.beat_id[12] == 5u);

    /* A pop with another token is refused; the status block shows it. */
    receive.token = 8u;
    assert(cyt_provider_receive_pop(opened, &receive) == CYT_PROVIDER_OK);
    assert(cyt_provider_read_status_block(opened, &status) == CYT_PROVIDER_OK);
    assert(status.receive_pending && !provider.rx_popped);
    assert(cyt_provider_receive_popped(&status, &receive) == CYT_PROVIDER_PROTOCOL_ERROR);
    /* A stale binding refuses the pop. */
    receive.token = 9u;
    provider.pop_stale = true;
    assert(cyt_provider_receive_pop(opened, &receive) == CYT_PROVIDER_OK);
    assert(cyt_provider_read_status_block(opened, &status) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive_popped(&status, &receive) == CYT_PROVIDER_STALE);
    provider.pop_stale = false;
    /* A status block whose last command is not this pop. */
    status.last_command = CYT_COMMAND_OK;
    assert(cyt_provider_receive_popped(&status, &receive) == CYT_PROVIDER_PROTOCOL_ERROR);
    assert(cyt_provider_receive_pop(opened, &receive) == CYT_PROVIDER_OK);
    assert(cyt_provider_read_status_block(opened, &status) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive_popped(&status, &receive) == CYT_PROVIDER_OK);
    assert(provider.rx_popped && !status.receive_pending);

    /* The next packet: the last command is still the previous packet's successful pop. */
    load_request(REQUEST_BYTES);
    provider.window[CYT_REG_RX_TOKEN / 4u] = 10u;
    assert(cyt_provider_receive_head(opened, &receive) == CYT_PROVIDER_OK);
    assert(receive.token == 10u);
    assert(cyt_provider_read_status_block(opened, &status) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive_popped(&status, &receive) == CYT_PROVIDER_PROTOCOL_ERROR);

    /* A head from another binding generation. */
    load_request(REQUEST_BYTES);
    provider.window[CYT_REG_RX_GENERATION / 4u] = 6u;
    assert(cyt_provider_receive_head(opened, &receive) == CYT_PROVIDER_PROTOCOL_ERROR);
}

/* A receive that expects an 808 B request reads no register before its words: the head
 * registers come with the asynchronous reads and are checked at finish. */
static void check_expected_receive(bool blocks) {
    static _Alignas(8) uint8_t buffer[4096];
    const struct cyt_provider_word_range header = words(0u, 22u);
    struct cyt_provider_status_block status;
    struct cyt_provider_receive receive;
    struct cyt_provider_packet_metadata metadata;
    cyt_provider *opened = open_provider(blocks);
    size_t index;
    uint32_t singles;

    load_request(REQUEST_BYTES);
    memset(buffer, 0xa5, sizeof(buffer));
    memset(&metadata, 0, sizeof(metadata));
    singles = provider.single_accesses;
    assert(cyt_provider_receive_expect(opened, &receive, REQUEST_BYTES) == CYT_PROVIDER_OK);
    assert(provider.single_accesses == singles);
    assert(cyt_provider_receive_words(opened, &receive, buffer, words(12u, 2u)) ==
           CYT_PROVIDER_OK);
    assert(cyt_provider_receive_words(opened, &receive, buffer, words(22u, 2u)) ==
           CYT_PROVIDER_OK);
    {
        const struct cyt_provider_word_range three[3] = {words(0u, 2u), words(4u, 2u),
                                                         words(8u, 2u)};
        assert(cyt_provider_receive_start(opened, &receive, buffer, three, 3u) ==
               CYT_PROVIDER_INVALID_ARGUMENT);
    }
    assert(cyt_provider_receive_start(opened, &receive, buffer, &header, 1u) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive_pop(opened, &receive) == CYT_PROVIDER_INVALID_ARGUMENT);
    assert(cyt_provider_receive_finish(opened, &receive, &metadata) == CYT_PROVIDER_OK);
    assert(receive.expected_size && receive.token == 9u && receive.bytes == REQUEST_BYTES &&
           receive.beats == 13u && metadata.beat_count == 13u && metadata.beat_id[0] == 5u);
    for (index = 0u; index < 96u; ++index) {
        assert(buffer[index] == pattern(index, 1u));
    }
    assert(buffer[96] == 0xa5);
    for (index = 24u; index < 0x400u; ++index) {
        assert(provider.rx_data_reads[index] == 0u);
    }
    assert(cyt_provider_receive_pop(opened, &receive) == CYT_PROVIDER_OK);
    assert(cyt_provider_read_status_block(opened, &status) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive_popped(&status, &receive) == CYT_PROVIDER_OK);
    assert(provider.rx_popped);

    /* Another size: finish says so and leaves the metadata; the whole receive follows. */
    load_request(102u);
    memset(&metadata, 0x77, sizeof(metadata));
    assert(cyt_provider_receive_expect(opened, &receive, REQUEST_BYTES) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive_words(opened, &receive, buffer, words(12u, 2u)) ==
           CYT_PROVIDER_OK);
    assert(cyt_provider_receive_start(opened, &receive, buffer, &header, 1u) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive_finish(opened, &receive, &metadata) == CYT_PROVIDER_OK);
    assert(!receive.expected_size && receive.bytes == 102u && receive.beats == 2u &&
           receive.token == 9u && metadata.beat_id[0] == 0x77);
    assert(!provider.rx_popped);
    {
        struct cyt_provider_wait wait = {.polls_left = 1u};
        size_t length = 0u;
        assert(cyt_provider_receive(opened, buffer, sizeof(buffer), &length, &metadata, &wait) ==
               CYT_PROVIDER_OK);
        assert(length == 102u && metadata.beat_count == 2u && provider.rx_popped);
        for (index = 0u; index < 102u; ++index) {
            assert(buffer[index] == pattern(index, 1u));
        }
    }

    /* A head from another binding, and an empty queue. */
    load_request(REQUEST_BYTES);
    provider.window[CYT_REG_RX_GENERATION / 4u] = 6u;
    assert(cyt_provider_receive_expect(opened, &receive, REQUEST_BYTES) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive_start(opened, &receive, buffer, NULL, 0u) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive_finish(opened, &receive, &metadata) ==
           CYT_PROVIDER_PROTOCOL_ERROR);
    provider.rx_present = false;
    assert(cyt_provider_receive_expect(opened, &receive, REQUEST_BYTES) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive_start(opened, &receive, buffer, NULL, 0u) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive_finish(opened, &receive, &metadata) == CYT_PROVIDER_WOULD_BLOCK);
    assert(cyt_provider_receive_expect(opened, &receive, 64u * 65u) ==
           CYT_PROVIDER_INVALID_ARGUMENT);
}

/* A word range read started before a send is staged and finished before its commit: the
 * staged packet is not committed until cyt_provider_send_commit, the range arrives intact,
 * the pop waits for the range, and a cancelled stage is not committed. */
static void check_receive_words_during_send(bool blocks) {
    static _Alignas(8) uint8_t buffer[1024];
    static _Alignas(8) uint8_t response[RESPONSE_BYTES + 2u];
    const struct cyt_provider_word_range padding = words(24u, 178u);
    struct cyt_provider_packet_metadata metadata;
    struct cyt_provider_packet_metadata response_metadata;
    struct cyt_provider_status_block status;
    struct cyt_provider_receive receive;
    struct cyt_provider_wait wait = {.polls_left = 1u};
    cyt_provider *opened = open_provider(blocks);
    uint32_t token = 0u;
    size_t index;

    for (index = 0u; index < sizeof(response); ++index) {
        response[index] = pattern(index, 3u);
    }
    memset(&response_metadata, 0, sizeof(response_metadata));
    response_metadata.beat_count = (RESPONSE_BYTES + 63u) / 64u;
    memset(response_metadata.beat_id, 3, sizeof(response_metadata.beat_id));
    load_request(REQUEST_BYTES);
    memset(buffer, 0xa5, sizeof(buffer));
    assert(cyt_provider_receive_expect(opened, &receive, REQUEST_BYTES) == CYT_PROVIDER_OK);
    /* The head is still to be read: a word range read must come after the finish. */
    assert(cyt_provider_receive_words_start(opened, &receive, buffer, padding) ==
           CYT_PROVIDER_INVALID_ARGUMENT);
    assert(cyt_provider_receive_words(opened, &receive, buffer, words(0u, 24u)) ==
           CYT_PROVIDER_OK);
    assert(cyt_provider_receive_start(opened, &receive, buffer, NULL, 0u) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive_finish(opened, &receive, &metadata) == CYT_PROVIDER_OK);
    assert(receive.expected_size && metadata.beat_count == 13u);
    assert(cyt_provider_receive_words_start(opened, &receive, buffer, words(25u, 2u)) ==
           CYT_PROVIDER_INVALID_ARGUMENT);
    assert(cyt_provider_receive_words_start(opened, &receive, buffer, words(200u, 4u)) ==
           CYT_PROVIDER_INVALID_ARGUMENT);
    provider.dma_words = 0u;
    assert(cyt_provider_receive_words_start(opened, &receive, buffer, padding) ==
           CYT_PROVIDER_OK);
    assert(cyt_provider_receive_words_start(opened, &receive, buffer, padding) ==
           CYT_PROVIDER_INVALID_ARGUMENT);
    memset(&provider.window[CYT_TX_DATA_BASE / 4u], 0xee, 0x1000u);
    provider.window[CYT_REG_TX_COMMIT / 4u] = 0u;
    assert(cyt_provider_send_stage(opened, response, RESPONSE_BYTES, &response_metadata, &wait,
                                   &token) == CYT_PROVIDER_OK);
    assert(token == 1u && provider.window[CYT_REG_TX_COMMIT / 4u] == 0u);
    assert(cyt_provider_receive_pop(opened, &receive) == CYT_PROVIDER_INVALID_ARGUMENT);
    assert(cyt_provider_receive_words_finish(opened, &receive) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive_words_finish(opened, &receive) == CYT_PROVIDER_INVALID_ARGUMENT);
    for (index = 0u; index < REQUEST_BYTES; ++index) {
        assert(buffer[index] == pattern(index, 1u));
    }
    assert(buffer[REQUEST_BYTES] == 0xa5);
    for (index = 0u; index < REQUEST_BYTES / 4u; ++index) {
        assert(provider.rx_data_reads[index] == 1u);
    }
    assert(provider.dma_words ==
           (blocks && CYT_PROVIDER_R5_WORDS_DMA ? 178u : 0u) + (blocks ? 1064u : 0u));
    /* A cancelled stage is not committed; the next stage is. */
    assert(cyt_provider_send_cancel(opened, token) == CYT_PROVIDER_OK);
    assert(provider.window[CYT_REG_TX_CANCEL / 4u] == token &&
           provider.window[CYT_REG_TX_COMMIT / 4u] == 0u);
    assert(cyt_provider_send_stage(opened, response, RESPONSE_BYTES, &response_metadata, &wait,
                                   &token) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive_pop(opened, &receive) == CYT_PROVIDER_OK);
    assert(cyt_provider_read_status_block(opened, &status) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive_popped(&status, &receive) == CYT_PROVIDER_OK);
    assert(cyt_provider_send_commit(opened, token) == CYT_PROVIDER_OK);
    assert(provider.window[CYT_REG_TX_COMMIT / 4u] == token);
    for (index = 0u; index < RESPONSE_BYTES; ++index) {
        assert(((const uint8_t *)&provider.window[CYT_TX_DATA_BASE / 4u])[index] ==
               response[index]);
    }
    printf("word range read during a staged send (%s)\n", blocks ? "DMA" : "words");
}

static void check_partial_receive_dma_failure(void) {
    static _Alignas(8) uint8_t buffer[4096];
    const struct cyt_provider_word_range rest = words(24u, 178u);
    struct cyt_provider_receive receive;
    struct cyt_provider_packet_metadata metadata;
    cyt_provider *opened = open_provider(true);
    load_request(REQUEST_BYTES);
    assert(cyt_provider_receive_head(opened, &receive) == CYT_PROVIDER_OK);
    provider.fail_dma = true;
    assert(cyt_provider_receive_start(opened, &receive, buffer, &rest, 1u) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive_finish(opened, &receive, &metadata) == CYT_PROVIDER_BUS_ERROR);
    assert(!provider.rx_popped && provider.window[CYT_REG_RX_POP / 4u] == 0u);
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
    /* Partial receive: syndrome words 12-23 by registers; header (12 words), rest (178
     * words) and 13 attribute words asynchronously, read by DMA as 14 words. */
    check_partial_receive(true, false, 12u + 178u + 14u);
    check_partial_receive(true, true, 12u + 14u);
    check_partial_receive(false, false, 0u);
    check_partial_receive(false, true, 0u);
    check_receive_order_and_pop_results(true);
    check_receive_order_and_pop_results(false);
    if (CYT_PROVIDER_R5_RECEIVE_DMA) {
        check_partial_receive_dma_failure();
    }
    check_expected_receive(true);
    check_expected_receive(false);
    check_receive_words_during_send(true);
    check_receive_words_during_send(false);
    puts("firmware_r5_dma_test: PASS");
    return 0;
}
