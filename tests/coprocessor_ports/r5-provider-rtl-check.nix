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
    --top-module r5_packet_queue_provider_tb -Mdir provider-obj -o sim \
    ${coyoteRoot}/hw/hdl/coprocessor/r5_packet_queue_provider.sv \
    ${coyoteRoot}/hw/tests/r5_packet_queue_provider_tb.sv > provider-verilator.log 2>&1
  ./provider-obj/sim | tee provider-sim.log
  grep -Fx 'r5_packet_queue_provider_tb: PASS' provider-sim.log

  verilator --binary --timing --assert -Wno-fatal -Wno-UNOPTFLAT -Wno-PINCONNECTEMPTY \
    --top-module r5_provider_c2h_tb -I${coyoteRoot}/hw/hdl/pkg -Mdir c2h-obj -o sim \
    ${coyoteRoot}/hw/tests/qdma_wr_test_pkg.sv \
    ${coyoteRoot}/hw/hdl/pkg/lynx_intf.sv \
    ${coyoteRoot}/hw/hdl/pkg/axi_intf.sv \
    ${coyoteRoot}/hw/hdl/static/qdma_wr_wrapper.sv \
    ${coyoteRoot}/hw/hdl/coprocessor/r5_packet_queue_provider.sv \
    ${coyoteRoot}/hw/tests/r5_provider_c2h_tb.sv > c2h-verilator.log 2>&1
  ./c2h-obj/sim | tee c2h-sim.log
  grep -Fx 'r5_provider_c2h_tb: PASS' c2h-sim.log

  python3 ${coyoteRoot}/tests/coprocessor_ports/r5_packet_validity_structure_test.py
  touch "$out"
''
