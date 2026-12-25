{ pkgs, coyoteRoot }:
# The opt-in R5 recovery of provider reads failed closed across a transport-epoch step: the
# provider library and R5 transport build for the Cortex-R5 with and without it, and the data
# abort entry resumes exactly the SLVERR read of the provider window on the transport's load
# (Unicorn, Cortex-R5 model).
let
  py = pkgs.python3.withPackages (ps: [ ps.unicorn ps.pyelftools ]);
  fw = "${coyoteRoot}/sw/firmware/coprocessor";
  t = "${coyoteRoot}/tests/coprocessor_ports/r5_epoch_resume";
in
pkgs.runCommand "coyote-r5-provider-epoch-resume-check" {
  nativeBuildInputs = [ pkgs.gcc-arm-embedded py ];
} ''
  flags="-mcpu=cortex-r5 -marm -std=c11 -Wall -Wextra -Werror -ffreestanding -O2 -I${fw}"
  arm-none-eabi-gcc $flags -c ${fw}/provider.c -o provider.o
  arm-none-eabi-gcc $flags -c ${fw}/provider_transport_r5.c -o transport-default.o
  arm-none-eabi-gcc $flags -DCYT_PROVIDER_R5_RESUME_EPOCH_SLVERR -c ${fw}/provider_transport_r5.c -o transport-resume.o
  arm-none-eabi-gcc -mcpu=cortex-r5 -marm -nostdlib -Wl,-e,_start -Wl,--section-start=.vectors=0 -Wl,-Ttext=0x100 \
    ${t}/harness.S ${fw}/provider_transport_r5_resume.S -o resume.elf
  python3 -I ${t}/r5_epoch_resume_test.py resume.elf
  touch "$out"
''
