{ runCommand, tcl, jq, coreutils }:
runCommand "coyote-app-link-integrity" {
  nativeBuildInputs = [ tcl jq coreutils ];
  source = ../..;
} ''
  tclsh "$source/tests/app_link_integrity/template_contract.tcl" \
    "$source/scripts/dyn/app_link_integrity.tcl" \
    "$source/scripts/dyn/flow_app_link.tcl.in" \
    "$source/cmake/FindCoyoteHW.cmake" \
    "$source/tests/app_link_integrity/fixtures/u280.tcl" \
    "$source/tests/app_link_integrity/fixtures/v80.tcl"
  touch "$out"
''
