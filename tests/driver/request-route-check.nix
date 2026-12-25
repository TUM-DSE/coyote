{ pkgs, coyoteRoot }:
# The Versal driver with the R5 provider request route mapping (MMAP_REQUEST_WINDOW).
(import ./check.nix { inherit pkgs coyoteRoot; }).overrideAttrs (old: {
  pname = "coyote-versal-driver-request-route-build-check";
  makeFlags = old.makeFlags ++ [ "EN_V80_R5_PROVIDER_REQUEST_ROUTE=1" ];
})
