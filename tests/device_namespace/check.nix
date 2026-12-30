{ pkgs, coyoteRoot }:
pkgs.runCommandCC "coyote-device-namespace-check" {
  nativeBuildInputs = [ pkgs.python3 ];
} ''
  python3 -I ${coyoteRoot}/tests/device_namespace_test.py | tee "$out"
''
