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

/* Host test of the R5 provider transport with LPD DMA block copies and background fills.
 * It models the provider register window with the transmit stage of the provider RTL (a
 * stage stays open until commit or cancel, every word must be written in the committing
 * stage, the token advances at commit, cancel and rebind), the ADMA channels (a fill
 * lands only when its status is read, as late as a real one can) and DMA-reachable
 * memory. It checks that receive and send, with and without a pre-staged stage, move the
 * same packets as the one-access-per-word path. */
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
/* Stage writes after the fill landed: a core fill is indistinguishable from the send's own
 * writes, so the count is checked for DMA fills only. */
#define CHECK_CRITICAL(condition) assert(CYT_PROVIDER_R5_FILL_CPU || (condition))

static struct {
    uint32_t window[WINDOW_BYTES / 4u];
    uint32_t last_command;
    uint32_t endpoint_generation;
    uint32_t single_accesses;
    uint32_t dma_words;
    bool fail_dma;
    bool memory_unreachable;
    /* TX stage: words written in the open stage, its token, commits so far, and the
     * stage writes since the last background fill landed. */
    bool tx_written[TX_WORDS];
    uint32_t tx_token;
    uint32_t tx_commits;
    uint32_t tx_writes;
    uint32_t writes_after_fill;
    uint32_t critical_writes;
    /* The packet a commit produces: data words, keep words, attribute words. */
    uint32_t committed[64u * 16u + 64u * 2u + 64u];
} provider;

static uint8_t *memory_slot[MEMORY_SLOTS];
static unsigned next_memory_slot;
static uint32_t adma[ADMA_FILL_CHANNEL0 + ADMA_FILL_CHANNELS][ADMA_REGISTER_BYTES / 4u];
static bool fill_pending[ADMA_FILL_CHANNEL0 + ADMA_FILL_CHANNELS];
static void land_fill(unsigned channel);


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
        return provider.tx_token;
    default:
        assert(offset < WINDOW_BYTES && (offset & 3u) == 0u);
        return provider.window[offset / 4u];
    }
}

static uint32_t stage_index(uint32_t beat, uint32_t word) {
    return word < 16u ? beat * 16u + word : word < 18u ? 0x400u + beat * 2u + word - 16u
                                                       : 0x480u + beat;
}

static void clear_stage(void) {
    memset(provider.tx_written, 0, sizeof(provider.tx_written));
    provider.writes_after_fill = 0u;
    ++provider.tx_token;
}

/* The provider's commit: the token must match and every data, keep and attribute word of
 * every beat must have been written in this stage. */
static uint32_t commit_stage(uint32_t token) {
    const uint32_t beats = provider.window[CYT_REG_TX_BEATS / 4u];
    uint32_t beat;
    uint32_t word;
    if (token != provider.tx_token) {
        return CYT_COMMAND_BAD_TOKEN;
    }
    for (beat = 0u; beat < beats; ++beat) {
        for (word = 0u; word < 19u; ++word) {
            if (!provider.tx_written[stage_index(beat, word)]) {
                return 8u; /* RESULT_INCOMPLETE */
            }
        }
    }
    memset(provider.committed, 0, sizeof(provider.committed));
    for (beat = 0u; beat < beats; ++beat) {
        for (word = 0u; word < 19u; ++word) {
            provider.committed[stage_index(beat, word)] =
                provider.window[CYT_TX_DATA_BASE / 4u + stage_index(beat, word)];
        }
    }
    provider.critical_writes = provider.writes_after_fill;
    ++provider.tx_commits;
    clear_stage();
    return CYT_COMMAND_OK;
}

static void window_write(uint32_t offset, uint32_t value) {
    assert(offset < WINDOW_BYTES && (offset & 3u) == 0u);
    provider.window[offset / 4u] = value;
    if (offset >= CYT_TX_DATA_BASE && offset < CYT_TX_DATA_BASE + TX_WORDS * 4u) {
        provider.tx_written[(offset - CYT_TX_DATA_BASE) / 4u] = true;
        ++provider.tx_writes;
        ++provider.writes_after_fill;
    } else if (offset == CYT_REG_TX_COMMIT) {
        /* A fill nobody waited for may land as late as this. */
        unsigned channel;
        for (channel = 0u; channel < ADMA_FILL_CHANNEL0 + ADMA_FILL_CHANNELS; ++channel) {
            if (fill_pending[channel]) {
                land_fill(channel);
            }
        }
        provider.last_command = commit_stage(value);
        return;
    } else if (offset == CYT_REG_TX_CANCEL) {
        provider.last_command = value == provider.tx_token ? CYT_COMMAND_OK : CYT_COMMAND_BAD_TOKEN;
        if (value == provider.tx_token) {
            clear_stage();
        }
        return;
    } else if (offset == CYT_REG_QUIESCE_ACK) {
        /* The provider refuses the acknowledgement while a stage is open. */
        uint32_t index;
        for (index = 0u; index < TX_WORDS; ++index) {
            assert(!provider.tx_written[index]);
        }
        provider.last_command = CYT_COMMAND_OK;
        return;
    }
    if (offset == CYT_REG_IDENTITY_COMMIT) {
        ++provider.endpoint_generation;
    }
    if (offset == CYT_REG_IDENTITY_COMMIT || offset == CYT_REG_RX_POP ||
        offset == CYT_REG_COMMAND_GENERATION) {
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

/* A write-only transfer: the destination gets the 64-bit pattern of WR_ONLY_WORD0/1. */
static void land_fill(unsigned channel) {
    const uint32_t *regs = adma[channel];
    const uint32_t target = regs[ADMA_DST_WORD0 / 4u];
    const uint32_t bytes = regs[ADMA_DST_WORD2 / 4u];
    uint32_t index;
    assert(in_window(target) && (target & 7u) == 0u && (bytes & 7u) == 0u);
    provider.writes_after_fill = 0u;
    for (index = 0u; index < bytes; index += 4u) {
        window_write(target - PROVIDER_BASE + index,
                     regs[(ADMA_WR_ONLY_WORD0 + ((index / 4u) & 1u) * 4u) / 4u]);
    }
    provider.writes_after_fill = 0u;
    provider.dma_words += bytes / 4u;
    fill_pending[channel] = false;
}

static uint32_t *adma_slot(uint32_t address, unsigned *channel) {
    const uint32_t relative = address - ADMA_BASE;
    *channel = relative / ADMA_CHANNEL_STRIDE;
    assert(*channel < ADMA_FILL_CHANNEL0 + ADMA_FILL_CHANNELS);
    assert(relative % ADMA_CHANNEL_STRIDE < ADMA_REGISTER_BYTES);
    return &adma[*channel][(relative % ADMA_CHANNEL_STRIDE) / 4u];
}

uint32_t cyt_r5_bus_read32(uint32_t address) {
    unsigned channel;
    uint32_t *slot;
    if (in_window(address)) {
        ++provider.single_accesses;
        return window_read(address - PROVIDER_BASE);
    }
    slot = adma_slot(address, &channel);
    if (address == adma_register(channel, ADMA_ISR) && fill_pending[channel]) {
        land_fill(channel);
        *slot |= ADMA_ISR_DONE;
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
    if (address == adma_register(channel, ADMA_CTRL2) && value == 1u &&
        adma[channel][ADMA_CTRL0 / 4u] == ADMA_CTRL0_WRITE_ONLY) {
        assert(channel >= ADMA_FILL_CHANNEL0 && !fill_pending[channel]);
        fill_pending[channel] = true;
        *slot = 0u;
    } else if (address == adma_register(channel, ADMA_CTRL2) && value == 1u) {
        uint32_t *regs = adma[channel];
        assert(regs[ADMA_CTRL0 / 4u] == 0u && channel < ADMA_CHANNELS);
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
    memset(fill_pending, 0, sizeof(fill_pending));
    provider.tx_token = 1u;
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

static uint8_t request_byte(size_t index) {
    return pattern(index, 1u);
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
                word |= (uint32_t)request_byte(index + lane) << (lane * 8u);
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
        assert(buffer[index] == request_byte(index));
    }
    assert(buffer[bytes] == 0xa5);
    for (index = 0u; index < metadata.beat_count; ++index) {
        assert(metadata.beat_id[index] == 5u);
    }
    assert(provider.window[CYT_REG_RX_POP / 4u] == 9u);
    assert(provider.dma_words == (CYT_PROVIDER_R5_RX_DMA ? dma_words : 0u));
    printf("receive %zu B: %u DMA words, %u single accesses\n", bytes, provider.dma_words,
           provider.single_accesses);
}

/* The packet the protocol defines for a send: data zero-padded to whole beats, full keep
 * words except on a partial final beat, and the stream id with the last flag. */
static void expected_packet(size_t bytes, const uint8_t *data, uint8_t id, uint32_t *packet) {
    const size_t beats = (bytes + 63u) / 64u;
    size_t beat;
    memset(packet, 0, sizeof(provider.committed));
    for (beat = 0u; beat < beats; ++beat) {
        const size_t valid = bytes - beat * 64u < 64u ? bytes - beat * 64u : 64u;
        const uint64_t keep = valid == 64u ? UINT64_MAX : (UINT64_C(1) << valid) - 1u;
        memcpy((uint8_t *)packet + beat * 64u, data + beat * 64u, valid);
        packet[0x400u + beat * 2u] = (uint32_t)keep;
        packet[0x400u + beat * 2u + 1u] = (uint32_t)(keep >> 32u);
        packet[0x480u + beat] = id | (beat + 1u == beats ? UINT32_C(1) << 6u : 0u);
    }
}

/* One empty receive poll, as the service makes between requests. */
static void poll_receive(cyt_provider *opened) {
    static uint8_t buffer[4096];
    struct cyt_provider_packet_metadata metadata;
    struct cyt_provider_wait wait = {.polls_left = 0u};
    size_t length;
    provider.window[CYT_REG_RX_STATUS / 4u] = CYT_RX_EMPTY;
    assert(cyt_provider_receive(opened, buffer, sizeof(buffer), &length, &metadata, &wait) ==
           CYT_PROVIDER_WOULD_BLOCK);
}

/* Sends on an open provider (after a receive poll unless `direct`) and checks the
 * committed packet. */
static void send_from(cyt_provider *opened, size_t bytes, const uint8_t *data, uint8_t id,
                      const char *what, bool direct) {
    static uint32_t expected[sizeof(provider.committed) / 4u];
    struct cyt_provider_packet_metadata metadata;
    struct cyt_provider_wait wait = {.polls_left = 1u};
    const uint32_t commits = provider.tx_commits;
    const uint32_t dma_words = provider.dma_words;
    const uint32_t single = provider.single_accesses;
    expected_packet(bytes, data, id, expected);
    if (!direct) {
        poll_receive(opened);
    }
    memset(&metadata, 0, sizeof(metadata));
    metadata.beat_count = (bytes + 63u) / 64u;
    memset(metadata.beat_id, id, sizeof(metadata.beat_id));
    assert(cyt_provider_send(opened, data, bytes, &metadata, &wait) == CYT_PROVIDER_OK);
    assert(provider.tx_commits == commits + 1u);
    assert(memcmp(provider.committed, expected, sizeof(expected)) == 0);
    printf("send %zu B %s: %u stage writes after the fill, %u DMA words, %u single accesses\n",
           bytes, what, provider.critical_writes, provider.dma_words - dma_words,
           provider.single_accesses - single);
}

/* Receives a request on an open provider while a fill may be running. */
static void receive_on(cyt_provider *opened) {
    static _Alignas(8) uint8_t buffer[4096];
    struct cyt_provider_packet_metadata metadata;
    struct cyt_provider_wait wait = {.polls_left = 1u};
    size_t length;
    size_t index;
    enum cyt_provider_result result;
    unsigned polls = 0u;
    load_request(REQUEST_BYTES);
    /* As the service does: poll until the request is delivered. */
    do {
        wait.polls_left = 1u;
        result = cyt_provider_receive(opened, buffer, sizeof(buffer), &length, &metadata, &wait);
    } while (result == CYT_PROVIDER_WOULD_BLOCK && ++polls < 8u);
    assert(result == CYT_PROVIDER_OK);
    assert(length == REQUEST_BYTES);
    for (index = 0u; index < REQUEST_BYTES; ++index) {
        assert(buffer[index] == request_byte(index));
    }
}

static void send_on(cyt_provider *opened, size_t bytes, const uint8_t *data, uint8_t id,
                    const char *what) {
    send_from(opened, bytes, data, id, what, false);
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

/* A mostly zero response, like a decoder response: a header and a few scattered words. */
static void fill_sparse(uint8_t *data, unsigned seed) {
    size_t index;
    memset(data, 0, 4096u);
    for (index = 0u; index < 40u; ++index) {
        data[index] = pattern(index, seed);
    }
    for (index = 40u + seed * 8u; index < RESPONSE_BYTES; index += 4u * (31u + seed)) {
        data[index] = (uint8_t)(0x5au + seed);
    }
    data[RESPONSE_BYTES - 1u] = (uint8_t)(0x70u + seed);
}

int main(void) {
    static _Alignas(64) uint8_t buffer[4096];
    static _Alignas(64) uint8_t sparse[3][4096];
    cyt_provider *opened;
    size_t index;

    /* 808 B: 13 attribute words (12 by DMA) and 202 data words. */
    check_receive(REQUEST_BYTES, buffer, false, true, 0u);
    check_receive(REQUEST_BYTES, buffer, true, true, 214u);
    check_receive(REQUEST_BYTES, buffer, true, false, 0u);
    check_receive(102u, buffer, true, true, 24u);
    check_receive(3u, buffer, true, true, 0u);

    for (index = 0u; index < sizeof(buffer); ++index) {
        buffer[index] = pattern(index, 2u);
    }
    for (index = 0u; index < 3u; ++index) {
        fill_sparse(sparse[index], (unsigned)index);
    }

    /* The first send stages in full and leaves the next stage pre-staged. Later sends of
     * the same shape write only their nonzero words after the fill has landed. */
    /* The word path commits the protocol's packet too. */
    opened = open_provider(false);
    send_on(opened, RESPONSE_BYTES, buffer, 3u, "word path");
    send_on(opened, 70u, sparse[0], 4u, "word path");

    opened = open_provider(true);
    send_on(opened, RESPONSE_BYTES, buffer, 3u, "full");
    send_on(opened, RESPONSE_BYTES, sparse[0], 3u, "pre-staged");
    CHECK_CRITICAL(provider.critical_writes == nonzero_words(sparse[0], RESPONSE_BYTES));
    send_on(opened, RESPONSE_BYTES, sparse[1], 3u, "pre-staged");
    CHECK_CRITICAL(provider.critical_writes == nonzero_words(sparse[1], RESPONSE_BYTES));
    send_on(opened, RESPONSE_BYTES, buffer, 3u, "pre-staged dense");
    CHECK_CRITICAL(provider.critical_writes == nonzero_words(buffer, RESPONSE_BYTES));
    /* As in service: idle polls, then a request read while the fill runs, then the send. */
    poll_receive(opened);
    poll_receive(opened);
    receive_on(opened);
    send_from(opened, RESPONSE_BYTES, sparse[2], 3u, "after a receive", true);
    CHECK_CRITICAL(provider.critical_writes == nonzero_words(sparse[2], RESPONSE_BYTES));
    receive_on(opened);
    send_from(opened, RESPONSE_BYTES, sparse[0], 3u, "after a receive", true);
    CHECK_CRITICAL(provider.critical_writes == nonzero_words(sparse[0], RESPONSE_BYTES));

    /* A rebind clears the open stage and moves the token: the pre-staged commit is refused
     * and the send stages in full. */
    clear_stage();
    send_on(opened, RESPONSE_BYTES, sparse[2], 3u, "after a rebind");
    /* Another length or stream id cancels the pre-staged stage. */
    send_on(opened, 70u, sparse[0], 3u, "other length");
    send_on(opened, 70u, sparse[1], 3u, "pre-staged 70 B");
    CHECK_CRITICAL(provider.critical_writes == nonzero_words(sparse[1], 70u));
    send_on(opened, 70u, sparse[2], 4u, "other id");
    send_on(opened, 192u, buffer, 4u, "other length");
    send_on(opened, 192u, sparse[0], 4u, "pre-staged 192 B");
    /* Without a receive in between, the next stage is not pre-staged yet. */
    send_from(opened, 192u, sparse[1], 4u, "no receive between", true);
    CHECK_CRITICAL(provider.critical_writes == 57u);
    send_on(opened, 192u, sparse[2], 4u, "pre-staged 192 B");
    /* Acknowledging a quiesce closes the pre-staged stage first (the model checks it). */
    poll_receive(opened);
    assert(cyt_provider_ack_quiesce(opened) == CYT_PROVIDER_OK);

    if (CYT_PROVIDER_R5_RX_DMA) {
        struct cyt_provider_packet_metadata metadata;
        struct cyt_provider_wait wait = {.polls_left = 1u};
        size_t length;
        opened = open_provider(true);
        load_request(REQUEST_BYTES);
        provider.fail_dma = true;
        assert(cyt_provider_receive(opened, buffer, sizeof(buffer), &length, &metadata,
                                    &wait) == CYT_PROVIDER_BUS_ERROR);
        assert(provider.window[CYT_REG_RX_POP / 4u] == 0u);
    }
    puts("firmware_r5_dma_test: PASS");
    return 0;
}
