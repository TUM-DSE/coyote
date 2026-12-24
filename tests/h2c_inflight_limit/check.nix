# SPDX-License-Identifier: MIT
# Copyright (c) 2026, Systems Group, ETH Zurich
{ pkgs, coyoteRoot }:
pkgs.runCommand "coyote-h2c-inflight-limit-check" {
  nativeBuildInputs = [ pkgs.verilator pkgs.stdenv.cc pkgs.gnumake pkgs.python3 ];
} ''
  set -eu -o pipefail
  rtl="${coyoteRoot}/hw/hdl/static/qdma_rd_chunker.sv ${coyoteRoot}/hw/hdl/static/qdma_rd_wrapper.sv"
  pkg="${coyoteRoot}/hw/tests/qdma_rd_test_pkg.sv"
  tb="${coyoteRoot}/tests/h2c_inflight_limit/tb.sv"

  # Limit on (default): packets above 512 B, overlapping requests, back-to-back records, backpressure
  verilator --binary --timing --assert -Wno-fatal --top-module tb -GEN=1 -GCHUNK=448 -GBUDGET=7 \
    --Mdir obj_on $pkg $rtl $tb > build_on.log 2>&1
  for plan in "+MODE=0 +BP=1" "+MODE=2 +BP=1" "+MODE=3 +BP=1" "+MODE=4 +BP=1" "+MODE=1 +BP=1 +LAT=50"; do
    ./obj_on/Vtb $plan | tee -a on.log
  done
  test "$(grep -c H2C_INFLIGHT_LIMIT_PASS on.log)" -eq 5
  ./obj_on/Vtb +MODE=1 +BP=0 +LAT=0 | tee on_small.log
  grep -q H2C_INFLIGHT_LIMIT_PASS on_small.log

  # Limit off: small back-to-back records must cost the same cycles (one cycle of tolerance)
  verilator --binary --timing --assert -Wno-fatal --top-module tb -GEN=0 -GCHUNK=448 -GBUDGET=7 \
    --Mdir obj_off $pkg $rtl $tb > build_off.log 2>&1
  ./obj_off/Vtb +BOUND=0 +MODE=1 +BP=0 +LAT=0 | tee off_small.log
  on_cyc=$(grep -o 'cycles=[0-9]*' on_small.log | cut -d= -f2)
  off_cyc=$(grep -o 'cycles=[0-9]*' off_small.log | cut -d= -f2)
  echo "small records: on=$on_cyc off=$off_cyc"
  test "$on_cyc" -le $((off_cyc + 1))

  # Negative control: with the limit off, the beat budget must be exceeded
  if ./obj_off/Vtb +MODE=0 > off.log 2>&1; then echo "negative control unexpectedly passed"; exit 1; fi
  grep -q "outstanding H2C beats exceed" off.log

  # Existing unit test of the wrapper, limit off
  verilator --binary --timing --assert -Wno-fatal --top-module tb \
    --Mdir obj_existing $pkg $rtl ${coyoteRoot}/hw/tests/qdma_rd_wrapper_tb.sv
  ./obj_existing/Vtb | tee existing.log
  grep -q QDMA_RD_WRAPPER_PASS existing.log

  touch "$out"
''
