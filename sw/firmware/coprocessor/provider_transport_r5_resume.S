/* Opt-in recovery of provider-window reads failed closed across a transport-epoch step
 * (provider_transport_r5_resume.h). ARM state, Cortex-R5. */

    .syntax unified
    .arm

    .section .text.cyt_provider_r5_load32, "ax", %progbits
    .global cyt_provider_r5_load32
    .type cyt_provider_r5_load32, %function
/* uint32_t cyt_provider_r5_load32(uint32_t address, uint32_t *value) */
cyt_provider_r5_load32:
    .global cyt_provider_r5_load32_access
cyt_provider_r5_load32_access:
    ldr     r2, [r0]            /* the only instruction cyt_provider_r5_data_abort resumes */
    str     r2, [r1]
    mov     r0, #1
    bx      lr
    .global cyt_provider_r5_load32_resume
cyt_provider_r5_load32_resume:
    mov     r0, #0              /* resumed after a provider-window SLVERR */
    bx      lr
    .size cyt_provider_r5_load32, . - cyt_provider_r5_load32

    .section .text.cyt_provider_r5_data_abort, "ax", %progbits
    .global cyt_provider_r5_data_abort
    .type cyt_provider_r5_data_abort, %function
/* Data abort entry (abort mode, lr_abt = faulting instruction + 8). Uses r2, r3, r12 only. */
cyt_provider_r5_data_abort:
    sub     r12, lr, #8
    ldr     r3, =cyt_provider_r5_load32_access
    cmp     r12, r3
    bne     1f
    mrs     r3, spsr
    tst     r3, #0x20           /* the load runs in ARM state */
    bne     1f
    mrc     p15, 0, r3, c5, c0, 0   /* DFSR */
    movw    r12, #0x1c0f        /* SD, WnR, FS[4], FS[3:0] */
    and     r3, r3, r12
    movw    r12, #0x1008        /* SLVERR, read, synchronous external abort */
    cmp     r3, r12
    bne     1f
    mrc     p15, 0, r3, c6, c0, 0   /* DFAR */
    ldr     r12, =0x80010000    /* provider window */
    sub     r3, r3, r12
    cmp     r3, #0x10000
    bhs     1f
    ldr     lr, =cyt_provider_r5_load32_resume
    movs    pc, lr              /* back to the interrupted mode; CPSR from SPSR_abt */
1:
    b       cyt_provider_r5_data_abort_fallback
    .ltorg
    .size cyt_provider_r5_data_abort, . - cyt_provider_r5_data_abort
