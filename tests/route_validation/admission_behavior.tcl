# Exercised by template_contract.tcl with the current producer procedures.
eval [extract_proc $base implementation_route_count]
eval [extract_proc $base require_complete_routing]
eval [extract_proc $base require_application_partition_layout]
eval [extract_proc $base require_clean_bitstream_drc]
array set cfg {require_application_partition_layout 0}
set bad_route ""
proc report_route_status {args} {
    set kind [lindex $args end]
    if {$::bad_route eq "unavailable"} {error "route query unavailable"}
    if {$kind eq $::bad_route} {return {net_a}}
    return {}
}
require_complete_routing
foreach bad_route {UNROUTED PARTIAL CONFLICTS ANTENNAS GAPS UNPLACED UNPLACED_ALL unavailable} {
    require_equal [catch {require_complete_routing}] 1 "reject $bad_route routing"
}
rename report_route_status {}
# Execute the shared native link admission procedure against counter changes.
eval [extract_proc $base require_clean_application_link]
rename require_application_partition_layout saved_require_application_partition_layout
proc require_application_partition_layout {path} {}
proc get_msg_config {args} {
    if {[lindex $args 0] eq "-id"} {return $::xdc_count}
    return $::error_count
}
foreach {error_count xdc_count reject} {3 2 0 4 2 1 3 3 1} {
    require_equal [catch {require_clean_application_link 3 2 unused.rpt}] $reject "native message admission"
}
rename get_msg_config {}
rename require_application_partition_layout {}
rename saved_require_application_partition_layout require_application_partition_layout
set checks {HDPR-6}
set violations {}
proc get_drc_checks {pattern} {return $::checks}
proc report_drc {args} {}
proc get_drc_violations {args} {
    set filter [lindex $args end]
    if {$filter ni {{SEVERITY == Error || SEVERITY == "Critical Warning"} {SEVERITY == Error}}} {
        error "unexpected DRC severity filter: $filter"
    }
    return $::violations
}
proc get_property {property violation} {return $violation}
set report_path [file join [pwd] application_partition_drc.rpt]
require_application_partition_layout $report_path
set violations {bitstream_error}
require_equal [catch {require_clean_bitstream_drc bitstream_checks}] 1 \
    "bitstream DRC errors remain fatal"
set violations {}
set violations {illegal_geometry}
require_equal [catch {require_application_partition_layout $report_path}] 0 "warn on illegal geometry by default"
set cfg(require_application_partition_layout) 1
require_equal [catch {require_application_partition_layout $report_path}] 1 "strictly reject illegal geometry"
set cfg(require_application_partition_layout) 0
set violations {}
set checks {}
require_equal [catch {require_application_partition_layout $report_path}] 1 "reject unavailable HDPR checks"
set checks {HDPR-6}
proc report_drc {args} {error "Vivado report_drc failed"}
require_equal [catch {require_application_partition_layout $report_path}] 1 "do not swallow Vivado DRC report errors"
foreach command {get_drc_checks report_drc get_drc_violations} {rename $command {}}

eval [extract_proc $base require_timing_closure]
set cfg(require_timing_closure) project
set cfg(en_timing_check) 0
set timing_slacks [dict create max -0.25 min 0.1]
proc get_timing_paths {args} {return [list [lindex $args 1]]}
proc get_property {property delay_type} {return [dict get $::timing_slacks $delay_type]}
require_equal [catch {require_timing_closure fixture}] 0 "warn on negative timing slack by default"
set cfg(require_timing_closure) 1
require_equal [catch {require_timing_closure fixture}] 1 "strictly reject negative timing slack"
proc get_timing_paths {args} {error "Vivado timing query failed"}
require_equal [catch {require_timing_closure fixture}] 1 "do not swallow Vivado timing query errors"
rename get_timing_paths {}
rename get_property {}

set user_source [read_source [file join $script_root cr_prjcts cr_user.tcl.in]]
eval [extract_proc $user_source expose_generated_marker_defines]
set fixture [file join [pwd] generated-markers.sv]
set fd [open $fixture w]
puts $fd {`define ENABLED
  `define SECOND
`define ENABLED
`define VALUED 1
`define FUNCTION(x) x
// `define COMMENTED}
close $fd
set defines {CALLER VALUE=1}
proc get_property {property fileset} {return $::defines}
proc set_property {property value fileset} {set ::defines $value}
require_equal [expose_generated_marker_defines $fixture sources_1] {CALLER VALUE=1 ENABLED SECOND} "preserve caller defines and expose only markers"
require_equal [expose_generated_marker_defines $fixture sources_1] $defines "idempotent marker exposure"
set defines {CALLER ENABLED=1 VALUE=1}
require_equal [expose_generated_marker_defines $fixture sources_1] {CALLER ENABLED=1 VALUE=1 SECOND} "preserve explicit caller marker value without a bare duplicate"
require_equal [expose_generated_marker_defines $fixture sources_1] $defines "idempotent valued marker exposure"
file delete $fixture
require_equal [catch {expose_generated_marker_defines $fixture sources_1}] 1 "reject missing generated package"
rename get_property {}
rename set_property {}
puts "ADMISSION_BEHAVIOR_PASS"
