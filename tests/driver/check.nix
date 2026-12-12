{ pkgs, coyoteRoot }:
let
  kernel = pkgs.linuxPackages_6_12.kernel;
in
pkgs.stdenv.mkDerivation {
  pname = "coyote-versal-driver-build-check";
  version = "0.1.0";
  src = coyoteRoot + "/driver";
  nativeBuildInputs = kernel.moduleBuildDependencies;
  dontConfigure = true;
  dontStrip = true;
  dontFixup = true;
  enableParallelBuilding = true;
  makeFlags = [
    "TARGET_PLATFORM=versal"
    "DRIVER_VARIANT=versal"
    "KERNELDIR=${kernel.dev}/lib/modules/${kernel.modDirVersion}/build"
  ];
  installPhase = ''
    runHook preInstall
    install -Dm0644 build/coyote_driver_versal.ko "$out/coyote_driver_versal.ko"
    runHook postInstall
  '';
}
