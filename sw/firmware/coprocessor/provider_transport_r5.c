#include "provider_internal.h"

#include <stdint.h>

#define PROVIDER_BASE UINT32_C(0x80010000)

/* The provider is an AXI4-Lite slave. Stores are posted: the core does not wait for
 * the write response, and the provider sees them in program order (one master, same
 * channel). AXI does not order a read against an earlier write on another channel, so
 * every load first waits for all earlier stores to complete (DSB). Commit, pop and
 * submit writes are therefore completed before the read that follows them. */
static bool r5_read32(void *context, uint16_t offset, uint32_t *value) {
    (void)context;
    __asm__ volatile("dsb sy" ::: "memory");
    *value = *(volatile uint32_t *)(uintptr_t)(PROVIDER_BASE + offset);
    __asm__ volatile("dmb sy" ::: "memory");
    return true;
}

static bool r5_write32(void *context, uint16_t offset, uint32_t value) {
    (void)context;
    *(volatile uint32_t *)(uintptr_t)(PROVIDER_BASE + offset) = value;
    return true;
}

void cyt_provider_install_r5_transport(void) {
    const struct cyt_provider_transport transport = {
        .context = (void *)0,
        .read32 = r5_read32,
        .write32 = r5_write32,
    };
    cyt_provider_install_transport(&transport);
}
