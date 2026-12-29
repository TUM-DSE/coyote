#!/usr/bin/env bash
# Device-free test of the Aurora peer transport against the link model.
set -euo pipefail
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/peer-aurora-transport.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
verilator --binary --timing --assert -Wno-fatal -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
  --top-module peer_aurora_transport_tb --Mdir "$work" \
  "$root/hw/hdl/peer/peer_pkg.sv" \
  "$root/hw/tests/peer/xpm_sim_models.sv" \
  "$root/hw/hdl/peer/peer_axis_skid_buffer.sv" \
  "$root/hw/hdl/peer/peer_aurora_width.sv" \
  "$root/hw/hdl/peer/peer_frame_verdict.sv" \
  "$root/hw/hdl/peer/peer_frame_commit_buffer.sv" \
  "$root/hw/hdl/peer/peer_aurora_transport.sv" \
  "$root/hw/tests/peer/peer_aurora_link_model.sv" \
  "$root/hw/tests/peer/peer_aurora_transport_tb.sv"
"$work/Vpeer_aurora_transport_tb"
