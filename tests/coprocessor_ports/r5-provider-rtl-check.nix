{ pkgs, coyoteRoot }:
pkgs.runCommand "coyote-r5-provider-rtl-sim" {
  nativeBuildInputs = [
    pkgs.verilator
    pkgs.gnumake
    pkgs.gcc
    pkgs.python3
  ];
} ''
  set -euo pipefail
  verilator --binary --timing --assert -Wno-fatal -Wno-UNOPTFLAT -Wno-PINCONNECTEMPTY \
    --top-module r5_packet_queue_provider_tb -Mdir obj -o sim \
    ${coyoteRoot}/hw/hdl/coprocessor/r5_packet_queue_provider.sv \
    ${coyoteRoot}/hw/tests/r5_packet_queue_provider_tb.sv > verilator.log 2>&1
  ./obj/sim | tee sim.log
  grep -Fx 'r5_packet_queue_provider_tb: PASS' sim.log
  python3 ${coyoteRoot}/tests/coprocessor_ports/r5_packet_validity_structure_test.py
  touch "$out"
''
