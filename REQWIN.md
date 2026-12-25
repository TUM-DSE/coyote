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
- `hw/hdl/coprocessor/r5_request_window_axi.sv` (AXI burst front end), `hw/tests/r5_request_window_tb.sv`, `hw/tests/r5_request_window_axi_tb.sv`, flake check `request-window-rtl`.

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

## AXI burst front end (512-bit route)

`hw/hdl/coprocessor/r5_request_window_axi.sv` turns an AXI4 512-bit write burst (INCR, up to 256 beats) into the
window's single-beat writes, one beat at a time. It is standalone and not instantiated by any template, so the
default build is unchanged. The window accepts an address and its data together and has no burst support, so
without this front end a burst of two or more beats would hang. The burst responds OKAY, or the first beat response
that is not OKAY. Test: `hw/tests/r5_request_window_axi_tb.sv` (flake check `request-window-rtl`): an 808 B burst
of 13 beats with random W gaps, 112 B single-beat bursts in reverse order, a DECERR burst across the window end
(two errors counted), a refused doorbell followed by a rewrite, and random sink stalls. Mutating the beat address
increment fails the test.

## Projection (µs, d9 808 B)

Hop b (host H2C to request in provider) is 3.4–3.9 µs, derived from the bridge timestamps and the PMU hops
(planning status, 23:00Z). It is not split into stages. What the code shows:

- The d9 shell has `EN_AVX=1` (`cmake/FindCoyoteHW.cmake:353`), and the mover runs log `enabled AVX 1, enabled
  writeback 1` (`.build/r5-camera-ready/session-mover/runs/mover-d9-off-sum-2/dmesg-decode-d9-direct-pair-edge-1.txt:849`).
- The bridge's `exchange` issues one `LOCAL_READ` per request (`microblossom_qshell_coyote_bridge.cpp:660` at aff555a).
  The 808 B body is read by the device's H2C bypass DMA: no descriptor fetch (`DSC_BYPASS_RD 1`), and the read
  requests are issued in parallel (MRRS split), so there is one serial host read round trip, not two.
  The earlier "descriptor fetch plus two read round trips" estimate overstated the H2C cost.

| Design | What it keeps / removes | Projected gain | Basis |
|---|---|---|---|
| (a) 512-bit posted route, WC host stores (this note) | Keeps the posted one-way write and the shell/static pipeline that the start write already crosses. Removes the DMA command, the MRd → CplD round trip and the H2C return. | **1.0–2.0 µs** (central 1.4) | b derived; the split is not measured |
| (b) AVX 256-bit writes as they are (UC mapping, `MMAP_CNFG_AVX`) | 26 UC stores for 808 B, each ordered by the CPU. The AVX path ends in `cnfg_slave_avx`, which has no path to the vFPGA. | ~0 (≤0.3) | Host store cost not measured |
| (b') AVX 256-bit writes with WC mapping of the AVX region | Same as (a) with 13 WC lines. Needs a data path inside `cnfg_slave_avx`, a timing-critical block (AVX control ingress was a failing timing group in the 2026-12-20 runs). | 1.0–2.0 µs, higher timing risk | As (a) |
| (c) MRRS, RCB, outstanding-request tuning | One round trip regardless; 2–3 MRd become parallel either way. | 0–0.2 µs | `h2c-config/FINDINGS.md` |
| (c) Trim the host memset before the start write | Host side, before b | ≤0.2 µs | Bridge `send_record` memsets `packet_storage_bytes` before the start |

Inline small transfers are not in Coyote, and for 808 B they need the same route as (a) or (b).

Result: (a) is the only design projected at or above 1 µs, but only as a central estimate: the low end is 1.0 µs. It
depends on the posted-write one-way latency and the static/shell pipeline, neither of which is measured. Not measured:
the H2C stage split, the posted-write cost of the host to this card, and the write-combining behaviour of the host.

## Image requirements (not built here)

The RTL above is generic and not wired. An image using the wide route needs:

1. **BD** (`hw/bd/versal/cr_ctrl.tcl`, `design_ctrl`): a 512-bit AXI4 leg from the `axi_main` crossbar to each vFPGA,
   next to the existing `axim_ctrl_i` (256-bit, `cnfg_slave_avx`). Vivado validation is needed.
2. **Shell** (`hw/templates/common/dynamic_top_tmplt.txt`, `shell_ctrl_tmplt.txt`): carry the leg into
   `dynamic_top`, instantiate `r5_request_window_axi` (ID_BITS 6) in front of the stack, and connect
   `request_window_*` (window address range, 0x000–0x400 as above). Set `REQUEST_WINDOW=1` only then.
3. **Address map and driver**: a new 512-bit window region in the vFPGA control layout and a matching `MMAP_*`
   mapping. `MMAP_CTRL_WC` maps the 64-bit user CSR region, not this route, so it cannot be reused.
4. **QShell** (`flake.nix`, the coprocessor shell): `EN_V80_R5_PROVIDER_MOVER=1` and the window route as above.
5. **micro-blossom** (`microblossom_qshell_coyote_bridge.cpp`, `exchange`): send the request with
   `sendRequestWindow` on the mapped window instead of `LOCAL_READ`, and keep the response path unchanged.

Flake attribute for the offline check: `checks.x86_64-linux.request-window-rtl` (window on and off, AXI front end).
The image itself would be a QShell coprocessor shell/app build; no flake attribute is defined for the wide-route
image yet, and building one needs Vivado.

Unknowns: the H2C stage split (read round trip vs shell pipeline); posted-write latency from the host; UC vs WC
store cost for this host CPU; whether the rose module's `endpoint MaxReadReq 128 B` (mover runs, dmesg) or the
driver's 512 (`driver/src/platform/pci_qdma.c:828`) is in effect for the d9 runs.

## Next actions

1. Measure the H2C stage split before building the image: an ILA on the shell request path, or a timed posted-write
   loop against the window beat path with the AXI front end on the shell's 512-bit leg (only with authorization).
2. If the split shows a read round trip of at least 1 µs, build the BD, shell, driver and QShell changes above.
3. Bridge side: call `sendRequestWindow` on the mapped window. Nothing is changed in micro-blossom or QShell here.
