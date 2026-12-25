{ pkgs, coyoteRoot }:
pkgs.runCommand "coyote-r5-provider-firmware-check" {
  nativeBuildInputs = [ pkgs.stdenv.cc ];
} ''
  $CC -std=c11 -Wall -Wextra -Werror -UNDEBUG \
    -I${coyoteRoot}/sw/firmware/coprocessor \
    ${coyoteRoot}/tests/coprocessor_ports/firmware_provider_test.c \
    ${coyoteRoot}/sw/firmware/coprocessor/provider.c \
    -o firmware-provider-test
  ./firmware-provider-test
  $CC -std=c11 -Wall -Wextra -Werror -UNDEBUG -DCYT_PROVIDER_MOVER_STATUS_POLL=1 \
    -I${coyoteRoot}/sw/firmware/coprocessor \
    ${coyoteRoot}/tests/coprocessor_ports/firmware_provider_test.c \
    ${coyoteRoot}/sw/firmware/coprocessor/provider.c \
    -o firmware-provider-test-status-poll
  ./firmware-provider-test-status-poll
  touch "$out"
''
