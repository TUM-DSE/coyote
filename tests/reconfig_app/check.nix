{ pkgs, coyoteRoot }:
pkgs.runCommand "coyote-app-pr-ioctl-check"
  {
    nativeBuildInputs = [ pkgs.stdenv.cc ];
  }
  ''
    $CC -std=c11 -Wall -Wextra -Werror -pedantic \
      ${coyoteRoot}/tests/reconfig_app/ioctl_test.c \
      ${coyoteRoot}/driver/src/reconfig/reconfig_app_ioctl.c \
      -o app-pr-ioctl-test
    ./app-pr-ioctl-test
    touch "$out"
  ''
