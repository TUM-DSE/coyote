{ pkgs, coyoteRoot }:
pkgs.runCommand "coyote-local-copies-check"
  {
    nativeBuildInputs = [
      pkgs.verilator
      pkgs.stdenv.cc
      pkgs.gnumake
      pkgs.python3
    ];
  }
  ''
    echo 'package lynxTypes; parameter integer N_REGIONS = 3; endpackage' > types.sv
    verilator --binary --timing --assert -Wno-fatal --top-module tb \
      types.sv \
      ${coyoteRoot}/hw/hdl/common/regs/reset_pipe.sv \
      ${coyoteRoot}/hw/hdl/common/decouplers/dcpl_copy.sv \
      ${coyoteRoot}/tests/local_copies/tb.sv
    ./obj_dir/Vtb
    touch "$out"
  ''
