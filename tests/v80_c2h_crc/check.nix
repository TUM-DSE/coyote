{ pkgs, coyoteRoot }:
pkgs.runCommand "coyote-v80-c2h-crc-check" {
  nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.jinja2 ])) ];
} ''
  python3 ${coyoteRoot}/tests/v80_c2h_crc/check.py ${coyoteRoot}
  touch "$out"
''
