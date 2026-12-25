# Co-processor provider firmware API

This freestanding C API is the processor-side contract for Coyote logical co-processor providers. It discovers and acknowledges binding generations, receives and sends complete packets, accesses the selected application's bounded 64-bit MMIO aperture, and participates in quiesce and fault handling.

`provider.c` is transport independent. `provider_transport_r5.c` supplies the initial polling transport at the Coyote-owned V80 R5 provider window. Consumer firmware supplies its service loop, startup code, linker script, and immutable runtime identity.

With the packet mover, `cyt_provider_send` returns once the pull is requested and the mover reads the buffer later. The buffer must not change until `cyt_provider_send_complete` returns (or the next send or receive returns); `cyt_provider_send_complete` also returns the pull's result.

`cyt_provider_send_prefix` sends a packet whose bytes past a given length are zero. With the mover's short pull (feature bit 5) only the 64-byte beats that hold data are read and the provider sends zeros for the rest; without it, it is `cyt_provider_send`.
