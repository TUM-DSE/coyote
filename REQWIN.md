# R5 provider posted request window

Opt-in alternative to the host DMA request path for small requests on the R5 provider packet mover.
Branch `feat/r5-provider-request-window`, based on `feat/r5-provider-pl-mover` (9ae59e8a).

Combined stack: `feat/r5-provider-transport-stack` merges the short pull (c00383d3, `EN_V80_R5_PROVIDER_MOVER_SHORT_PULL`,
feature bit 5) into the request route. Each option works alone and both work together; see Feature bits and Simulation.

## Scope of this change

Branch `feat/r5-provider-wide-request-route-shell`, based on `feat/r5-provider-request-window` (b096a377).

- `hw/hdl/coprocessor/r5_request_window.sv`: the window, parameterised by host width (512 or 64). `start_req`/`start_ok`
  hold a doorbell that starts a packet while a DMA packet is open.
- `hw/hdl/coprocessor/r5_request_window_axi.sv`: AXI4 512-bit burst front end, with a DECERR read responder.
- `hw/hdl/coprocessor/r5_packet_queue_provider.sv`: the window and the DMA stream share the queue input,
  packet by packet (see Arbitration). `REQUEST_WINDOW` (default 0) instantiates the window and sets feature bit 4.
  A packet start also waits for the previous packet's slot to commit, when the window is built (see Ordering).
- `hw/hdl/coprocessor/r5_coprocessor_provider_stack.sv`: passes `REQUEST_WINDOW` and the window ports through.
- `hw/bd/versal/cr_ctrl.tcl`: the 512-bit leg `axi_r5_window` (region 0 provider) on the control crossbar, with
  the 4 KB segment at `axi_main + 0x0200_0000`. Only with `en_v80_r5_provider_request_route`.
- `hw/templates/common/shell_ctrl_tmplt.txt`, `shell_top_tmplt.txt`, `dynamic_top_tmplt.txt`: carry the leg into
  `dynamic_top`, instantiate `r5_request_window_axi` ahead of the provider stack, and connect `request_window_*`
  with `REQUEST_WINDOW(1)`. Only with the option.
- `cmake/FindCoyoteHW.cmake`: `EN_V80_R5_PROVIDER_REQUEST_ROUTE` (default 0), exported to `base.tcl` as
  `en_v80_r5_provider_request_route`. It requires the v80 shell with `EN_V80_R5_PROVIDER=1`, and it is rejected for
  `BUILD_APP`.
- `driver/include/coyote_defs.h`, `driver/src/vfpga/vfpga_ops.c`: `MMAP_CTRL_WC` (0x5), a write-combining view of
  the vFPGA user CSR region (unchanged from the base). `MMAP_REQUEST_WINDOW` (0x6) maps the 4 KB window write-combining.
  The mapping is compiled only with `EN_V80_R5_PROVIDER_REQUEST_ROUTE=1` in the driver build (`CYT_R5_REQUEST_ROUTE`).
- `sw/include/coyote/cDefs.hpp`, `sw/include/coyote/cRequestWindow.hpp`: `mapRequestWindow(fd)` and `sendRequestWindow`.
- Tests: `hw/tests/r5_request_window_tb.sv`, `hw/tests/r5_request_window_axi_tb.sv`, `hw/tests/r5_request_route_tb.sv`,
  `tests/coprocessor_ports/request_window_test.cpp`, `tests/shared_configuration/check.py` (option on/off).

Not in this repository (see Remaining): the QShell flake/coprocessor shell settings and the micro-blossom bridge.

## Feature bits

`REG_PROVIDER_FEATURES` (0x158) bit map, from the pl-mover, summary and status-fault branches:

| Bit | Meaning | Where |
|---|---|---|
| 31 | `PRESENT`: the word is a feature word | all |
| 0 | `TX_DEFAULTS` | tx-defaults branches |
| 1 | `RX_NONZERO_BEATS` | all with the feature word |
| 2 | `MOVER` (`EN_V80_R5_PROVIDER_MOVER`) | feat/r5-provider-pl-mover and later |
| 3 | `MOVER_RX_SUMMARY` (`EN_V80_R5_PROVIDER_MOVER_SUMMARY`, f51d2dc2) | r5-mover-request-summary, r5-provider-mover-summary-fw, r5-provider-pl-mover-summary |
| 4 | `REQUEST_WINDOW` (this change) | feat/r5-provider-wide-request-route-shell; set only when the shell routes the window |
| 5 | `MOVER_SHORT_PULL` (`EN_V80_R5_PROVIDER_MOVER_SHORT_PULL`, c00383d3) | set only with `MOVER_ENABLE` and the short pull |

Bit 8 (`TX_DEFAULTS_ENABLE`) lives in `REG_TX_DEFAULTS`, not in the features word. The window took bit 4 because
bit 3 is the summary feature. The short pull is bit 5, so both are set in the combined stack (`0x8000_0037` with the
mover and the route; `0x8000_0027` with the mover and the short pull alone).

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

1. The host writes the beats as write-combining stores, in any order, each beat with full-width stores
   (`storeRequestWindowBeat`): one 64 B AVX-512 store, else four 16 B non-temporal SSE2 stores (x86) or four 16 B
   `stp` (aarch64), which fill one write-combining line. The window base must be 64 B aligned; `sendRequestWindow`
   refuses another base. The window does not depend on the write width: each beat has a written mask per 4-byte
   group, and a write may carry any strobes made of whole groups, in any order. This matters on rose: a `memcpy`
   into the mapping (gcc: `rep movsl`) arrived as 4 B writes, and with full-width 16 B stores each 64 B line still
   arrived as four 16 B beats (BAR4 is non-modifiable, `AXCACHE 0`, through a 128-bit NoC port). The front end
   (`r5_request_window_axi`) places narrow burst beats at `awsize` steps.
2. `flushRequestWindow` drains the write-combining buffers: `sfence` on x86 (with or without AVX-512), `dsb st` on
   aarch64. A C++ release fence is not enough on x86: it emits no instruction, so the doorbell could reach the
   window before the data (seen on rose's AMD EPYC, which has no AVX-512).
3. The doorbell write, then a second flush so the doorbell is not held in a write-combining buffer. The window
   accepts the doorbell only if the beats the byte count needs are complete (every 4-byte group written) and no
   other beat is touched. A doorbell that arrives before all data is refused (SLVERR) and everything written so
   far is discarded. The window therefore does not depend on PCIe write order alone: a late piece cannot be pushed
   as stale data.
4. The window streams the packet into `s_axis_request` (512-bit beats, `tkeep` from the byte count, `tlast` on
   the final beat, stream ID from the doorbell). The packet queue and the mover then push it into R5 TCM as
   they do for H2C data: same descriptor, same token, same pop.

Packet slots: `rx_tail` (the slot a new packet writes to) advances two cycles after the previous packet's last
beat. A packet that started in that window would write into the slot just completed. The base queue has this
race for back-to-back DMA packets with no idle cycle. With `REQUEST_WINDOW=1` a packet start therefore waits for
the completion pipeline (`rx_completion_capture_valid`, `rx_completion_valid`) to drain. With `REQUEST_WINDOW=0`
the base timing is unchanged, so the race stays there (see Remaining).

## Arbitration

The window and the DMA stream share the queue input at packet granularity:

- A window packet holds the stream while it streams (`win_sel`, while the window is busy). The DMA stream is not
  taken then (`s_axis_request_tready` is low).
- A window doorbell that starts a packet (`start_req`) is accepted only when no DMA packet is open
  (`start_ok = !rx_packet_open`). While it waits, its AXI response is held, and the DMA packet continues to
  completion. The window never splits a DMA packet.
- When the window starts in the cycle a DMA packet is not open, the DMA stream is held for that cycle
  (`win_take`). The window therefore takes precedence over the next DMA packet, so a steady DMA stream cannot
  starve the window.
- Window data beats (not the doorbell) are accepted while a DMA packet is open: data is buffered in the window,
  not the queue.

The window's own beats are the same stream as the DMA path, so the queue's keep and `tlast` checks apply to both.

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
| Data write with no strobe, or a 4-byte group partly set | SLVERR | error recorded, written data kept |
| Doorbell with zero bytes, more than 1024 bytes, a needed beat incomplete, or another beat written | SLVERR | error and doorbell word recorded, written data discarded |

Posted writes return no status to the CPU. The host reads the sticky error register (0x1e0, 0x1e4, 0x1e8)
after a request and clears it with a write to 0x1e0.

## Feature bit

`REG_PROVIDER_FEATURES` (0x158) bit 4 is set when the queue is built with `REQUEST_WINDOW=1`. Default builds read
`0x8000_0007` (or `0x8000_0003` without the mover), unchanged.

## Feature off

With `REQUEST_WINDOW=0` (default, and every build without the route) the window is not instantiated, the feature word
is unchanged, the error registers answer DECERR, and the request stream is the H2C path, as before. The queue's
request stream is `s_axis_request_*` in this case.

With `REQUEST_WINDOW=1` both paths are accepted: the DMA stream works while the window is idle, and the window
works while the DMA stream is idle (see Arbitration). Existing testbenches `r5_provider_mover_tb` and
`r5_packet_queue_provider_tb` run unchanged and pass (flake check `provider-rtl`).

## Host helper

`sw/include/coyote/cRequestWindow.hpp`:

- `coyote::mapRequestWindow(fd)` maps the 4 KB window write-combining (`MMAP_REQUEST_WINDOW`). The driver serves
  this mapping only when built with `EN_V80_R5_PROVIDER_REQUEST_ROUTE=1`.
- `coyote::sendRequestWindow(window, data, bytes, streamId)` writes the beats (AVX-512 stores when
  `__AVX512F__`), flushes with `sfence`, and rings the doorbell. It returns false without writing if the
  request does not fit. Host writes are 64 B; the shell route carries them as 512-bit AXI4 bursts.

`tests/coprocessor_ports/request_window_test.cpp` (flake check `request-window-rtl`) checks the beat bytes, the
zero padding and the doorbell word for 808, 112, 64 and 1024 B, and the refusal of 0 and 1025 B, with and without
`-mavx512f`. It needs `-Wno-missing-field-initializers` because `cDefs.hpp` triggers it in existing code.

## Simulation

- `r5_request_window_tb` (flake check `request-window-rtl`): three configurations: 512-bit host writes, 64-bit split
  host writes, and `REQUEST_WINDOW=0`. It drives the window through the queue's host ports and checks TCM through a
  single-outstanding AXI model. The cases are the d9 808 B and d3 112 B requests (byte-exact, sentinel untouched),
  reverse-order beats, back-to-back requests, an early doorbell (SLVERR, sticky error), DECERR/SLVERR writes and a
  zero-length doorbell, 808 B as shuffled 4 B, 16 B and 64 B pieces (at most one host word each), a doorbell with
  one 4 B piece missing (refused; the other pieces are discarded, so the missing piece alone is refused too), and
  the feature word.
- `r5_request_window_axi_tb`: the AXI burst front end, with random W gaps, DECERR across the window end, a refused
  doorbell, sink stalls, 808 B as one 4×16 B burst per line (lines in reverse order) and as one burst of 208 4 B
  beats, and a missing 16 B piece (refused, pieces discarded).
- `r5_request_route_tb` (flake check `request-window-rtl`): the shell route. A 512-bit AXI4 write leg into
  `r5_request_window_axi`, the window, the packet queue and the provider, with the DMA stream on the same queue.
  Cases: the AXI 808 B packet (a read on the leg answers DECERR); a DMA 112 B packet with the window idle; a window
  doorbell held while a DMA packet is open (it waits, then both land in order); two DMA packets with no idle cycle,
  then a window packet; DMA and window packets concurrently; and the 808 B packet as 16 B beats, alone and
  concurrently with DMA packets. A monitor fails if a DMA beat is taken during a window packet. Removing the packet-start gate makes the back-to-back case fail (checked). With `SHORT_PULL=1`
  (`MOVER_SHORT_PULL`, feature bit 5) a last case answers the window request via short pull: the R5 writes a response
  from the request bytes, the pull reads 3 of 13 beats, and a 112 B DMA request is accepted during the pull. The wire
  carries zeros past the data, and the DMA packet lands byte-exact. Expecting 4 data beats fails it (checked).
- `hw/tests/r5_request_route_tb.sv` runs under Verilator 5.048 (`verilator --binary --timing --assert`), outside nix.

Also: `driver-module` and `driver-module-request-route` (Versal kernel module, with and without the route mapping),
`provider-rtl`, and `shared-configuration` (`tests/shared_configuration/check.py`: the route renders only when on,
and `EN_V80_R5_PROVIDER_REQUEST_ROUTE` without the provider is rejected).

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

Routed in this tree (option `EN_V80_R5_PROVIDER_REQUEST_ROUTE`, default 0). Not built, not run in Vivado.

- BD: `cr_ctrl.tcl` creates `axi_r5_window` (512-bit AXI4, ID 6) and an MI on `axi_interconnect_0` (or its leaf),
  with `create_bd_addr_seg` at `0x0200_0000` (4 KB). It is added to the `aclk` associated buses.
- Shell: the leg runs through `shell_ctrl` and `shell_top` into `dynamic_top`. `dynamic_top` instantiates
  `r5_request_window_axi` (ID 6, the low 12 address bits, DECERR reads) and passes `REQUEST_WINDOW(1)`,
  `REQUEST_WINDOW_HOST_BITS(512)` and the `request_window_*` ports to the provider stack.
- Driver: `MMAP_REQUEST_WINDOW` maps `BAR_SHELL_CONFIG + REQUEST_WINDOW_OFFS` (0x0200_0000), 4 KB, write-combining.

## Remaining (not in this tree)

1. QShell (`flake.nix`, the coprocessor shell): `EN_V80_R5_PROVIDER_MOVER=1`, `EN_V80_R5_PROVIDER_MOVER_SHORT_PULL=1` and
   `EN_V80_R5_PROVIDER_REQUEST_ROUTE=1` for the d9 offloading mover app. The QShell branch is in its own repository.
2. micro-blossom bridge: `perf/r5-bridge-request-route` (opt-in `MICROBLOSSOM_REQUEST_WINDOW=1`). `exchange` posts requests
   of up to 1024 B with `sendRequestWindow` on the window mapped at open, and falls back to the `LOCAL_READ` path when the
   window is off or the request does not fit. Feature bit 4 is read through `cResidentServiceControl` at 0x2158.
3. Vivado: a build of the route image, the timing of the new leg (see below), and BD validation.
4. Base-queue race for back-to-back DMA packets with no idle cycle (`REQUEST_WINDOW=0`). Found while testing this
   route; fixing it changes the off path, so it is separate.

Vivado timing risk (estimate, not measured): the new leg runs in the `aclk` domain (`ACLK_F`, 250 MHz by default); the
existing `axi_main` crossing (333 MHz `xclk`) is unchanged. The paths that grow are (a) the doorbell decode from
`wdata[12:0]` and `written` to `awready`/`wready` (about 6 to 8 LUT levels), and (b) the `start_req` path into
`s_axis_request_tready` and `rq_tvalid`, which reaches the DMA stream's ready, across the module boundary. At 250 MHz
these are the ones to watch. The window's `beats` read mux (16:1, 512 bits) feeds the queue's write data
register. Mitigation if needed: register `start_req` (one cycle of doorbell latency) and precompute the doorbell mask.

## Timing with the short pull (250 MHz `aclk`, not measured)

The merge adds logic on two `aclk` paths that the route did not have. Neither crosses the 333 MHz boundary.

- The `TX_PULL` doorbell decode in `r5_packet_queue_provider`: the short-pull length test (`beats * 64 >= bytes + 64`,
  a 32-bit add and compare) is ANDed into the `BAD_LENGTH` condition that feeds `write_result`.
- `tx_pull_data_bytes` (a 13-bit compare and a mux from the held doorbell word) feeds the mover's `tx_pull_bytes`.

Both start from the held doorbell register, so they are one or two LUT levels deeper than the base decode. The
window's doorbell path is unchanged by the merge. If the 250 MHz run fails on these, register the data-beat count in
the cycle after the doorbell is held and let the length test use that register.

## Next actions

1. Coordinator review of this branch, then the QShell and bridge changes under Remaining.
2. Vivado: build the route image and check the new leg's timing (250 MHz `aclk`, see Remaining).
3. Measure the H2C stage split on the card (see the projection) before enabling the route for d9.
