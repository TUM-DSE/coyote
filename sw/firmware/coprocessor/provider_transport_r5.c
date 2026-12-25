#include "provider_internal.h"

#include <stdint.h>

#define PROVIDER_BASE UINT32_C(0x80010000)

/* Packet block copies (CYT_PROVIDER_R5_BLOCKS):
 *   0  one load or store per word (default)
 *   1  LDM/STM of eight words, so the core issues one AXI burst per eight words
 *   2  LPD DMA (ADMA) channels copy large blocks between TCM and the provider window;
 *      small blocks use the core bursts of 1. Channels 4 to 7 also fill the window
 *      with constant words in the background (write-only mode).
 *   3  as 1, with the RX data and keep/attribute pages mapped Normal non-cacheable by
 *      the MPU (the background region keeps the default map elsewhere)
 * The provider window is reached through a 32-bit AXI4-Lite boundary that splits a
 * burst into single-word accesses, so a burst saves the round trips between the core
 * and the PL, not the provider accesses. Register reads have no side effects. */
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

#if CYT_PROVIDER_R5_BLOCKS != 0
/* Copies a block with the core. Bursts (LDM/STM of eight registers) start on an 8-byte
 * window boundary, so every 64-bit beat carries two whole words; a leading odd word and
 * the remainder use single accesses. */
static void cpu_copy(const struct cyt_provider_block *block, bool to_provider) {
    uint32_t address = PROVIDER_BASE + block->offset;
    uint32_t *data = block->data;
    size_t words = block->words;
#ifndef CYT_PROVIDER_R5_HOST_MODEL
    if ((address & 4u) != 0u && words != 0u) {
        if (to_provider) {
            cyt_r5_bus_write32(address, *data);
        } else {
            *data = cyt_r5_bus_read32(address);
        }
        address += 4u;
        ++data;
        --words;
    }
    for (; words >= 8u; words -= 8u, address += 32u, data += 8) {
        if (to_provider) {
            __asm__ volatile("ldm %0, {r4-r10, r12}\n\tstm %1, {r4-r10, r12}"
                             :
                             : "r"(data), "r"(address)
                             : "r4", "r5", "r6", "r7", "r8", "r9", "r10", "r12", "memory");
        } else {
            __asm__ volatile("ldm %0, {r4-r10, r12}\n\tstm %1, {r4-r10, r12}"
                             :
                             : "r"(address), "r"(data)
                             : "r4", "r5", "r6", "r7", "r8", "r9", "r10", "r12", "memory");
        }
    }
#endif
    for (; words != 0u; --words, address += 4u, ++data) {
        if (to_provider) {
            cyt_r5_bus_write32(address, *data);
        } else {
            *data = cyt_r5_bus_read32(address);
        }
    }
}
#endif

#define R5_BURST_BLOCKS (CYT_PROVIDER_R5_BLOCKS == 1 || CYT_PROVIDER_R5_BLOCKS == 3)

#if R5_BURST_BLOCKS
static bool r5_read_blocks(void *context, const struct cyt_provider_block *blocks, size_t count) {
    size_t block;
    (void)context;
    R5_DSB();
    for (block = 0u; block < count; ++block) {
        cpu_copy(&blocks[block], false);
    }
    R5_DSB();
    return true;
}

static bool r5_write_blocks(void *context, const struct cyt_provider_block *blocks, size_t count) {
    size_t block;
    (void)context;
    for (block = 0u; block < count; ++block) {
        cpu_copy(&blocks[block], true);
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
#define ADMA_FILL_CHANNEL0 4u
#define ADMA_FILL_CHANNELS 4u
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
#define ADMA_WR_ONLY_WORD0 UINT32_C(0x148)
#define ADMA_CTRL0_WRITE_ONLY UINT32_C(0x10)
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
/* Smaller blocks cost less as core bursts than as a DMA set-up and completion poll. */
#ifndef CYT_PROVIDER_R5_ADMA_MIN_WORDS
#define CYT_PROVIDER_R5_ADMA_MIN_WORDS 32u
#endif

static uint32_t adma_register(unsigned channel, uint32_t offset) {
    return ADMA_BASE + channel * ADMA_CHANNEL_STRIDE + offset;
}

/* Background fills: the part of each fill left to issue, and whether its channel runs. */
struct adma_fill {
    uint32_t window;
    uint32_t words;
    uint32_t value;
    bool running;
};
static struct adma_fill adma_fills[ADMA_FILL_CHANNELS];
static bool adma_fills_ok;

static void adma_initialize(void) {
    unsigned channel;
    for (channel = 0u; channel < ADMA_FILL_CHANNELS; ++channel) {
        adma_fills[channel] = (struct adma_fill){0u, 0u, 0u, false};
    }
    adma_fills_ok = true;
    for (channel = 0u; channel < ADMA_FILL_CHANNEL0 + ADMA_FILL_CHANNELS; ++channel) {
        cyt_r5_bus_write32(adma_register(channel, ADMA_CTRL2), 0u);
        cyt_r5_bus_write32(adma_register(channel, ADMA_IDS), ADMA_ISR_ALL);
        cyt_r5_bus_write32(adma_register(channel, ADMA_ISR), ADMA_ISR_ALL);
        /* Simple mode, no over-fetch: read and write on the copy channels, write-only on
         * the fill channels. */
        cyt_r5_bus_write32(adma_register(channel, ADMA_CTRL0),
                           channel >= ADMA_FILL_CHANNEL0 ? ADMA_CTRL0_WRITE_ONLY : 0u);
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

/* Blocks of at least CYT_PROVIDER_R5_ADMA_MIN_WORDS words in TCM or OCM go to the DMA, up
 * to one per channel at a time; the core copies the others while the DMA runs. The DMA
 * starts on an 8-byte window boundary and moves an even number of words, so every 64-bit
 * beat into the 32-bit provider boundary has whole words; the core copies the words
 * before and after that span. */
static bool adma_blocks(const struct cyt_provider_block *blocks, size_t count, bool to_provider) {
    size_t next = 0u;
    bool ok = true;

    R5_DSB();
    while (next < count) {
        unsigned channels = 0u;
        unsigned channel;
        for (; next < count && channels < ADMA_CHANNELS; ++next) {
            const struct cyt_provider_block *block = &blocks[next];
            const size_t head = (block->offset & 4u) != 0u ? 1u : 0u;
            const size_t span = block->words > head ? (block->words - head) & ~(size_t)1u : 0u;
            const uint32_t memory =
                span >= CYT_PROVIDER_R5_ADMA_MIN_WORDS ? cyt_r5_dma_address(block->data + head) : 0u;
            const uint32_t window = PROVIDER_BASE + block->offset + (uint32_t)head * 4u;
            struct cyt_provider_block rest;
            if (memory == 0u) {
                cpu_copy(block, to_provider);
                continue;
            }
            if (to_provider) {
                adma_start(channels, memory, window, (uint32_t)span * 4u);
            } else {
                adma_start(channels, window, memory, (uint32_t)span * 4u);
            }
            ++channels;
            rest = (struct cyt_provider_block){block->offset, (uint16_t)head, block->data};
            cpu_copy(&rest, to_provider);
            rest = (struct cyt_provider_block){
                (uint16_t)(block->offset + (head + span) * 4u),
                (uint16_t)(block->words - head - span), block->data + head + span};
            cpu_copy(&rest, to_provider);
        }
        for (channel = 0u; channel < channels; ++channel) {
            if (!adma_wait(channel)) {
                ok = false;
            }
        }
    }
    R5_DSB();
    return ok;
}

/* A fill moves CYT_PROVIDER_R5_FILL_CHUNK_WORDS words per step while the provider waits for
 * a request, so a request that arrives meanwhile queues behind at most one chunk per
 * fill; the rest goes in one transfer once the request has been read. 0 holds every fill
 * until then. */
#ifndef CYT_PROVIDER_R5_FILL_CHUNK_WORDS
#define CYT_PROVIDER_R5_FILL_CHUNK_WORDS 32u
#endif

/* 1: the core writes each fill at once with STM bursts of eight words (eight registers
 * holding the value, no source buffer) instead of the DMA write-only mode. */
#ifndef CYT_PROVIDER_R5_FILL_CPU
#define CYT_PROVIDER_R5_FILL_CPU 0
#endif

static void cpu_fill(uint32_t address, size_t words, uint32_t value) {
#ifndef CYT_PROVIDER_R5_HOST_MODEL
    if ((address & 4u) != 0u && words != 0u) {
        cyt_r5_bus_write32(address, value);
        address += 4u;
        --words;
    }
    for (; words >= 8u; words -= 8u, address += 32u) {
        __asm__ volatile("mov r4, %0\n\tmov r5, %0\n\tmov r6, %0\n\tmov r7, %0\n\t"
                         "mov r8, %0\n\tmov r9, %0\n\tmov r10, %0\n\tmov r12, %0\n\t"
                         "stm %1, {r4-r10, r12}"
                         :
                         : "r"(value), "r"(address)
                         : "r4", "r5", "r6", "r7", "r8", "r9", "r10", "r12", "memory");
    }
#endif
    for (; words != 0u; --words, address += 4u) {
        cyt_r5_bus_write32(address, value);
    }
}

/* Each fill goes to its own fill channel. The DMA part starts on an 8-byte window
 * boundary and has an even word count; the core writes the words before and after it. */
static bool r5_fill_start(void *context, const struct cyt_provider_fill *fills, size_t count) {
    size_t index;
    (void)context;
    if (CYT_PROVIDER_R5_FILL_CPU) {
        for (index = 0u; index < count; ++index) {
            cpu_fill(PROVIDER_BASE + fills[index].offset, fills[index].words, fills[index].value);
        }
        adma_fills_ok = true;
        return true;
    }
    if (count > ADMA_FILL_CHANNELS) {
        return false;
    }
    for (index = 0u; index < ADMA_FILL_CHANNELS; ++index) {
        if (adma_fills[index].running || adma_fills[index].words != 0u) {
            return false;
        }
    }
    adma_fills_ok = true;
    for (index = 0u; index < count; ++index) {
        const struct cyt_provider_fill *fill = &fills[index];
        const size_t head = (fill->offset & 4u) != 0u ? 1u : 0u;
        const size_t span = fill->words > head ? (fill->words - head) & ~(size_t)1u : 0u;
        size_t word;
        unsigned lane;
        for (word = 0u; word < fill->words; ++word) {
            if (word < head || word >= head + span) {
                cyt_r5_bus_write32(PROVIDER_BASE + fill->offset + (uint32_t)word * 4u, fill->value);
            }
        }
        for (lane = 0u; lane < 4u; ++lane) {
            cyt_r5_bus_write32(adma_register(ADMA_FILL_CHANNEL0 + (unsigned)index,
                                             ADMA_WR_ONLY_WORD0 + lane * 4u),
                               fill->value);
        }
        adma_fills[index] = (struct adma_fill){
            PROVIDER_BASE + fill->offset + (uint32_t)head * 4u, (uint32_t)span, fill->value, false};
    }
    return true;
}

static bool r5_fill_advance(void *context, bool all) {
    unsigned index;
    bool outstanding = false;
    (void)context;
    for (index = 0u; index < ADMA_FILL_CHANNELS; ++index) {
        struct adma_fill *fill = &adma_fills[index];
        const unsigned channel = ADMA_FILL_CHANNEL0 + index;
        uint32_t words;
        if (fill->running) {
            const uint32_t status = cyt_r5_bus_read32(adma_register(channel, ADMA_ISR));
            if ((status & (ADMA_ISR_DONE | ADMA_ISR_ERROR)) == 0u) {
                continue;
            }
            cyt_r5_bus_write32(adma_register(channel, ADMA_ISR), status);
            adma_fills_ok = adma_fills_ok && (status & ADMA_ISR_ERROR) == 0u;
            fill->running = false;
        }
        if (all) {
            words = fill->words;
        } else if (CYT_PROVIDER_R5_FILL_CHUNK_WORDS == 0u) {
            words = 0u;
        } else {
            words = fill->words > CYT_PROVIDER_R5_FILL_CHUNK_WORDS
                        ? CYT_PROVIDER_R5_FILL_CHUNK_WORDS : fill->words;
        }
        if (words != 0u) {
            R5_DSB();
            adma_start(channel, 0u, fill->window, words * 4u);
            fill->window += words * 4u;
            fill->words -= words;
            fill->running = true;
        }
        outstanding = outstanding || fill->running || fill->words != 0u;
    }
    return outstanding;
}

static bool r5_fill_wait(void *context) {
    unsigned index;
    bool busy = true;
    (void)context;
    while (busy) {
        busy = false;
        r5_fill_advance(context, true);
        for (index = 0u; index < ADMA_FILL_CHANNELS; ++index) {
            if (adma_fills[index].running) {
                adma_fills_ok = adma_wait(ADMA_FILL_CHANNEL0 + index) && adma_fills_ok;
                adma_fills[index].running = false;
            }
            busy = busy || adma_fills[index].words != 0u;
        }
    }
    R5_DSB();
    return adma_fills_ok;
}

/* 0 copies received packets with core bursts, so they do not share the DMA with fills. */
#ifndef CYT_PROVIDER_R5_RX_DMA
#define CYT_PROVIDER_R5_RX_DMA 1
#endif

static bool r5_read_blocks(void *context, const struct cyt_provider_block *blocks, size_t count) {
    size_t block;
    (void)context;
    if (CYT_PROVIDER_R5_RX_DMA) {
        return adma_blocks(blocks, count, false);
    }
    R5_DSB();
    for (block = 0u; block < count; ++block) {
        cpu_copy(&blocks[block], false);
    }
    R5_DSB();
    return true;
}

static bool r5_write_blocks(void *context, const struct cyt_provider_block *blocks, size_t count) {
    (void)context;
    return adma_blocks(blocks, count, true);
}
#endif

void cyt_provider_install_r5_transport(void) {
    const struct cyt_provider_transport transport = {
        .context = (void *)0,
        .read32 = r5_read32,
        .write32 = r5_write32,
#if R5_BURST_BLOCKS
        .read_blocks = r5_read_blocks,
        .write_blocks = r5_write_blocks,
#elif CYT_PROVIDER_R5_BLOCKS == 2
        .read_blocks = r5_read_blocks,
        .write_blocks = r5_write_blocks,
        .fill_start = r5_fill_start,
        .fill_advance = r5_fill_advance,
        .fill_wait = r5_fill_wait,
#endif
    };
#if CYT_PROVIDER_R5_BLOCKS == 2
    adma_initialize();
#elif CYT_PROVIDER_R5_BLOCKS == 3 && !defined(CYT_PROVIDER_R5_HOST_MODEL)
    mpu_map_rx_normal();
#endif
    cyt_provider_install_transport(&transport);
}
