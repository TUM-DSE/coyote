# SPDX-License-Identifier: MIT
# Copyright (c) 2026, Systems Group, ETH Zurich
{ pkgs, coyoteRoot }:
pkgs.runCommand "coyote-h2c-inflight-limit-check" {
  nativeBuildInputs = [ pkgs.verilator pkgs.stdenv.cc pkgs.gnumake pkgs.python3 ];
} ''
  set -eu
  rtl="${coyoteRoot}/hw/hdl/static/qdma_rd_chunker.sv ${coyoteRoot}/hw/hdl/static/qdma_rd_wrapper.sv"
  pkg="${coyoteRoot}/hw/tests/qdma_rd_test_pkg.sv"

  # Limit enabled: descriptor sequence, in-flight bound, one completion and TLAST per request, byte-exact data
  verilator --binary --timing --assert -Wno-fatal --top-module tb -GEN=1 -GCHUNK=448 \
    --Mdir obj_limit $pkg $rtl ${coyoteRoot}/tests/h2c_inflight_limit/tb.sv
  ./obj_limit/Vtb | tee limit.log
  grep -q H2C_INFLIGHT_LIMIT_PASS limit.log

  # Limit disabled (default) must keep the single-descriptor path, which exceeds the bound: this must fail
  verilator --binary --timing --assert -Wno-fatal --top-module tb -GEN=0 -GCHUNK=448 \
    --Mdir obj_off $pkg $rtl ${coyoteRoot}/tests/h2c_inflight_limit/tb.sv
  if ./obj_off/Vtb > off.log 2>&1; then echo "negative control unexpectedly passed"; exit 1; fi
  grep -q "outstanding H2C bytes exceed" off.log

  # Existing unit test of the wrapper, option off
  verilator --binary --timing --assert -Wno-fatal --top-module tb \
    --Mdir obj_existing $pkg $rtl ${coyoteRoot}/hw/tests/qdma_rd_wrapper_tb.sv
  ./obj_existing/Vtb | tee existing.log
  grep -q QDMA_RD_WRAPPER_PASS existing.log

  touch "$out"
''
