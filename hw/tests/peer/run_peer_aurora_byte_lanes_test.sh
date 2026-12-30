#!/usr/bin/env bash
# Wire-contract check of the Aurora byte-lane mapping.
set -euo pipefail
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/peer-byte-lanes.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
verilator --binary --timing -Wno-fatal --top-module peer_aurora_byte_lanes_tb --Mdir "$work" \
  "$root/hw/hdl/peer/peer_aurora_byte_lanes.sv" \
  "$root/hw/tests/peer/peer_aurora_byte_lanes_tb.sv"
"$work/Vpeer_aurora_byte_lanes_tb"
