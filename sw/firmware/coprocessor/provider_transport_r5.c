#include "provider_internal.h"

#include <stdint.h>

#define PROVIDER_BASE UINT32_C(0x80010000)
#define TCM_GLOBAL_BASE UINT32_C(0xffe00000)
#define OCM_BASE UINT32_C(0xfffc0000)

/* The provider is an AXI4-Lite slave. Stores are posted: the core does not wait for
 * the write response, and the provider sees them in program order (one master, same
 * channel). AXI does not order a read against an earlier write on another channel, so
 * every load first waits for all earlier stores to complete (DSB). Commit, pop and
 * submit writes are therefore completed before the read that follows them. */
#if defined(CYT_PROVIDER_R5_RESUME_EPOCH_SLVERR)
#include "provider_transport_r5_resume.h"

/* The provider fails a read closed (SLVERR) when its transport epoch steps between the read's
 * address and data phases, which a host bind does. The R5 takes that SLVERR as a synchronous data
 * abort; cyt_provider_r5_data_abort (provider_transport_r5_resume.S) resumes it at the load's
 * failure return, and the library repeats the read in the new epoch. */
/* Set by a resumed load, cleared when reported. Zero-initialized (.bss): R5 images may
 * forbid initialized writable data. */
static bool r5_last_read_slverr;

static bool r5_read32(void *context, uint16_t offset, uint32_t *value) {
    (void)context;
    __asm__ volatile("dsb sy" ::: "memory");
    if (cyt_provider_r5_load32(PROVIDER_BASE + offset, value) == 0u) {
        r5_last_read_slverr = true;
        return false;
    }
    __asm__ volatile("dmb sy" ::: "memory");
    return true;
}

static enum cyt_provider_result r5_read_error(void *context) {
    const bool slverr = r5_last_read_slverr;
    (void)context;
    r5_last_read_slverr = false;
    return slverr ? CYT_PROVIDER_SLVERR : CYT_PROVIDER_BUS_ERROR;
}
#else
static bool r5_read32(void *context, uint16_t offset, uint32_t *value) {
    (void)context;
    __asm__ volatile("dsb sy" ::: "memory");
    *value = *(volatile uint32_t *)(uintptr_t)(PROVIDER_BASE + offset);
    __asm__ volatile("dmb sy" ::: "memory");
    return true;
}
#endif

static bool r5_write32(void *context, uint16_t offset, uint32_t value) {
    (void)context;
    *(volatile uint32_t *)(uintptr_t)(PROVIDER_BASE + offset) = value;
    return true;
}

/* R5-0 ATCM (local 0x0) and BTCM (local 0x20000) appear to other masters at the
 * global TCM base plus the local address; OCM has one address for everyone. */
static uint32_t r5_bus_address(void *context, const volatile void *local, size_t bytes) {
    const uint32_t address = (uint32_t)(uintptr_t)local;
    (void)context;
    if ((address < UINT32_C(0x10000) && bytes <= UINT32_C(0x10000) - address) ||
        (address >= UINT32_C(0x20000) && address < UINT32_C(0x30000) &&
         bytes <= UINT32_C(0x30000) - address)) {
        return TCM_GLOBAL_BASE + address;
    }
    if (address >= OCM_BASE && bytes != 0u && bytes - 1u <= UINT32_C(0xffffffff) - address) {
        return address;
    }
    return 0u;
}

/* Orders local memory accesses against the provider accesses that follow. */
static void r5_memory_barrier(void *context) {
    (void)context;
    __asm__ volatile("dmb sy" ::: "memory");
}

void cyt_provider_install_r5_transport(void) {
    const struct cyt_provider_transport transport = {
        .context = (void *)0,
        .read32 = r5_read32,
        .write32 = r5_write32,
        .bus_address = r5_bus_address,
        .memory_barrier = r5_memory_barrier,
#if defined(CYT_PROVIDER_R5_RESUME_EPOCH_SLVERR)
        .read_error = r5_read_error,
#endif
    };
    cyt_provider_install_transport(&transport);
}
