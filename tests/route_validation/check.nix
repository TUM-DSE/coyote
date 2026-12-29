{ runCommand, tcl, coreutils }:
runCommand "coyote-route-validation" {
  nativeBuildInputs = [ tcl coreutils ];
  source = ../..;
} ''
  tclsh "$source/tests/route_validation/template_contract.tcl" \
    "$source/scripts/base.tcl.in" \
    "$source/scripts/impl/pnr_shell.tcl.in" \
    "$source/scripts/impl/physical_stage.tcl.in" \
    "$source/scripts/dyn/flow_app_link.tcl.in" \
    "$source/scripts/dyn/flow_dyn_link_ultrascale_plus.tcl.in" \
    "$source/scripts/dyn/flow_dyn_link_versal.tcl.in" \
    "$source/scripts/dyn/flow_dyn_finalize.tcl.in" \
    "$source/scripts/dyn/flow_app.tcl.in" \
    "$source/scripts/dyn/flow_dyn_ultrascale_plus.tcl.in" \
    "$source/scripts/dyn/flow_dyn_versal.tcl.in" \
    "$source/scripts/impl/bitgen.tcl.in" \
    "$source/cmake/FindCoyoteHW.cmake"
  touch "$out"
''
