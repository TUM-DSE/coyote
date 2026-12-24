# SPDX-License-Identifier: MIT
# Copyright (c) 2026, Systems Group, ETH Zurich
{ pkgs, coyoteRoot }:
pkgs.runCommand "coyote-rpu-direct-control-check"
  {
    nativeBuildInputs = [
      pkgs.verilator
      pkgs.stdenv.cc
      pkgs.gnumake
      pkgs.python3
    ];
  }
  ''
    cat > types.sv <<'SV'
    package lynxTypes;
        localparam integer AXI_ADDR_BITS = 64;
        localparam integer AXI_DATA_BITS = 512;
        localparam integer AXI_ID_BITS = 6;
        localparam integer AXIL_DATA_BITS = 64;
        localparam time INPUT_TIMING = 1;
        localparam time OUTPUT_TIMING = 1;
    endpackage
    SV
    # SYNTHESIS drops the AXI4L interface's simulation clocking blocks and assertions,
    # which this Verilator release cannot elaborate; the DUT has no SYNTHESIS-dependent code.
    verilator --binary --timing --assert -Wno-fatal --top-module tb -DSYNTHESIS \
      -I${coyoteRoot}/hw/hdl/pkg \
      types.sv \
      ${coyoteRoot}/hw/hdl/pkg/axi_intf.sv \
      ${coyoteRoot}/hw/hdl/coprocessor/r5_direct_route.sv \
      ${coyoteRoot}/hw/hdl/common/arbiters/axil_mux2.sv \
      ${coyoteRoot}/tests/rpu_direct_control/tb.sv
    ./obj_dir/Vtb | tee run.log
    grep -q "RESULT: PASS" run.log
    touch "$out"
  ''
