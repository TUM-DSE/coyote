/* Vector table and call sites for r5_epoch_resume_test.py (ARM, linked at 0). */
    .syntax unified
    .arm
    .section .vectors, "ax", %progbits
    .global _start
_start:
    b       .                       /* reset: the test sets PC itself */
    b       .                       /* undefined */
    b       .                       /* svc */
    b       .                       /* prefetch abort */
    b       cyt_provider_r5_data_abort
    b       .
    b       .
    b       .

    .text
    .global test_call               /* r0 = address, r1 = &value */
test_call:
    bl      cyt_provider_r5_load32
    .global test_done
test_done:
    b       test_done

    .global test_other_load         /* a provider load outside the transport: must trap */
test_other_load:
    ldr     r2, [r0]
    b       test_done

    .global cyt_provider_r5_data_abort_fallback
cyt_provider_r5_data_abort_fallback:
    .global test_trapped
test_trapped:
    b       test_trapped
