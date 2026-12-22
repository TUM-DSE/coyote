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
    # Copies must stay separate cells; flattened copies are merged by
    # synthesis and one register then drives every decoupler group.
    grep -B1 'module dcpl_copy' ${coyoteRoot}/hw/hdl/common/decouplers/dcpl_copy.sv \
      | grep -F '(* KEEP_HIERARCHY = "yes" *)' >/dev/null || {
      echo 'dcpl_copy lost KEEP_HIERARCHY: copies would be merged' >&2
      exit 1
    }
    touch "$out"
  ''
