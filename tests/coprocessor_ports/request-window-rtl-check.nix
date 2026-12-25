{ pkgs, coyoteRoot }:
pkgs.runCommand "coyote-r5-request-window-rtl-sim" {
  nativeBuildInputs = [
    pkgs.verilator
    pkgs.gnumake
    pkgs.gcc
    pkgs.python3
  ];
} ''
  set -euo pipefail
  for window in 1 0; do
    verilator --binary --timing --assert -Wno-fatal -Wno-UNOPTFLAT -Wno-PINCONNECTEMPTY \
      --top-module r5_request_window_tb -GREQUEST_WINDOW=$window -Mdir window-$window-obj -o sim \
      ${coyoteRoot}/hw/hdl/coprocessor/r5_request_window.sv \
      ${coyoteRoot}/hw/hdl/coprocessor/r5_packet_queue_provider.sv \
      ${coyoteRoot}/hw/hdl/coprocessor/r5_provider_mover.sv \
      ${coyoteRoot}/hw/tests/r5_request_window_tb.sv > window-$window-verilator.log 2>&1
    ./window-$window-obj/sim | tee window-$window-sim.log
    grep -Fx 'r5_request_window_tb: PASS' window-$window-sim.log
  done
  touch "$out"
''
