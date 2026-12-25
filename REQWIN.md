# R5 provider posted request window

Opt-in alternative to the host DMA request path for small requests on the R5 provider packet mover.
Branch `feat/r5-provider-request-window`, based on `feat/r5-provider-pl-mover` (9ae59e8a).

## Scope of this change

- `hw/hdl/coprocessor/r5_request_window.sv`: the window (new, instantiated only by a parent with
  `REQUEST_WINDOW` set).
- `hw/hdl/coprocessor/r5_packet_queue_provider.sv`: parameter `REQUEST_WINDOW` (default 0) that sets feature
  bit 3 (`REG_PROVIDER_FEATURES` 0x158). Nothing else changes.
- `sw/include/coyote/cRequestWindow.hpp`: host send helper.
- `hw/tests/r5_request_window_tb.sv` and flake check `request-window-rtl`.

Not in this change: shell/BD wiring of a host BAR path into the window, the driver or cThread mapping of the
window, and any Vivado run. The window is not connected in `r5_coprocessor_provider_stack.sv` or the static
or shell templates, so the shipped images do not change.

## Address map

Byte offsets from the window base (4 KB reserved; everything not listed is DECERR):

| Offset | Access | Meaning |
|---|---|---|
| 0x000 + 64·i, i = 0..15 | write, 64 B, all bytes strobed | data beat i of the request, 64-byte aligned |
| 0x400 | write | doorbell: `[12:0]` request bytes (1..1024), `[21:16]` stream ID |

An 808 B request is 13 beats (beat 12 carries 40 valid bytes). A 112 B request is 2 beats.

## Ordering

1. The host writes the beats as write-combining stores (AVX-512 in `sendRequestWindow`), in any order.
2. `sfence` flushes the write-combining buffers.
3. The doorbell write. The window accepts it only if the written beats are exactly the beats the byte count
   needs (bitmap equality). A doorbell that arrives before all data is refused (SLVERR) and the beats written
   so far are discarded. The window therefore does not depend on PCIe write order alone: a late beat cannot be
   pushed as stale data.
4. The window streams the packet into `s_axis_request` (512-bit beats, `tkeep` from the byte count, `tlast` on
   the final beat, stream ID from the doorbell). The packet queue and the mover then push it into R5 TCM as
   they do for H2C data: same descriptor, same token, same pop.

## Request validation and padding

The window does not validate content. It only builds `tkeep` from the doorbell byte count, so the packet
queue's existing keep and `tlast` checks see the same stream as the H2C path. Bytes past the byte count in the
last beat are not kept, so host padding is not copied. Generation, length limits and the mover's range checks
are unchanged.

## Backpressure

The window holds one packet. While a request is streaming (`busy`), `AWREADY` and `WREADY` are low, so the next
host write waits until the packet queue has taken every beat. The queue stops taking beats when it has no room,
which happens when R5 has not consumed earlier packets. Over PCIe this is flow control on the posted writes: the
write-combining buffers fill and the host stalls. Nothing is overwritten, and no timeout exists in the window.

## Errors

| Case | Response | State |
|---|---|---|
| Out of range (offset ≥ 0x400 except the doorbell), or doorbell at 0x400 + 4 or beyond | DECERR | none |
| Data beat misaligned, or not all 64 strobes set | SLVERR | none |
| Doorbell with zero bytes, more than 1024 bytes, or beats not equal to the byte count | SLVERR | written beats discarded |

**Open gap:** PCIe posted writes return no status to the CPU, so the host cannot see B responses. A sticky error
status readable through the provider window is needed before the host can act on a refused request. It is not
implemented here.

## Feature bit

`REG_PROVIDER_FEATURES` (0x158) bit 3 is set when the queue is built with `REQUEST_WINDOW=1`. Default builds read
`0x8000_0007` (or `0x8000_0003` without the mover), unchanged.

## Feature off

With `REQUEST_WINDOW=0` (default) the window is not instantiated, the feature word is unchanged, and the request
stream comes only from the H2C path. The parameter adds no logic to the queue. `r5_provider_mover_tb` and
`r5_packet_queue_provider_tb` run unchanged and pass (flake check `provider-rtl`).

## Host helper

`sw/include/coyote/cRequestWindow.hpp`: `coyote::sendRequestWindow(window, data, bytes, streamId)` writes the
beats (AVX-512 stores when `__AVX512F__`), flushes, then rings the doorbell. It needs a write-combining mapping of
the window, which no driver or cThread path provides yet.

## Simulation

`r5_request_window_tb` (Verilator, flake check `request-window-rtl`): the window drives the packet queue and the
mover, and the mover writes to a TCM model with random-free single-outstanding AXI.

| Case | Result |
|---|---|
| d9 808 B, 13 beats in order, byte-exact in TCM, sentinel after the end untouched, descriptor length 808 | PASS |
| d3 112 B, 2 beats written in reverse order, byte-exact | PASS |
| Back-to-back: 808 B then 112 B queued before the push, both land in order, token advances | PASS |
| Early doorbell (beat 12 missing): SLVERR, nothing pushed for 300 cycles, rewritten request lands | PASS |
| DECERR at 0x800 and 0x410, SLVERR at misaligned, partial-strobe and zero-length doorbell, next request lands | PASS |
| `REQUEST_WINDOW=0`: feature bit 3 clear, direct request stream lands byte-exact | PASS |

Host helper: `sendRequestWindow` checked on a host buffer (808 B, 112 B, 64 B, 1024 B, bytes and doorbell word;
rejects 0 and 1025 B); compiled with `-Wall -Wextra -Werror` with and without `-mavx512f`.

Not measured: cycles on the real shell, the BAR path, and the write-combining behaviour of the host.

## Projection (µs, d9 808 B, not measured on hardware)

Removed: the H2C request path, which is the QDMA descriptor fetch plus two PCIe read round trips for 808 B,
estimated at 1.8–2.2 µs (earlier estimate, not re-measured).

Added:
- one-way latency of the last posted write (beat 12 plus the doorbell) from the host to the card: about 0.5–0.6 µs
  (assumed; a PCIe posted write is one way, a read is a round trip);
- window streaming, 13 beats at one beat per cycle plus the doorbell: about 16 cycles at 250 MHz, 0.06 µs;
- unchanged push into TCM.

Net saving: 1.8–2.2 − (0.5–0.6 + 0.06) ≈ **1.2–1.6 µs** on the d9 request (in line with the 1.2–1.7 µs
projection). The result depends on the posted-write latency and on the host write-combining cost, neither of
which was measured. Rose access was not used.

## Next actions

1. Confirm the shell carries a 512-bit single-beat write from the host BAR to the vFPGA/provider without a split.
2. Add a sticky window error status and a host read path for it.
3. Add the driver or cThread write-combining mapping and wire the window into the provider stack behind a
   build flag.
4. Measure the posted path on rose (only with authorization).
