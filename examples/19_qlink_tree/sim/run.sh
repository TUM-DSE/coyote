#!/usr/bin/env bash
# Example 19 standalone simulation -- no GT, no Coyote shell, no bitstream.
# Run before every bitgen.
#
#   lint_user      ELABORATES design_user_logic_c0_0 + this example's vfpga_top
#                  (ex17's lint harness, pointed at hw/src here)
#   tb_qlink_tree_top  two full ex19 vFPGAs back to back via CSRs: root + hub with
#                  8 emulated controllers, TICK, tables, a finite program, a fault
#
# The tree cores' own unit testbenches live in examples/17_qlink/sim (run.sh there).
set -eo pipefail
cd "$(dirname "$0")"
rm -rf xsim.dir *.log *.jou *.pb *.wdb *.simout 2>/dev/null || true

GLBL="$XILINX_VIVADO/data/verilog/src/glbl.v"
Q=../../../hw/hdl/qlink
T=$Q/tree
LINKS=../../../hw/hdl/links/qlink
E17=../../17_qlink/sim
T0=$SECONDS
q() { local log=$1; shift; "$@" > "$log" 2>&1 || { tail -40 "$log"; echo "FAILED: $log"; exit 1; }; }

echo "########## compile"
q compile.log xvlog -sv -L xpm -i ../hw/src -i $E17 \
      $Q/qlink_round_pkg.sv $Q/qlink_pkg.sv $T/qlink_tree_pkg.sv \
      $E17/lint_elab.sv tb_qlink_tree_top.sv \
      $Q/qlink_tick_cal.sv $Q/qlink_port.sv $Q/qlink_root.sv $Q/qlink_endpoint.sv \
      $Q/qlink_link_tx.sv $Q/qlink_link_rx.sv $Q/qlink_cdc_event.sv $Q/qlink_phy_shim.sv \
      $T/qlink_phy_lvds.sv $T/qlink_merge.sv $T/qlink_hub.sv $T/qlink_ctrl_node.sv $T/qlink_root_node.sv \
      $LINKS/qlink_framer_raw.sv $LINKS/qlink_scrambler.sv \
      $LINKS/qlink_phy_gty.sv $LINKS/qlink_gty_wrapper.sv "$GLBL"
echo "  ok"

echo; echo "########## lint_user: does the design connect together"
q elab_lint_user.log xelab -L xpm -L unisims_ver -timescale 1ns/1ps lint_user_tb glbl -s lint_user
echo "  elaborates"

echo; echo "########## tb_qlink_tree_top"
q elab_top.log xelab -debug typical -L xpm -L unisims_ver -timescale 1ns/1ps tb_qlink_tree_top glbl -s sim_top
xsim sim_top -R 2>&1 | grep -vE '^(\*\*\*\*|  \*\*|source |# |Time resolution|run -all|exit|INFO: \[Common)' \
    | tee tb_qlink_tree_top.simout
echo; echo "########## summary ($((SECONDS - T0)) s)"
if grep -qE 'FAIL|TIMEOUT' tb_qlink_tree_top.simout || ! grep -q 'PASS' tb_qlink_tree_top.simout; then
    echo "FAILED: tb_qlink_tree_top"; exit 1
fi
echo "ALL PASS: lint_user + tb_qlink_tree_top"
