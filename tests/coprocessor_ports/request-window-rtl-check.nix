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
  for config in "1 512" "1 64" "0 512"; do
    set -- $config
    window=$1
    host=$2
    verilator --binary --timing --assert -Wno-fatal -Wno-UNOPTFLAT -Wno-PINCONNECTEMPTY \
      --top-module r5_request_window_tb -GREQUEST_WINDOW=$window -GHOST_BITS=$host \
      -Mdir window-$window-$host-obj -o sim \
      ${coyoteRoot}/hw/hdl/coprocessor/r5_request_window.sv \
      ${coyoteRoot}/hw/hdl/coprocessor/r5_packet_queue_provider.sv \
      ${coyoteRoot}/hw/hdl/coprocessor/r5_provider_mover.sv \
      ${coyoteRoot}/hw/tests/r5_request_window_tb.sv > window-$window-$host-verilator.log 2>&1
    ./window-$window-$host-obj/sim | tee window-$window-$host-sim.log
    grep -Fx 'r5_request_window_tb: PASS' window-$window-$host-sim.log
  done

  verilator --binary --timing --assert -Wno-fatal -Wno-UNOPTFLAT -Wno-PINCONNECTEMPTY \
    --top-module r5_request_window_axi_tb -Mdir axi-obj -o sim \
    ${coyoteRoot}/hw/hdl/coprocessor/r5_request_window_axi.sv \
    ${coyoteRoot}/hw/hdl/coprocessor/r5_request_window.sv \
    ${coyoteRoot}/hw/tests/r5_request_window_axi_tb.sv > axi-verilator.log 2>&1
  ./axi-obj/sim | tee axi-sim.log
  grep -Fx 'r5_request_window_axi_tb: PASS' axi-sim.log
  # AXI leg into the window, the packet queue and the provider, with DMA requests
  # on the request stream at the same time. SHORT_PULL=1 adds the window request
  # answered via short pull (provider feature bit 5), with DMA beats during the pull.
  for short_pull in 0 1; do
    verilator --binary --timing --assert -Wno-fatal -Wno-UNOPTFLAT -Wno-PINCONNECTEMPTY \
      --top-module r5_request_route_tb -GSHORT_PULL=$short_pull -Mdir route-$short_pull-obj -o sim \
      ${coyoteRoot}/hw/hdl/coprocessor/r5_request_window_axi.sv \
      ${coyoteRoot}/hw/hdl/coprocessor/r5_request_window.sv \
      ${coyoteRoot}/hw/hdl/coprocessor/r5_packet_queue_provider.sv \
      ${coyoteRoot}/hw/hdl/coprocessor/r5_provider_mover.sv \
      ${coyoteRoot}/hw/tests/r5_request_route_tb.sv > route-$short_pull-verilator.log 2>&1
    ./route-$short_pull-obj/sim | tee route-$short_pull-sim.log
    grep -Fx 'r5_request_route_tb: PASS' route-$short_pull-sim.log
  done

  # Host helper: sendRequestWindow against a plain buffer, generic and AVX-512 builds. The two
  # warnings it disables come from existing sw/include/coyote/cDefs.hpp code.
  g++ -std=c++17 -Wall -Wextra -Werror -Wno-missing-field-initializers -Wno-strict-aliasing \
    -I${coyoteRoot}/sw/include ${coyoteRoot}/tests/coprocessor_ports/request_window_test.cpp -o host-window
  ./host-window | tee host-window.log
  grep -Fx 'r5_request_window_test: PASS' host-window.log
  g++ -std=c++17 -Wall -Wextra -Werror -Wno-missing-field-initializers -Wno-strict-aliasing -mavx512f \
    -I${coyoteRoot}/sw/include ${coyoteRoot}/tests/coprocessor_ports/request_window_test.cpp -o host-window-avx512

  touch "$out"
''
