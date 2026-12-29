#ifndef COYOTE_R5_PROVIDER_TRANSPORT_R5_RESUME_H
#define COYOTE_R5_PROVIDER_TRANSPORT_R5_RESUME_H

/* Opt-in recovery of provider reads that the provider fails closed across a transport-epoch step.
 *
 * The V80 R5 provider answers a read with AXI SLVERR when its transport epoch steps between the
 * read's address and data phases (host bind or rebind, deselect, provider abort, management
 * recover). On the Cortex-R5 that SLVERR is a synchronous external data abort on the load. With
 * CYT_PROVIDER_R5_RESUME_EPOCH_SLVERR defined when compiling provider_transport_r5.c, and
 * provider_transport_r5_resume.S assembled and linked, the transport's reads go through
 * cyt_provider_r5_load32 and the firmware's data abort vector enters cyt_provider_r5_data_abort:
 *
 *     data_abort_vector:  b cyt_provider_r5_data_abort
 *     cyt_provider_r5_data_abort_fallback:      @ the firmware's own data abort handler
 *         ...
 *
 * cyt_provider_r5_data_abort resumes only an abort that is all of: taken in ARM state on the
 * load instruction of cyt_provider_r5_load32, a synchronous external abort with SLVERR on a read
 * (DFSR SD=1, WnR=0, FS=0b01000), and DFAR inside the provider window (0x80010000, 64 KiB). It
 * returns to the interrupted mode with cyt_provider_r5_load32 returning 0; the transport reports
 * CYT_PROVIDER_SLVERR and the provider library repeats the read in the new epoch. Every other
 * abort branches to cyt_provider_r5_data_abort_fallback with lr_abt and SPSR_abt as on exception
 * entry and r0, r1 intact; r2, r3 and r12 are clobbered. */

#include <stdint.h>

/* Loads the word at address into *value. Returns 1, or 0 when the load took a provider-window
 * SLVERR and cyt_provider_r5_data_abort resumed it (*value is then unchanged). ARM state. */
uint32_t cyt_provider_r5_load32(uint32_t address, uint32_t *value);

#endif
