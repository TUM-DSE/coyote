# Example 17's peer host bridge against an echoing far end (Verilator).
{ pkgs, coyoteRoot }:
pkgs.runCommand "coyote-peer-host-bridge-check" {
  nativeBuildInputs = [ pkgs.verilator pkgs.stdenv.cc pkgs.gnumake pkgs.python3 ];
} ''
  export TMPDIR=$PWD
  bash ${coyoteRoot}/examples/17_peer_bridge/hw/test/run_peer_host_bridge_test.sh | tee log
  grep -q '^PASS peer_host_bridge_tb' log
  touch "$out"
''
