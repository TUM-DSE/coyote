#!/usr/bin/env bash
# Standalone simulation -- no GT, no Coyote, no bitstream. Run before every bitgen.
#
#   lint_elab      ELABORATES both real hierarchies -- shell and vFPGA
#   tb_qlink_scram scrambler: self-sync round-trip, DC balance on all-zeros
#   tb_qlink_align ALIGN pattern: unique rotation, DC balance, transition-rich
#   tb_qlink_raw   qlink_framer_raw: lock from all 32 offsets, loss-of-align re-hunt
#   tb_qlink       protocol: framing, TYPE demux, latency, CRC retract, back-to-back
#   tb_qlink_cdc   qlink_cdc_event at the real 448-bit echo width
#   tb_qlink_round modular 32-bit round comparator (RFC-1982 wrap)
#   tb_qlink_tick  TICK calibration FSM + retrain sticky bit
#   tb_qlink_tree  the tree: root -> hub -> 8 controllers -> back, many rounds
#   tb_qlink_top   two full vFPGAs back to back via CSRs: echo, cal, clear, and the
#                  scheduled network (START, lock, phases, barrier, FRM, faults)
#
# Exits non-zero on any compile/elab error, on any simulation line containing
# FAIL or TIMEOUT, or on a simulation that never prints PASS.
set -eo pipefail
cd "$(dirname "$0")"
rm -rf xsim.dir *.log *.jou *.pb *.wdb *.simout 2>/dev/null || true

GLBL="$XILINX_VIVADO/data/verilog/src/glbl.v"
LINKS=../../../hw/hdl/links/qlink
SRC=../../../hw/hdl/qlink
TREE=$SRC/tree
T0=$SECONDS

# Run a tool quietly into a log; on failure show the log's tail and stop.
q() { local log=$1; shift; "$@" > "$log" 2>&1 || { tail -40 "$log"; echo "FAILED: $log"; exit 1; }; }

# --- Compile. Two xvlog calls: the xpm/glbl-dependent set, and everything else.
# lint_elab goes first in intent: xvlog only PARSES, so port mismatches between
# hierarchy levels are only caught by the xelab of lint_*_tb below.
echo "########## compile"
# Packages first: xvlog resolves imports in command-line order.
q compile_xpm.log xvlog -sv -L xpm -i ../hw/src -i . \
      $SRC/qlink_round_pkg.sv $SRC/qlink_pkg.sv $TREE/qlink_tree_pkg.sv \
      lint_elab.sv tb_qlink_cdc.sv tb_qlink_top.sv tb_qlink_port_lane.sv tb_qlink_hub.sv tb_qlink_hub_follow.sv tb_qlink_root_ring.sv tb_qlink_tree.sv $SRC/qlink_tick_cal.sv \
      $SRC/qlink_port.sv $SRC/qlink_root.sv $SRC/qlink_endpoint.sv \
      $SRC/qlink_link_tx.sv $SRC/qlink_link_rx.sv $SRC/qlink_cdc_event.sv \
      $SRC/qlink_phy_shim.sv $TREE/qlink_phy_lvds.sv $TREE/qlink_merge.sv $TREE/qlink_hub.sv \
      $TREE/qlink_ctrl_node.sv $TREE/qlink_root_node.sv \
      $LINKS/qlink_framer_raw.sv $LINKS/qlink_scrambler.sv \
      $LINKS/qlink_phy_gty.sv $LINKS/qlink_gty_wrapper.sv \
      "$GLBL"
q compile.log xvlog -sv -i . tb_qlink_pkg.sv tb_qlink_lvds.sv tb_qlink_merge.sv tb_qlink_scram.sv tb_qlink_align.sv tb_qlink_raw.sv tb_qlink.sv \
      tb_qlink_round.sv tb_qlink_tick.sv
echo "  ok"

echo
echo "########## lint_elab: does the design still connect together"
q elab_lint_shell.log xelab -L xpm -L unisims_ver -timescale 1ns/1ps lint_shell_tb glbl -s lint_shell
q elab_lint_user.log  xelab -L xpm -L unisims_ver -timescale 1ns/1ps lint_user_tb  glbl -s lint_user
echo "  both hierarchies elaborate"

failed=()
run() {   # run <top> [glbl]
    local top=$1 snap=sim_$1
    echo
    echo "########## $top"
    if [ "${2:-}" = glbl ]; then
        q "elab_$top.log" xelab -debug typical -L xpm -L unisims_ver -timescale 1ns/1ps "$top" glbl -s "$snap"
    else
        q "elab_$top.log" xelab -debug typical -timescale 1ns/1ps "$top" -s "$snap"
    fi
    xsim "$snap" -R 2>&1 | grep -vE '^(\*\*\*\*|  \*\*|source |# |Time resolution|run -all|exit|INFO: \[Common)' \
        | tee "$top.simout"
    if grep -qE 'FAIL|TIMEOUT' "$top.simout" || ! grep -q 'PASS' "$top.simout"; then
        failed+=("$top")
    fi
}

run tb_qlink_pkg
run tb_qlink_port_lane
run tb_qlink_hub
run tb_qlink_hub_follow
run tb_qlink_root_ring
run tb_qlink_tree
run tb_qlink_lvds
run tb_qlink_merge
run tb_qlink_scram
run tb_qlink_align
run tb_qlink_raw
run tb_qlink
run tb_qlink_cdc glbl
run tb_qlink_round
run tb_qlink_tick
run tb_qlink_top glbl

echo
echo "########## summary ($((SECONDS - T0)) s)"
if [ ${#failed[@]} -eq 0 ]; then
    echo "ALL PASS: lint_elab + 16 testbenches"
else
    echo "FAILED: ${failed[*]}"
    exit 1
fi
