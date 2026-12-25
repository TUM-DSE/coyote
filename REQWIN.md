# R5 provider posted request window

Opt-in alternative to the host DMA request path for small requests on the R5 provider packet mover.
Branch `feat/r5-provider-request-window`, based on `feat/r5-provider-pl-mover` (9ae59e8a).

## Scope of this change

Branch `feat/r5-provider-request-window`, based on `feat/r5-provider-pl-mover` (9ae59e8a).

- `hw/hdl/coprocessor/r5_request_window.sv`: the window, parameterised by host width (512 or 64).
- `hw/hdl/coprocessor/r5_packet_queue_provider.sv`: `REQUEST_WINDOW` (default 0) instantiates the window
  inside the queue, adds the window's host ports with defaults, feature bit 4, and the error registers 0x1e0–0x1e8.
- `hw/hdl/coprocessor/r5_coprocessor_provider_stack.sv`: passes `REQUEST_WINDOW` and the window ports through.
- `driver/include/coyote_defs.h`, `driver/src/vfpga/vfpga_ops.c`: `MMAP_CTRL_WC` (0x5), a write-combining view of
  the vFPGA user CSR region. The default `MMAP_CTRL` mapping is unchanged.
- `sw/include/coyote/cDefs.hpp`: `MMAP_CTRL_WC`.
- `sw/include/coyote/cRequestWindow.hpp`: `mapRequestWindow(fd, offset)` (write-combining map) and
  `sendRequestWindow(window, data, bytes, streamId)`.
- `hw/tests/r5_request_window_tb.sv` and flake check `request-window-rtl`.

Not done, and why:
- **Shell route.** Nothing in the dynamic or static layer carries a host AXI path to the provider stack.
  The vFPGA `axi_ctrl` is owned by user logic, and the provider control is driven by the R5 side. The window's
  host ports are therefore unconnected in `dynamic_top_tmplt.txt`. Connecting them needs a BD/shell change that
  cannot be validated offline.
- **Config switch.** No template switch is added. Setting `REQUEST_WINDOW=1` in an image disables the H2C
  request stream for that provider, so the switch must not be enabled until the shell route exists.
- **Bridge side.** The micro-blossom exchange and QShell host code are in other repositories and need the
  window's host mapping first. Nothing is changed there.

## Feature bits

`REG_PROVIDER_FEATURES` (0x158) bit map, from the pl-mover, summary and status-fault branches:

| Bit | Meaning | Where |
|---|---|---|
| 31 | `PRESENT`: the word is a feature word | all |
| 0 | `TX_DEFAULTS` | tx-defaults branches |
| 1 | `RX_NONZERO_BEATS` | all with the feature word |
| 2 | `MOVER` (`EN_V80_R5_PROVIDER_MOVER`) | feat/r5-provider-pl-mover and later |
| 3 | `MOVER_RX_SUMMARY` (`EN_V80_R5_PROVIDER_MOVER_SUMMARY`, f51d2dc2) | r5-mover-request-summary, r5-provider-mover-summary-fw, r5-provider-pl-mover-summary |
| 4 | `REQUEST_WINDOW` (this change) | feat/r5-provider-request-window |

Bit 8 (`TX_DEFAULTS_ENABLE`) lives in `REG_TX_DEFAULTS`, not in the features word. The window took bit 4 because
bit 3 is the summary feature.

## Address map

Byte offsets from the window base (4 KB reserved; everything not listed is DECERR). The window holds one
request of up to 16 beats (1 KB); a larger request is refused.

| Offset | Access | Meaning |
|---|---|---|
| 0x000 + 64·i, i = 0..15 | write, 64 B beat i | data beat i, 64-byte aligned |
| 0x000 + 64·i + 8·w (64-bit host) | write, 8 B word w of beat i, 8 B aligned | split beat |
| 0x400 | write | doorbell: `[12:0]` request bytes (1..1024), `[21:16]` stream ID |

Provider registers (16-bit offsets in the provider window, read only when the feature bit is set):

| Offset | Access | Meaning |
|---|---|---|
| 0x1e0 | R | `[8]` sticky error, `[1:0]` last error response (SLVERR 2, DECERR 3) |
| 0x1e0 | W | clear: resets the sticky flag and the count (any value) |
| 0x1e4 | R | count of refused writes and doorbells since the last clear (saturates) |
| 0x1e8 | R | the last refused doorbell word (`[12:0]` bytes, `[21:16]` stream ID) |

The last response and the last doorbell word stay until the next error. A write to 0x1e0 clears only the
sticky flag and the count.

Host width: the vFPGA control interface (`axi_ctrl`, `AXIL_DATA_BITS` 64 in `lynx_pkg_tmplt.txt`) is 64-bit
AXI4-Lite, so one 64 B posted write does not reach the vFPGA as a single 512-bit beat. The window therefore
accepts 64-bit words (`HOST_DATA_BITS` 64). A beat is complete when its eight words are written. A 512-bit
host path (`HOST_DATA_BITS` 512) is kept for a shell that carries one beat per write.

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
| Out of range (offset ≥ 0x400 except the doorbell), or doorbell at 0x400 + 4 or beyond | DECERR | error recorded |
| Data word misaligned, or not all strobes set | SLVERR | error recorded, written words kept |
| Doorbell with zero bytes, more than 1024 bytes, or words not equal to the byte count | SLVERR | error and doorbell word recorded, written words discarded |

Posted writes return no status to the CPU. The host reads the sticky error register (0x1e0, 0x1e4, 0x1e8)
after a request and clears it with a write to 0x1e0.

## Feature bit

`REG_PROVIDER_FEATURES` (0x158) bit 4 is set when the queue is built with `REQUEST_WINDOW=1`. Default builds read
`0x8000_0007` (or `0x8000_0003` without the mover), unchanged.

## Feature off

With `REQUEST_WINDOW=0` (default) the window is not instantiated, the feature word is unchanged, the error
registers answer DECERR, and the request stream comes only from the H2C path. The queue's request stream is the
same signal as before (`rq_*` is the H2C stream when the parameter is 0).

With `REQUEST_WINDOW=1` the window replaces the H2C request stream for that provider: `s_axis_request_tready`
is low, so a host that still sends requests by DMA stalls. Enable the window only when the host writes requests
through the window. `r5_provider_mover_tb` and
`r5_packet_queue_provider_tb` run unchanged and pass (flake check `provider-rtl`).

## Host helper

`sw/include/coyote/cRequestWindow.hpp`:

- `coyote::mapRequestWindow(fd, offset)` maps the vFPGA CSR region with `MMAP_CTRL_WC` and returns the
  window at `offset` in that region.
- `coyote::sendRequestWindow(window, data, bytes, streamId)` writes the beats (AVX-512 stores when
  `__AVX512F__`), flushes with `sfence`, and rings the doorbell. It returns false without writing if the
  request does not fit. Host writes are 64 B; with a 64-bit host path the bridge splits each beat.

Compile-checked with `-Wall -Wextra -Werror` (with and without `-mavx512f`); `test.cpp` checks the bytes and the
doorbell word for 808, 112, 64 and 1024 B.

## Simulation

`r5_request_window_tb` (Verilator, flake check `request-window-rtl`), three configurations: 512-bit host
writes, 64-bit split host writes, and `REQUEST_WINDOW=0`. The TB drives the window through the queue's host
ports and checks TCM through a single-outstanding AXI model.

| Case | 512 | 64 | off |
|---|---|---|---|
| d9 808 B, byte-exact in TCM, sentinel after the end untouched, descriptor length | PASS | PASS | – |
| d3 112 B, words written in reverse order, byte-exact | PASS | PASS | – |
| Back-to-back 808 B then 112 B, both land in order, token advances | PASS | PASS | – |
| Early doorbell (last word missing): SLVERR, nothing pushed in 300 cycles, error register reads sticky 1, code SLVERR, count 1, doorbell word 0x00090328; clear-on-write resets sticky and count; rewritten request lands | PASS | PASS | – |
| DECERR at 0x800 and 0x410, SLVERR at misaligned 0x21, partial strobes and zero-length doorbell: count 5, next request lands | PASS | PASS | – |
| Feature word 0x8000_0017 with the window, bit 4 clear without it | PASS | PASS | PASS |
| Direct H2C request stream lands byte-exact (window off) | – | – | PASS |

Existing testbenches `r5_provider_mover_tb` and `r5_packet_queue_provider_tb` run unchanged in flake check
`provider-rtl` and pass. Flake check `driver-module` (kernel module build, Versal variant) passes with
`MMAP_CTRL_WC`.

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

1. Shell route: an AXI path from the host BAR (or a second AXI-Lite region of the vFPGA control) to
   `request_window_*` of the provider stack, with its address range. Validate with Vivado (not done here).
2. Only then: a `cnfg` switch that sets `REQUEST_WINDOW` in `dynamic_top_tmplt.txt`, default off. Check the
   default build's generated sources are unchanged (not done: needs the template renderer, which the flake
   does not expose as a check).
3. Bridge side: micro-blossom exchange and QShell host code to call `sendRequestWindow` on the mapped window.
4. Measure the posted path (only with authorization).
