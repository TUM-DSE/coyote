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

  verilator --binary --timing --assert -Wno-fatal -Wno-UNOPTFLAT -Wno-PINCONNECTEMPTY \
    --top-module coprocessor_port_gateway_tb -Mdir gateway-obj -o sim \
    ${coyoteRoot}/hw/hdl/coprocessor/coprocessor_port_gateway.sv \
    ${coyoteRoot}/hw/tests/coprocessor_port_gateway_tb.sv > gateway-verilator.log 2>&1
  ./gateway-obj/sim | tee gateway-sim.log
  grep -Fx 'COPROCESSOR_PORT_GATEWAY_PASS' gateway-sim.log

  for bits in 128 64; do
    verilator --binary --timing --assert -Wno-fatal -Wno-UNOPTFLAT -Wno-PINCONNECTEMPTY \
      --top-module r5_provider_mover_tb -GMOVER_BITS=$bits -Mdir mover-$bits-obj -o sim \
      ${coyoteRoot}/hw/hdl/coprocessor/r5_provider_mover.sv \
      ${coyoteRoot}/hw/hdl/coprocessor/r5_packet_queue_provider.sv \
      ${coyoteRoot}/hw/tests/r5_provider_mover_tb.sv > mover-$bits-verilator.log 2>&1
    ./mover-$bits-obj/sim | tee mover-$bits-sim.log
    grep -Fx 'r5_provider_mover_tb: PASS' mover-$bits-sim.log
  done

  python3 ${coyoteRoot}/tests/coprocessor_ports/r5_packet_validity_structure_test.py
  touch "$out"
''
