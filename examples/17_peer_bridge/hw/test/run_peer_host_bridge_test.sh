#!/usr/bin/env bash
# Device-free test of the example-17 host bridge against an echoing far end.
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd -- "$here/../../../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/peer-host-bridge.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
verilator --binary --timing -Wno-fatal -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC --top-module tb --Mdir "$work" \
  -I"$root/hw/hdl/pkg" \
  "$here/test_pkg.sv" "$root/hw/hdl/pkg/axi_intf.sv" "$root/hw/hdl/peer/peer_pkg.sv" \
  "$root/hw/tests/peer/xpm_sim_models.sv" "$root/hw/hdl/peer/peer_axis_skid_buffer.sv" \
  "$root/hw/hdl/peer/peer_aurora_width.sv" "$root/hw/hdl/peer/peer_frame_verdict.sv" \
  "$root/hw/hdl/peer/peer_frame_commit_buffer.sv" "$root/hw/hdl/peer/peer_aurora_transport.sv" \
  "$root/hw/tests/peer/peer_aurora_link_model.sv" \
  "$here/../src/hdl/peer_host_bridge.sv" "$here/peer_host_bridge_tb.sv"
"$work/Vtb"
