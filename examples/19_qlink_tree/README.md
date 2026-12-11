# Example 19: QLink tree on two boards

The QLink tree (root, hub with 8 controllers) on two U280s, joined by ex17's
QSFP1 GTY lane. One bitstream; a CSR picks the role.

- **Root board:** `qlink_root_node`. It owns time (START), the phase program,
  the barrier and the ring, and sends one FRM per controller per round.
- **Hub board:** `qlink_hub` plus 8 `qlink_ctrl_node`s, emulated in fabric
  behind `qlink_phy_lvds` timing models (one per direction). The whole tree
  runs on the GT TX clock, so one LVDS beat is 2.56 ns instead of 3.2 ns.

The cores live in `hw/hdl/qlink/` (shared with ex17).

> **Status:** U280 only. Simulation passes (`sim/run.sh`). The latest bitstream
> does not yet meet timing on the GT TX clock (WNS -0.732 ns), and the design
> has not been run on hardware yet.

## Build and run

Before every bitgen:

```
cd sim && ./run.sh    # Vivado xsim on the PATH
```

This runs `lint_user` plus `tb_qlink_tree_top`, a two-card CSR-only run.

```
cd hw  && mkdir build && cd build && cmake ../ -DFDEV_NAME=u280 && make project && make bitgen
cd sw  && mkdir build && cd build && cmake ../ && make
```

Program both boards with the same bitstream, then:

```
hub board:   sudo ./qlink_tree run --role hub      # first: it waits for START
root board:  sudo ./qlink_tree run --role root
```

Each side then:

1. calibrates the link (TICK);
2. writes its timetables;
3. enables scheduling. The root STARTs.

The program runs `--rounds0` + `--rounds1` rounds, with a phase switch, then stops.

Each side reads its own nodes back and prints PASS/FAIL. Give both sides the
same `--rounds*`, `--win` and `--fault-*` options. `--peer-d <other side's CAL_D>`
makes the timetables exact; without it, each side assumes a symmetric link.
`status [--node N]` dumps the counter window.

By default, controller 3 drops every 5th SYN (`--fault-n 0` turns this off).
The expected results are:

- a root erasure and a hub row miss for each drop;
- a truncated FRM at controller 3 only, with its frame kept.

## Limits (found in simulation)

- **Cascaded lock.** A hub correction steps the hub's time relative to its
  controllers. A controller sees one FRM per round and follows at most 1/4
  cycle per round. So `ppm * ROUND_CYC < 1/4`, which is about 350 ppm at the
  default ~715-cycle round. Two U280s differ by at most ~100 ppm.
- **Burst sequence numbers.** A burst's sequence number sits at SYN payload
  byte 53. A short (18-B) LVDS SYN cannot carry it, so this example uses no
  bursts.
