#include "provider_internal.h"

#include <stdint.h>

#define PROVIDER_BASE UINT32_C(0x80010000)

/* Packet block copies (CYT_PROVIDER_R5_BLOCKS):
 *   0  one load or store per word (default)
 *   1  LDM/STM of eight words, so the core issues one AXI burst per eight words
 *   2  LPD DMA (ADMA) channels copy between TCM and the provider window
 *   3  as 1, with the RX data and keep/attribute pages mapped Normal non-cacheable by
 *      the MPU (the background region keeps the default map elsewhere)
 * The provider window is reached through a 32-bit AXI4-Lite boundary that splits a
 * burst into single-word accesses, so a burst saves the round trips between the core
 * and the PL, not the provider accesses. The RX data and attribute reads have no side
 * effects. */
#ifndef CYT_PROVIDER_R5_BLOCKS
#define CYT_PROVIDER_R5_BLOCKS 0
#endif

#ifdef CYT_PROVIDER_R5_HOST_MODEL
/* Host tests supply the bus and the TCM address map. */
uint32_t cyt_r5_bus_read32(uint32_t address);
void cyt_r5_bus_write32(uint32_t address, uint32_t value);
uint32_t cyt_r5_dma_address(const void *pointer);
#define R5_DSB() ((void)0)
#define R5_DMB() ((void)0)
#else
static inline uint32_t cyt_r5_bus_read32(uint32_t address) {
    return *(volatile uint32_t *)(uintptr_t)address;
}

static inline void cyt_r5_bus_write32(uint32_t address, uint32_t value) {
    *(volatile uint32_t *)(uintptr_t)address = value;
}

/* R5_0 ATCM (0x0) and BTCM (0x20000) appear to other masters at 0xffe00000 plus the
 * local address. OCM keeps its address. Other memory is not used for DMA. */
static inline uint32_t cyt_r5_dma_address(const void *pointer) {
    const uint32_t address = (uint32_t)(uintptr_t)pointer;
    if (address < UINT32_C(0x00010000) ||
        (address >= UINT32_C(0x00020000) && address < UINT32_C(0x00030000))) {
        return UINT32_C(0xffe00000) + address;
    }
    if (address >= UINT32_C(0xfffc0000)) {
        return address;
    }
    return 0u;
}
#define R5_DSB() __asm__ volatile("dsb sy" ::: "memory")
#define R5_DMB() __asm__ volatile("dmb sy" ::: "memory")
#endif

/* The provider is an AXI4-Lite slave. Stores are posted: the core does not wait for
 * the write response, and the provider sees them in program order (one master, same
 * channel). AXI does not order a read against an earlier write on another channel, so
 * every load first waits for all earlier stores to complete (DSB). Commit, pop and
 * submit writes are therefore completed before the read that follows them. */
static bool r5_read32(void *context, uint16_t offset, uint32_t *value) {
    (void)context;
    R5_DSB();
    *value = cyt_r5_bus_read32(PROVIDER_BASE + offset);
    R5_DMB();
    return true;
}

static bool r5_write32(void *context, uint16_t offset, uint32_t value) {
    (void)context;
    cyt_r5_bus_write32(PROVIDER_BASE + offset, value);
    return true;
}

/* Consecutive registers without read side effects, read as load-multiples. Each LDM reads
 * an even number of words from an 8-byte aligned address (eight words per instruction), so
 * every 64-bit beat of its burst holds two requested words; a word that would share a beat
 * with an unrequested one (an unaligned first word, an odd last word) is a single load.
 * The register window answers reads of unassigned offsets with DECERR, so a beat must not
 * cover one. An LDM from Device memory may be restarted after an exception, which repeats
 * reads; these registers have no read side effects. CYT_PROVIDER_R5_REGISTER_BURSTS=0 reads
 * every word with a single load. */
#ifndef CYT_PROVIDER_R5_REGISTER_BURSTS
#define CYT_PROVIDER_R5_REGISTER_BURSTS 1
#endif
#if !defined(CYT_PROVIDER_R5_HOST_MODEL)
#define R5_LDM_COPY(registers)                                                        \
    __asm__ volatile("ldm %0, {" registers "}\n\tstm %1, {" registers "}"         \
                     :                                                                \
                     : "r"(source), "r"(target)                                       \
                     : "r4", "r5", "r6", "r7", "r8", "r9", "r10", "r12", "memory")

static bool r5_read_registers(void *context, uint16_t offset, size_t words, uint32_t *values) {
    const volatile uint32_t *source =
        (const volatile uint32_t *)(uintptr_t)(PROVIDER_BASE + offset);
    uint32_t *target = values;
    (void)context;
    R5_DSB();
#if CYT_PROVIDER_R5_REGISTER_BURSTS
    if ((offset & 7u) != 0u && words != 0u) {
        *target++ = *source++;
        --words;
    }
    for (; words >= 8u; words -= 8u, source += 8, target += 8) {
        R5_LDM_COPY("r4-r10, r12");
    }
    switch (words & ~(size_t)1u) {
    case 6u:
        R5_LDM_COPY("r4-r9");
        break;
    case 4u:
        R5_LDM_COPY("r4-r7");
        break;
    case 2u:
        R5_LDM_COPY("r4-r5");
        break;
    default:
        break;
    }
    if ((words & 1u) != 0u) {
        target[words - 1u] = source[words - 1u];
    }
#else
    for (; words != 0u; --words) {
        *target++ = *source++;
    }
#endif
    R5_DMB();
    return true;
}
#else
static bool r5_read_registers(void *context, uint16_t offset, size_t words, uint32_t *values) {
    size_t index;
    (void)context;
    R5_DSB();
    for (index = 0u; index < words; ++index) {
        values[index] = cyt_r5_bus_read32(PROVIDER_BASE + offset + index * 4u);
    }
    R5_DMB();
    return true;
}
#endif

#if CYT_PROVIDER_R5_BLOCKS != 0
static void copy_words_in(uint16_t offset, uint32_t *data, size_t words) {
    size_t index;
    for (index = 0u; index < words; ++index) {
        data[index] = cyt_r5_bus_read32(PROVIDER_BASE + offset + index * 4u);
    }
}

static void copy_words_out(uint16_t offset, const uint32_t *data, size_t words) {
    size_t index;
    for (index = 0u; index < words; ++index) {
        cyt_r5_bus_write32(PROVIDER_BASE + offset + index * 4u, data[index]);
    }
}
#endif

#define R5_BURST_BLOCKS (CYT_PROVIDER_R5_BLOCKS == 1 || CYT_PROVIDER_R5_BLOCKS == 3)

#if R5_BURST_BLOCKS && !defined(CYT_PROVIDER_R5_HOST_MODEL)
/* One LDM or STM of eight registers per eight words. Block offsets are 8-byte aligned,
 * so every 64-bit beat of the burst carries two whole words. */
static bool r5_read_blocks(void *context, const struct cyt_provider_block *blocks, size_t count) {
    size_t block;
    (void)context;
    R5_DSB();
    for (block = 0u; block < count; ++block) {
        const volatile uint32_t *source =
            (const volatile uint32_t *)(uintptr_t)(PROVIDER_BASE + blocks[block].offset);
        uint32_t *target = blocks[block].data;
        size_t words = blocks[block].words;
        for (; words >= 8u; words -= 8u, source += 8, target += 8) {
            __asm__ volatile("ldm %0, {r4-r10, r12}\n\tstm %1, {r4-r10, r12}"
                             :
                             : "r"(source), "r"(target)
                             : "r4", "r5", "r6", "r7", "r8", "r9", "r10", "r12", "memory");
        }
        copy_words_in((uint16_t)((uintptr_t)source - PROVIDER_BASE), target, words);
    }
    R5_DSB();
    return true;
}

static bool r5_write_blocks(void *context, const struct cyt_provider_block *blocks, size_t count) {
    size_t block;
    (void)context;
    for (block = 0u; block < count; ++block) {
        volatile uint32_t *target =
            (volatile uint32_t *)(uintptr_t)(PROVIDER_BASE + blocks[block].offset);
        const uint32_t *source = blocks[block].data;
        size_t words = blocks[block].words;
        for (; words >= 8u; words -= 8u, source += 8, target += 8) {
            __asm__ volatile("ldm %0, {r4-r10, r12}\n\tstm %1, {r4-r10, r12}"
                             :
                             : "r"(source), "r"(target)
                             : "r4", "r5", "r6", "r7", "r8", "r9", "r10", "r12", "memory");
        }
        copy_words_out((uint16_t)((uintptr_t)target - PROVIDER_BASE), source, words);
    }
    return true;
}
#endif

#if CYT_PROVIDER_R5_BLOCKS == 3 && !defined(CYT_PROVIDER_R5_HOST_MODEL)
/* MPU regions 0 and 1 map the 4 KiB RX data page (0x1000) and the RX keep/attribute page
 * (0x2000) as Normal non-cacheable, privileged read-only, execute-never. */
static void mpu_map_rx_normal(void) {
    const uint32_t access = (UINT32_C(1) << 12) | (UINT32_C(5) << 8) | (UINT32_C(1) << 3);
    const uint32_t size_4k_enabled = (UINT32_C(11) << 1) | 1u;
    uint32_t control;
    uint32_t region;
    for (region = 0u; region < 2u; ++region) {
        const uint32_t base = PROVIDER_BASE + UINT32_C(0x1000) * (region + 1u);
        __asm__ volatile("mcr p15, 0, %0, c6, c2, 0" : : "r"(region));
        __asm__ volatile("mcr p15, 0, %0, c6, c1, 0" : : "r"(base));
        __asm__ volatile("mcr p15, 0, %0, c6, c1, 4" : : "r"(access));
        __asm__ volatile("mcr p15, 0, %0, c6, c1, 2" : : "r"(size_4k_enabled));
    }
    __asm__ volatile("mrc p15, 0, %0, c1, c0, 0" : "=r"(control));
    control |= (UINT32_C(1) << 17) | 1u; /* background region, MPU enable */
    __asm__ volatile("dsb sy\n\tmcr p15, 0, %0, c1, c0, 0\n\tisb" : : "r"(control) : "memory");
}
#endif

#if CYT_PROVIDER_R5_BLOCKS == 2
/* LPD DMA channel registers (Versal ADMA, simple mode). */
#define ADMA_BASE UINT32_C(0xffa80000)
#define ADMA_CHANNEL_STRIDE UINT32_C(0x10000)
#define ADMA_CHANNELS 4u
#define ADMA_ISR UINT32_C(0x100)
#define ADMA_IDS UINT32_C(0x10c)
#define ADMA_CTRL0 UINT32_C(0x110)
#define ADMA_DATA_ATTR UINT32_C(0x120)
#define ADMA_SRC_WORD0 UINT32_C(0x128)
#define ADMA_SRC_WORD1 UINT32_C(0x12c)
#define ADMA_SRC_WORD2 UINT32_C(0x130)
#define ADMA_SRC_WORD3 UINT32_C(0x134)
#define ADMA_DST_WORD0 UINT32_C(0x138)
#define ADMA_DST_WORD1 UINT32_C(0x13c)
#define ADMA_DST_WORD2 UINT32_C(0x140)
#define ADMA_DST_WORD3 UINT32_C(0x144)
#define ADMA_CTRL2 UINT32_C(0x200)
#define ADMA_ISR_ALL UINT32_C(0xfff)
#define ADMA_ISR_DONE UINT32_C(0x400)
/* AXI read/write data, descriptor and APB errors. */
#define ADMA_ISR_ERROR UINT32_C(0x3c1)
/* INCR bursts of 16 beats, AxCACHE 2 (non-bufferable: write responses come from the
 * target). This is the reset value, written so that a previous user cannot change it. */
#define ADMA_DATA_ATTR_VALUE ((UINT32_C(1) << 26) | (UINT32_C(2) << 22) | (UINT32_C(0xf) << 14) | \
                              (UINT32_C(1) << 12) | (UINT32_C(2) << 8) | UINT32_C(0xf))
#define ADMA_POLLS UINT32_C(1000000)

static uint32_t adma_register(unsigned channel, uint32_t offset) {
    return ADMA_BASE + channel * ADMA_CHANNEL_STRIDE + offset;
}

/* CYT_PROVIDER_R5_WORDS_DMA=1: cyt_provider_receive_words_start reads its range by DMA on
 * a channel of its own (ADMA_WORDS_CHANNEL), so it can run during a send, whose blocks
 * take channels 0 to 3. */
#ifndef CYT_PROVIDER_R5_WORDS_DMA
#define CYT_PROVIDER_R5_WORDS_DMA 0
#endif
#define ADMA_WORDS_CHANNEL ADMA_CHANNELS
#define ADMA_USED_CHANNELS (ADMA_CHANNELS + (CYT_PROVIDER_R5_WORDS_DMA ? 1u : 0u))

static void adma_initialize(void) {
    unsigned channel;
    for (channel = 0u; channel < ADMA_USED_CHANNELS; ++channel) {
        cyt_r5_bus_write32(adma_register(channel, ADMA_CTRL2), 0u);
        cyt_r5_bus_write32(adma_register(channel, ADMA_IDS), ADMA_ISR_ALL);
        cyt_r5_bus_write32(adma_register(channel, ADMA_ISR), ADMA_ISR_ALL);
        /* Simple mode, read and write, no over-fetch. */
        cyt_r5_bus_write32(adma_register(channel, ADMA_CTRL0), 0u);
        cyt_r5_bus_write32(adma_register(channel, ADMA_DATA_ATTR), ADMA_DATA_ATTR_VALUE);
        cyt_r5_bus_write32(adma_register(channel, ADMA_SRC_WORD1), 0u);
        cyt_r5_bus_write32(adma_register(channel, ADMA_SRC_WORD3), 0u);
        cyt_r5_bus_write32(adma_register(channel, ADMA_DST_WORD1), 0u);
        cyt_r5_bus_write32(adma_register(channel, ADMA_DST_WORD3), 0u);
    }
}

static void adma_start(unsigned channel, uint32_t source, uint32_t target, uint32_t bytes) {
    cyt_r5_bus_write32(adma_register(channel, ADMA_SRC_WORD0), source);
    cyt_r5_bus_write32(adma_register(channel, ADMA_SRC_WORD2), bytes);
    cyt_r5_bus_write32(adma_register(channel, ADMA_DST_WORD0), target);
    cyt_r5_bus_write32(adma_register(channel, ADMA_DST_WORD2), bytes);
    cyt_r5_bus_write32(adma_register(channel, ADMA_CTRL2), 1u);
}

/* Waits for DONE (all write responses taken) and clears the channel status. */
static bool adma_wait(unsigned channel) {
    uint32_t polls;
    for (polls = 0u; polls < ADMA_POLLS; ++polls) {
        const uint32_t status = cyt_r5_bus_read32(adma_register(channel, ADMA_ISR));
        if ((status & (ADMA_ISR_DONE | ADMA_ISR_ERROR)) != 0u) {
            cyt_r5_bus_write32(adma_register(channel, ADMA_ISR), status);
            return (status & ADMA_ISR_ERROR) == 0u;
        }
    }
    cyt_r5_bus_write32(adma_register(channel, ADMA_CTRL2), 0u);
    return false;
}

/* Each block goes to its own channel. The DMA moves an even number of words, so every
 * 64-bit beat into the 32-bit provider boundary has whole words; an odd last word and
 * blocks outside TCM and OCM use single accesses. */
static bool adma_blocks(const struct cyt_provider_block *blocks, size_t count, bool to_provider) {
    bool started[ADMA_CHANNELS] = {false};
    bool ok = true;
    unsigned channel;

    if (count > ADMA_CHANNELS) {
        return false;
    }
    R5_DSB();
    for (channel = 0u; channel < count; ++channel) {
        const struct cyt_provider_block *block = &blocks[channel];
        const uint32_t memory = cyt_r5_dma_address(block->data);
        const uint32_t window = PROVIDER_BASE + block->offset;
        const uint32_t bytes = (uint32_t)(block->words & ~1u) * 4u;
        if (memory == 0u || bytes == 0u) {
            continue;
        }
        if (to_provider) {
            adma_start(channel, memory, window, bytes);
        } else {
            adma_start(channel, window, memory, bytes);
        }
        started[channel] = true;
    }
    for (channel = 0u; channel < count; ++channel) {
        const struct cyt_provider_block *block = &blocks[channel];
        const size_t first = started[channel] ? (block->words & ~1u) : 0u;
        const uint16_t offset = (uint16_t)(block->offset + first * 4u);
        if (to_provider) {
            copy_words_out(offset, block->data + first, block->words - first);
        } else {
            copy_words_in(offset, block->data + first, block->words - first);
        }
    }
    for (channel = 0u; channel < count; ++channel) {
        if (started[channel] && !adma_wait(channel)) {
            ok = false;
        }
    }
    R5_DSB();
    return ok;
}

static bool r5_read_blocks(void *context, const struct cyt_provider_block *blocks, size_t count) {
    (void)context;
    return adma_blocks(blocks, count, false);
}

/* CYT_PROVIDER_R5_RECEIVE_DMA=0: the partial receive reads its blocks synchronously with
 * register blocks (load-multiples) when it finishes, not by DMA. Each DMA channel costs its
 * register writes and status reads, which a short block does not repay. */
#ifndef CYT_PROVIDER_R5_RECEIVE_DMA
#define CYT_PROVIDER_R5_RECEIVE_DMA 1
#endif
#if !CYT_PROVIDER_R5_RECEIVE_DMA
static bool r5_read_register_blocks(void *context, const struct cyt_provider_block *blocks,
                                    size_t count) {
    size_t block;
    for (block = 0u; block < count; ++block) {
        if (!r5_read_registers(context, blocks[block].offset, blocks[block].words,
                               blocks[block].data)) {
            return false;
        }
    }
    return true;
}
#endif

/* Asynchronous reads: the channels of adma_blocks, started without waiting. Finish reads
 * the words the DMA does not move and then waits for every started channel.
 * CYT_PROVIDER_R5_RECEIVE_ARLEN sets the read burst length minus one of these copies (15,
 * as adma_blocks, by default); shorter bursts let other masters' accesses to the same
 * interconnect pass between them. The channel attributes are restored at finish. */
#ifndef CYT_PROVIDER_R5_RECEIVE_ARLEN
#define CYT_PROVIDER_R5_RECEIVE_ARLEN 15
#endif
#define ADMA_RECEIVE_DATA_ATTR                                                       \
    ((ADMA_DATA_ATTR_VALUE & ~(UINT32_C(0xf) << 14)) |                              \
     ((uint32_t)CYT_PROVIDER_R5_RECEIVE_ARLEN << 14))
#if CYT_PROVIDER_R5_RECEIVE_DMA
static bool adma_read_started[ADMA_CHANNELS];


static bool r5_start_read_blocks(void *context, const struct cyt_provider_block *blocks,
                                 size_t count) {
    unsigned channel;
    (void)context;
    if (count > ADMA_CHANNELS) {
        return false;
    }
    R5_DSB();
    for (channel = 0u; channel < ADMA_CHANNELS; ++channel) {
        adma_read_started[channel] = false;
    }
    for (channel = 0u; channel < count; ++channel) {
        const struct cyt_provider_block *block = &blocks[channel];
        const uint32_t memory = cyt_r5_dma_address(block->data);
        const uint32_t bytes = (uint32_t)(block->words & ~1u) * 4u;
        if (memory == 0u || bytes == 0u) {
            continue;
        }
        if (ADMA_RECEIVE_DATA_ATTR != ADMA_DATA_ATTR_VALUE) {
            cyt_r5_bus_write32(adma_register(channel, ADMA_DATA_ATTR), ADMA_RECEIVE_DATA_ATTR);
        }
        adma_start(channel, PROVIDER_BASE + block->offset, memory, bytes);
        adma_read_started[channel] = true;
    }
    return true;
}

static bool r5_finish_read_blocks(void *context, const struct cyt_provider_block *blocks,
                                  size_t count) {
    bool ok = true;
    unsigned channel;
    (void)context;
    if (count > ADMA_CHANNELS) {
        return false;
    }
    for (channel = 0u; channel < count; ++channel) {
        const struct cyt_provider_block *block = &blocks[channel];
        const size_t first = adma_read_started[channel] ? (block->words & ~1u) : 0u;
        copy_words_in((uint16_t)(block->offset + first * 4u), block->data + first,
                      block->words - first);
    }
    for (channel = 0u; channel < count; ++channel) {
        if (adma_read_started[channel] && !adma_wait(channel)) {
            ok = false;
        }
        if (adma_read_started[channel] && ADMA_RECEIVE_DATA_ATTR != ADMA_DATA_ATTR_VALUE) {
            cyt_r5_bus_write32(adma_register(channel, ADMA_DATA_ATTR), ADMA_DATA_ATTR_VALUE);
        }
        adma_read_started[channel] = false;
    }
    R5_DSB();
    return ok;
}
#endif

static bool r5_write_blocks(void *context, const struct cyt_provider_block *blocks, size_t count) {
    (void)context;
    return adma_blocks(blocks, count, true);
}

#if CYT_PROVIDER_R5_WORDS_DMA
static bool adma_words_started;

static bool r5_start_read_words(void *context, const struct cyt_provider_block *block) {
    const uint32_t memory = cyt_r5_dma_address(block->data);
    const uint32_t bytes = (uint32_t)(block->words & ~1u) * 4u;
    (void)context;
    adma_words_started = false;
    if (memory == 0u || bytes == 0u) {
        return true;
    }
    R5_DSB();
    adma_start(ADMA_WORDS_CHANNEL, PROVIDER_BASE + block->offset, memory, bytes);
    adma_words_started = true;
    return true;
}

static bool r5_finish_read_words(void *context, const struct cyt_provider_block *block) {
    const size_t first = adma_words_started ? (block->words & ~1u) : 0u;
    bool ok = true;
    (void)context;
    copy_words_in((uint16_t)(block->offset + first * 4u), block->data + first,
                  block->words - first);
    if (adma_words_started && !adma_wait(ADMA_WORDS_CHANNEL)) {
        ok = false;
    }
    adma_words_started = false;
    R5_DSB();
    return ok;
}
#endif
#endif

void cyt_provider_install_r5_transport(void) {
    const struct cyt_provider_transport transport = {
        .context = (void *)0,
        .read32 = r5_read32,
        .write32 = r5_write32,
        .read_registers = r5_read_registers,
#if R5_BURST_BLOCKS && !defined(CYT_PROVIDER_R5_HOST_MODEL)
        .read_blocks = r5_read_blocks,
        .write_blocks = r5_write_blocks,
#elif CYT_PROVIDER_R5_BLOCKS == 2
        .read_blocks = r5_read_blocks,
        .write_blocks = r5_write_blocks,
#if CYT_PROVIDER_R5_RECEIVE_DMA
        .start_read_blocks = r5_start_read_blocks,
        .finish_read_blocks = r5_finish_read_blocks,
#else
        .finish_read_blocks = r5_read_register_blocks,
#endif
#if CYT_PROVIDER_R5_WORDS_DMA
        .start_read_words = r5_start_read_words,
        .finish_read_words = r5_finish_read_words,
#endif
#endif
    };
#if CYT_PROVIDER_R5_BLOCKS == 2
    adma_initialize();
#elif CYT_PROVIDER_R5_BLOCKS == 3 && !defined(CYT_PROVIDER_R5_HOST_MODEL)
    mpu_map_rx_normal();
#endif
    cyt_provider_install_transport(&transport);
}
