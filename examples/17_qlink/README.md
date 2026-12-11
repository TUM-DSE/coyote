# Coyote Example 17: QLINK

A quantum-error-correction interconnect, built for latency rather than throughput.

QLINK carries QEC traffic between two FPGAs over one full-duplex serial lane:
syndromes in one direction, corrections in the other. Where a general-purpose
link like Aurora has to connect arbitrary machines carrying arbitrary traffic,
QLINK assumes the opposite: both ends are ours, every frame is the same fixed
size, and each one carries a hard deadline, because a syndrome that arrives late
has already lost its round. Every layer it strips out of the transceiver follows
from that.

> **Status:** U280 only. Simulation passes (`sim/run.sh`). The latest bitstream
> does not yet meet timing on the GT TX clock (WNS -0.151 ns), so treat
> hardware results as provisional.

## Why this exists separately from example 14

| | Example 14 (Aurora) | QLINK |
|---|---|---|
| Optimised for | throughput | **latency** |
| Payload | counter pattern | fixed 64 B frame per round |
| Both ends | Coyote / Alveo | **RFSoC ↔ Alveo** |

An RFSoC cannot run Coyote, so the protocol cores (`qlink_link_tx.sv`,
`qlink_link_rx.sv`) must never acquire a Coyote type: no `AXI4S`, no
`lynx_pkg`, plain `logic` ports only. That is what makes the RFSoC port a file
copy, and it is the constraint a well-meaning cleanup is most likely to break.

## Structure

```
hw/src/vfpga_top.svh            CSRs, table RAM, TX arbiter, bench tools, CDC layer
hw/hdl/qlink/                   portable cores, shared with example 19 (added to
                                the vFPGA project when EN_QLINK_GTY=1):
  qlink_pkg.sv                  record format, timetable rows, phase program
  qlink_port.sv                 round/tick, START, lock, timetable walkers, phases
  qlink_root.sv                 slot registers, barrier, Pauli frame unit stub
  qlink_endpoint.sv             frame register, fence, loop timing
  qlink_link_tx.sv / _rx.sv     record framing + CRC
  qlink_round_pkg.sv            RFC-1982 modular round comparisons
  qlink_tick_cal.sv             TICK calibration FSM
  qlink_cdc_event.sv            atomic value crossing between clocks
  qlink_phy_shim.sv             32-bit words <-> the shell's 256-bit AXIS
  tree/                         controller / hub / root nodes, LVDS model (tree topology)
sw/src/main.cpp                 host app
sim/run.sh                      standalone sim -- run before every bitgen
```

## PHY: raw 12.5 Gbps, no PCS

The GT runs in raw mode at 12.5 Gbps with a 32-bit datapath, so the fabric word
clock is **390.625 MHz** (2.56 ns/word). The PCS's three jobs live in fabric:
word alignment (RXSLIDE hunt over all 32 offsets), DC balance (self-synchronous
x^58+x^39+1 scrambler), and framing (idle is an unscrambled ALIGN word; a frame
starts at the first non-ALIGN word).

**The streams are not in aclk.** `axis_aurora_tx` is in `qlink_tx_clk`,
`axis_aurora_rx` in `qlink_rx_clk`, which is recovered from the far card and so
is not even the same clock. Only the AXI4-Lite CSR block runs in `aclk`, and
every cycle count the host reads is in tx_clk. An `AXI4S` object carries no
clock, so wiring aclk logic to these streams produces no warning.

## Records

Every record is **64 B** (QLink paper §5.5): `{FLAGS,TYPE}` SRC DST PHASE
(4 B) + ROUND (4 B) + 52 B payload + CRC-32 (4 B). Payload layouts are in
`qlink_pkg.sv`.

| TYPE | Record | |
|---|---|---|
| 1 | SYN | partial syndrome up: events, soft values, parity, burst seq/count |
| 2 | FRM | down, every round: logical frames, outcomes, next phase + r0 |
| 3 | FUS | reserved (decoder-to-decoder traffic belongs to the decoder layer) |
| 4 | CTL | gap-fill only: TICK probe/echo, START |

ROUND is 32-bit and compared modulo 2^32 (RFC-1982). A record is committed
only after its CRC checks.

## The scheduled network (`qlink sched`)

Time is the address. Each node counts `tick` 0..`ROUND_CYCLES`-1 and `round`,
and its timetable (64-bit rows in a host-loaded RAM) says what leaves and what
lands at each tick. Nothing reads a header to route: the header is an audit,
and a record whose TYPE/SRC/DST/PHASE disagrees with its row is dropped and
counted.

- **Time.** The root (`CTRL.MASTER`) owns time. Its START record carries the
  launch tick; the controller loads its counters from it, shifted by its
  TICK-measured one-way D, and then stays locked: the average arrival error of
  the root's FRMs nudges its tick by one cycle (hold or skip). This counter
  lock stands in for the recovered clock + DPLL that the U280 pair lacks.
- **TICK.** The echo carries the echoing side's own turnaround, so
  D = (RTT − turn)/2 needs no constant. A GT re-train invalidates D, and with
  no valid D a node latches nothing: its records are erasures until TICK
  re-measures.
- **Launch.** A row fires when `tick` reaches it; bursts of 1–4 go back to
  back. CTL waits for a gap of `CTL_GUARD` cycles.
- **Latch.** Record k of a row is expected at `row tick + D + k·17` and accepted
  within ±`WIN`. Outside every window it is *unscheduled*; a window that
  closes empty is a *row miss*.
- **Root.** SYN lands in slot register (round parity bank, line). The barrier
  is a timer at the table's barrier tick: expected lines that did not arrive
  are erasures, the round closes anyway. The Pauli frame unit stub folds each
  line's events into a 64-bit frame and sends one FRM per controller per
  round, ready or not; a line erased at the barrier goes out flagged
  truncated with its previous frame.
- **Controller.** The FRM overwrites the frame register only if its round is
  newer. At the fence tick the round's frame must be held (staleness 0), or
  it is a fence miss. Loop time is measured from SYN launch to FRM commit.
- **Phases.** Up to 4 tables and a 16-entry phase program (table, rounds).
  The root announces (next phase, r0) two rounds ahead in a CTL_ANN record,
  once per round in a timetable gap, early enough to land in the same round;
  every node switches at r0; otherwise the CTL_ANN reports the current phase,
  which resyncs a node that missed the announcement. FRMs carry no phase, so
  a hub can relay them. The program ends with a stop, so a finite run ends
  cleanly.

The host must keep each latch window inside its round (the compiler's fit
check, done by `qlink sched` for its own table).

## Error policy: detect and flag, never retry

In real-time QEC there is no time to retransmit: a NACK cannot reach the source
before the decode window closes. So there is no ARQ. A bad CRC drops the record
(`RX_ERRORS`); a SYN that misses its slot is an erasure at the barrier; a lost
FRM costs one round and the next one heals it. The
decoder learns exactly what it lost and can degrade deliberately; a silently
corrupted syndrome yields a confidently wrong correction.

## CSR map (index = byte offset / 8)

The full list, with bit fields, is the header of `hw/src/vfpga_top.svh`;
`sw/src/constants.hpp` mirrors it and nothing enforces that at build time.

| # | | # | |
|---|---|---|---|
| 0 | CTRL: run, arm, clear, echo, **sched**, **master** | 23 | SCHED_CTRL (W: START, clear hash) |
| 1 | STATUS | 24 | ROUND_CYCLES |
| 2–3 | N_ROUNDS, INTERVAL (bench) | 25 | WIN |
| 4–8 | TX/RX frames, errors, mismatches | 26 | PROG_CFG (length, START lead, announce lead) |
| 9–11 | LAST_ROUND, LAST_TYPE, RTT_CYCLES | 27 | FENCE_CFG (tick, staleness) |
| 12–13 | LOOPBACK, SCRATCH | 28 | FAULT (drop every Nth SYN / FRM) |
| 14–17 | CAL_CTRL, CAL_D, CAL_D_SHADOW, RETRAIN_CNT | 29 | TBL_HASH |
| 18–22 | RX per type, CDC drops | 32–68 | time, phase, port, lock, root, controller, loop counters |
| | | 256–511 | table RAM (write-only) |

## Build and run

```bash
cd hw && mkdir -p build && cd build
cmake ../ -DFDEV_NAME=u280 && make project && make bitgen
cd ../../sw && mkdir -p build && cd build && cmake ../ && make
```

Program both cards, cable QSFP1 ↔ QSFP1.

**Scheduled network:** `qlink sched --role ctrl -r 100000` on B first, then
`qlink sched --role root -r 100000` on A. Each side calibrates, loads its
timetable (memory / 9-round merge with a 2-record SYN burst / memory), and the
root STARTs. Both print their counters and judge. The root prints the
tightest `--frm-tick` for the measured link; rerun both with it to measure the
shortest loop. `--fault-syn N` (ctrl) and `--fault-frm N` (root) drop every
Nth record to show erasures and one-round waits.

**Bench (raw link):** `qlink echo` on B, `qlink bench` on A for the 64 B
one-way; `qlink arm` on A, `qlink send` on B, `qlink report` on A for a
stream. Other modes:

| Mode | |
|---|---|
| `recv` | arm + collect + report in one go |
| `cal` | TICK calibration against any peer vFPGA |
| `clock` | measure the real tx_clk against the host clock |
| `status` | link, PHY, calibration and scheduler readout, changes nothing |

`-l 2` (near-PMA loopback) splits the latency budget on one card without a
second bitstream.

## Latency

| | One-way | Basis |
|---|---|---|
| Measured, 16 B payload (before the 64 B frame) | **54.7 ns** | GT 26.8 + protocol 15.4 + 2 m cable 13.0 |
| Projected, 64 B frame at 12.5 Gbps | ~81 ns | the 64 B frame is 41 ns on the wire |
| Projected, 25 Gbps / 64-bit, same fabric clock | ~60 ns | serialisation halves to 20.5 ns |

A 0.5 m cable saves ~7 ns. Yale's Eos core (95 ns) is the comparison point.
