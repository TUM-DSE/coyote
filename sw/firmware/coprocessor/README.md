# Co-processor provider firmware API

This freestanding C API is the processor-side contract for Coyote logical co-processor providers. It discovers and acknowledges binding generations, receives and sends complete packets, accesses the selected application's bounded 64-bit MMIO aperture, and participates in quiesce and fault handling.

`provider.c` is transport independent. `provider_transport_r5.c` supplies the initial polling transport at the Coyote-owned V80 R5 provider window. Consumer firmware supplies its service loop, startup code, linker script, and immutable runtime identity.

With the packet mover, `cyt_provider_send` returns once the pull is requested and the mover reads the buffer later. The buffer must not change until `cyt_provider_send_complete` returns (or the next send or receive returns); `cyt_provider_send_complete` also returns the pull's result.

## Reads across a transport-epoch step (R5, opt-in)

The provider fails a read closed with AXI SLVERR when its transport epoch steps between the read's address and data phases. A host bind or rebind, a deselect, a provider abort and a management recover step the epoch. Provider register reads have no side effects, so such a read can simply be repeated. A transport reports the failure through the optional `read_error` hook of `struct cyt_provider_transport`: `CYT_PROVIDER_SLVERR` for an epoch step, `CYT_PROVIDER_BUS_ERROR` otherwise. The library then repeats the read once in the new epoch and returns `CYT_PROVIDER_SLVERR` if it fails again. Without the hook every failed read remains `CYT_PROVIDER_BUS_ERROR`.

On the Cortex-R5 the SLVERR arrives as a synchronous external data abort on the load, not as a value. A firmware that polls the provider while the host binds (every firmware waiting for its first binding does) traps with DFAR in the provider window and DFSR `0x1008`. To recover instead:

1. compile `provider_transport_r5.c` with `-DCYT_PROVIDER_R5_RESUME_EPOCH_SLVERR`, and assemble and link `provider_transport_r5_resume.S`;
2. point the data abort vector at `cyt_provider_r5_data_abort`, and name the firmware's own data abort handler `cyt_provider_r5_data_abort_fallback`.

`cyt_provider_r5_data_abort` resumes only an abort that meets all of these conditions:

- it was taken in ARM state on the load instruction of `cyt_provider_r5_load32`;
- DFSR is SD=1, WnR=0, FS=0b01000;
- DFAR is in the 64 KiB provider window.

In that case `cyt_provider_r5_load32` returns 0 in the interrupted mode. Any other abort reaches the fallback with `lr_abt`, `SPSR_abt`, `r0` and `r1` as on exception entry; `r2`, `r3` and `r12` are clobbered. `tests/coprocessor_ports/r5-epoch-resume-check.nix` checks this on a Unicorn Cortex-R5 model, and `firmware_provider_test.c` checks the library's repeat.

Build options for the mover: `CYT_PROVIDER_MOVER_STATUS_POLL` waits for a push or a pull on the mover status register instead of polling local memory, so the core does not compete with the mover for the TCM while it waits. `CYT_PROVIDER_MOVER_TIMING` (measurement only) records the push and pull cycles in `cyt_provider_mover_timing` and makes the send wait for its pull.
