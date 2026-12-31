{
  description = "Coyote hardware source regression checks";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/0c88e1f2bdb93d5999019e99cb0e61e1fe2af4c5";

  outputs = { self, nixpkgs }:
    {
      checks = nixpkgs.lib.genAttrs [ "x86_64-linux" "aarch64-linux" ] (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
          check = path: import (self + path) { inherit pkgs; coyoteRoot = self; };
        in {
          debug-routing = pkgs.callPackage ./tests/debug_routing/check.nix { };
          region-flow = pkgs.callPackage ./tests/region_flow/check.nix { };
          app-link-integrity = pkgs.callPackage ./tests/app_link_integrity/check.nix { };
          route-validation = pkgs.callPackage ./tests/route_validation/check.nix { };
          application-reset = check "/tests/application_reset_copies/check.nix";
          application-reset-configuration = check "/tests/application_reset_copies/configuration.nix";
          shared-configuration = check "/tests/shared_configuration/check.nix";
          provider-firmware = check "/tests/coprocessor_ports/firmware-check.nix";
          provider-rtl = check "/tests/coprocessor_ports/r5-provider-rtl-check.nix";
          provider-r5-epoch-resume = check "/tests/coprocessor_ports/r5-epoch-resume-check.nix";
          write-credits = check "/tests/write_credits/check.nix";
          user-host-forward = check "/tests/user_host_forward/check.nix";
          debug-reset = check "/tests/debug_reset_copies/check.nix";
          v80-c2h-crc = check "/tests/v80_c2h_crc/check.nix";
          control-fanout = check "/tests/control_fanout/check.nix";
          axis-decoupler = check "/tests/axis_decoupler/check.nix";
          local-copies = check "/tests/local_copies/check.nix";
          apu-direct-control = check "/tests/apu_direct_control/check.nix";
          app-pr-ioctl = check "/tests/reconfig_app/check.nix";
          rpu-direct-control = check "/tests/rpu_direct_control/check.nix";
          device-namespace = check "/tests/device_namespace/check.nix";
          peer-host-bridge = check "/tests/peer_host_bridge/check.nix";
        } // nixpkgs.lib.optionalAttrs (system == "x86_64-linux") {
          driver-module = check "/tests/driver/check.nix";
        }
      );
    };
}
