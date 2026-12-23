# CPM DMA shim timing guard. The procedures are extracted from base.tcl.in and the
# validate branch of physical_stage.tcl.in runs unmodified; only Vivado object and
# timing queries are mocked. Sourced by template_contract.tcl.
set cpm_fixture [file join [pwd] cpm-dma-interface-timing]
file mkdir $cpm_fixture
set cpm_base [open [file join $cpm_fixture base.tcl] w]
foreach name {
    cpm_dma_sub_block require_cpm_dma_interface_timing
    implementation_route_count require_complete_routing require_clean_bitstream_drc
} {
    puts $cpm_base [extract_proc $base $name]
}
puts $cpm_base {
    array set cfg {cores 1 fpga_arch versal}
    set clr_error 9
}
close $cpm_base

eval [extract_proc $base cpm_dma_sub_block]
require_equal [cpm_dma_sub_block {inst/cpm_0/inst/qdma_1_wrapper_i/AXIST.u_demux/u_h2c_axis_desegmenter/beat_reg[3]/D}] \
    "AXIST.u_demux/u_h2c_axis_desegmenter" "shim sub-block with bit index folded"
require_equal [cpm_dma_sub_block {inst/cpm_0/inst/qdma_0_wrapper_i/AXIST.u_demux/fab_in_reg_12/D}] \
    "AXIST.u_demux/fab_in_reg" "dma0 wrapper sub-block with register index folded"
require_equal [cpm_dma_sub_block {inst/cpm_0/inst/CPM_INST/IN0}] "CPM5 hard block" "hard block pin"

# Mocked netlist. Shim cells are the sequential cells of the qdma wrapper; the hard
# block is CPM_INST. Each path record is {delay_type startpoint endpoint slack}.
set cpm_mocks {
    proc under {pin cells} {
        foreach cell $cells {
            if {[string first "$cell/" $pin] == 0} { return 1 }
        }
        return 0
    }
    proc get_cells {args} {
        set filter [lindex $args end]
        if {[string first IS_SEQUENTIAL $filter] >= 0} { return $::shim }
        if {[string first CPM_INST $filter] >= 0} { return $::hard }
        error "unexpected get_cells filter: $filter"
    }
    proc get_timing_paths {args} {
        set delay_type max
        set to {}
        set from {}
        foreach {option value} $args {
            switch -- $option {
                -delay_type { set delay_type $value }
                -to { set to $value }
                -from { set from $value }
                -max_paths - -nworst {}
                default { error "unexpected get_timing_paths option $option" }
            }
        }
        set result {}
        set index -1
        foreach record $::paths {
            incr index
            lassign $record record_delay start end slack
            if {$record_delay ne $delay_type} { continue }
            if {[llength $to] && ![under $end $to]} { continue }
            if {[llength $from] && ![under $start $from]} { continue }
            set handle "path$index"
            set ::prop($handle,STARTPOINT_PIN) $start
            set ::prop($handle,ENDPOINT_PIN) $end
            set ::prop($handle,SLACK) $slack
            lappend result $handle
        }
        return $result
    }
    proc get_property {property object} {
        if {[info exists ::prop($object,$property)]} { return $::prop($object,$property) }
        if {$property eq "NAME"} { return $object }
        error "unexpected property $property on $object"
    }
    proc get_drc_violations {args} { return {} }
    proc get_msg_config {args} { return 0 }
    proc report_route_status {args} { return {} }
    proc report_bitstream_drc {args} {}
    proc write_implementation_observations {args} {}
    proc require_timing_closure {label} { return 1 }
    proc set_param {args} {}
    proc open_checkpoint {args} {}
    proc write_checkpoint {args} {}
    proc close_project {} {}
    proc color {color message} { return $message }
    proc exit {status} { set ::exit_status $status; return -code error -errorcode FIXTURE_EXIT "exit $status" }
    rename puts builtin_puts
    proc puts {args} {
        if {[llength $args] == 1} { lappend ::console [lindex $args 0]; return }
        builtin_puts {*}$args
    }
    set console {}
}

set cpm_shim_a {inst/cpm_0/inst/qdma_1_wrapper_i/AXIST.u_demux/u_h2c_axis_desegmenter/beat_reg[3]}
set cpm_shim_b {inst/cpm_0/inst/qdma_1_wrapper_i/AXIST.u_demux/mdma_h2c_byp_in_reg[0]}
set cpm_hard {inst/cpm_0/inst/CPM_INST}
set cpm_outside {inst/static/other_reg[0]}

# Runs the physical validate branch with enforcement off and returns the observed result.
proc run_cpm_case {name shim paths allow_violation} {
    global cpm_fixture cpm_mocks physical_path cpm_shim_a cpm_shim_b cpm_hard cpm_outside
    set dir [file join $cpm_fixture $name]
    file delete -force $dir
    file mkdir $dir
    file copy -force [file join $cpm_fixture base.tcl] [file join $dir base.tcl]
    set child [interp create]
    $child eval $cpm_mocks
    $child eval [list set ::shim $shim]
    $child eval [list set ::hard [list $cpm_hard]]
    $child eval [list set ::paths $paths]
    foreach {variable value} [list \
        CMAKE_BINARY_DIR $dir \
        IMPLEMENTATION_PHASE validate \
        IMPLEMENTATION_INPUT_DCP [file join $dir input.dcp] \
        IMPLEMENTATION_OUTPUT_DCP [file join $dir output.dcp] \
        IMPLEMENTATION_COMPLETION_PATH [file join $dir complete] \
        IMPLEMENTATION_REPORT_DIR $dir \
        IMPLEMENTATION_REPORT_SUFFIX {} \
        IMPLEMENTATION_LABEL fixture \
        IMPLEMENTATION_DRC_NAME fixture_drc \
        IMPLEMENTATION_VALIDATION_SUMMARY [file join $dir summary.json] \
        IMPLEMENTATION_TELEMETRY_PATH [file join $dir telemetry.json] \
        IMPLEMENTATION_INCREMENTAL_MODE none \
        IMPLEMENTATION_INCREMENTAL_REFERENCE_DCP {} \
        IMPLEMENTATION_ENFORCE_TIMING 0 \
        ALLOW_CPM_DMA_INTERFACE_TIMING_VIOLATION $allow_violation] {
        $child eval [list set $variable $value]
    }
    set result [catch {$child eval [list source $physical_path]} reason options]
    if {$result != 1 || [dict get $options -errorcode] ne "FIXTURE_EXIT"} {
        puts stderr "$name: physical runner did not finish: $reason"
        exit 1
    }
    set console [$child eval {set console}]
    interp delete $child
    set fd [open [file join $dir summary.json] r]
    set summary [read $fd]
    close $fd
    regexp {"outcome": "([^"]+)"} $summary ignored outcome
    set report [file join $dir shell_cpm_dma_interface_timing.rpt]
    set report_text ""
    if {[file exists $report]} {
        set fd [open $report r]
        set report_text [read $fd]
        close $fd
    }
    return [dict create outcome $outcome summary $summary report_exists [file exists $report] \
        report $report_text console $console]
}

proc require_cpm_text {text needle label} {
    if {[string first $needle $text] < 0} {
        puts stderr "$label: missing '$needle' in: $text"
        exit 1
    }
}

set clean_paths [list \
    [list max $cpm_outside $cpm_shim_a/D 0.412] \
    [list min $cpm_outside $cpm_shim_a/D 0.013] \
    [list max $cpm_shim_b/Q $cpm_hard/IN0 0.250] \
    [list min $cpm_shim_b/Q $cpm_hard/IN0 0.020] \
    [list max $cpm_shim_b/Q $cpm_outside/D 0.300] \
    [list min $cpm_shim_b/Q $cpm_outside/D 0.030]]
set fabric_fail_paths [list \
    [list max $cpm_outside $cpm_shim_a/D 0.412] \
    [list min $cpm_outside $cpm_shim_a/D 0.013] \
    [list max $cpm_shim_b/Q $cpm_outside/D -0.200] \
    [list min $cpm_shim_b/Q $cpm_outside/D 0.030]]
set setup_paths [list \
    [list max $cpm_outside $cpm_shim_a/D -1.124] \
    [list min $cpm_outside $cpm_shim_a/D 0.013]]
set hold_paths [list \
    [list max $cpm_outside $cpm_shim_a/D 0.412] \
    [list min $cpm_outside $cpm_shim_a/D -0.031]]
set boundary_paths [list \
    [list max $cpm_outside $cpm_shim_a/D 0.412] \
    [list min $cpm_outside $cpm_shim_a/D 0.013] \
    [list max $cpm_shim_b/Q $cpm_hard/IN0 -0.050]]

# Clean shim: accepted, and the per-sub-block report is still written.
set clean [run_cpm_case clean [list $cpm_shim_a $cpm_shim_b] $clean_paths 0]
require_equal [dict get $clean outcome] accepted "clean shim outcome"
require_equal [dict get $clean report_exists] 1 "clean shim report"
require_cpm_text [dict get $clean report] "setup failing endpoints: 0" "clean shim report"
require_cpm_text [dict get $clean report] "hold failing endpoints: 0" "clean shim report"
require_cpm_text [dict get $clean report] "from shim: AXIST.u_demux/mdma_h2c_byp_in_reg -> fabric" "clean shim-to-fabric row"
require_cpm_text [dict get $clean summary] {"reasons": []} "clean shim reasons"

# Failing setup in the shim rejects with enforcement off.
set setup [run_cpm_case setup_fail [list $cpm_shim_a $cpm_shim_b] $setup_paths 0]
require_equal [dict get $setup outcome] rejected "shim setup failure outcome"
require_cpm_text [dict get $setup summary] "CPM DMA shim timing violates the interface rule" "shim setup reason"
require_cpm_text [dict get $setup report] "setup failing endpoints: 1 (worst -1.124 ns)" "shim setup report"
require_cpm_text [dict get $setup report] "AXIST.u_demux/u_h2c_axis_desegmenter" "shim setup sub-block row"

# A failing shim-to-fabric path rejects even though no shim endpoint fails.
set fabric [run_cpm_case fabric_fail [list $cpm_shim_a $cpm_shim_b] $fabric_fail_paths 0]
require_equal [dict get $fabric outcome] rejected "shim-to-fabric failure outcome"
require_cpm_text [dict get $fabric summary] "CPM DMA shim timing violates the interface rule" "shim-to-fabric reason"
require_cpm_text [dict get $fabric report] "setup failing endpoints: 1 (worst -0.200 ns)" "shim-to-fabric report"
require_cpm_text [dict get $fabric report] "from shim: AXIST.u_demux/mdma_h2c_byp_in_reg -> fabric" "shim-to-fabric row"

# Failing hold in the shim rejects with enforcement off.
set hold [run_cpm_case hold_fail [list $cpm_shim_a $cpm_shim_b] $hold_paths 0]
require_equal [dict get $hold outcome] rejected "shim hold failure outcome"
require_cpm_text [dict get $hold report] "hold failing endpoints: 1" "shim hold report"

# A failing shim-to-CPM5 path rejects even when every shim endpoint meets timing.
set boundary [run_cpm_case boundary_fail [list $cpm_shim_a $cpm_shim_b] $boundary_paths 0]
require_equal [dict get $boundary outcome] rejected "shim-to-CPM5 failure outcome"
require_cpm_text [dict get $boundary report] "to CPM5: AXIST.u_demux/mdma_h2c_byp_in_reg" "boundary sub-block row"
# The shim-to-CPM5 path is counted once, as a CPM5 row, not again as shim-to-fabric.
require_cpm_text [dict get $boundary report] "setup failing endpoints: 1 (worst -0.050 ns)" "boundary counted once"
if {[string first "-> fabric" [dict get $boundary report]] >= 0} {
    puts stderr "boundary path double counted as shim-to-fabric"
    exit 1
}

# Designs without a CPM DMA shim are unaffected: no report, no reason.
set absent [run_cpm_case no_shim {} {} 0]
require_equal [dict get $absent outcome] accepted "no shim outcome"
require_equal [dict get $absent report_exists] 0 "no shim report"
require_cpm_text [dict get $absent summary] {"reasons": []} "no shim reasons"

# Opt-out keeps the report, warns loudly, and accepts the image for diagnostics.
set optout [run_cpm_case opt_out [list $cpm_shim_a $cpm_shim_b] $setup_paths 1]
require_equal [dict get $optout outcome] accepted "opt-out outcome"
require_equal [dict get $optout report_exists] 1 "opt-out report"
require_cpm_text [dict get $optout report] "allow_violation: 1" "opt-out report"
require_cpm_text [dict get $optout summary] {"reasons": []} "opt-out reasons"
set warned 0
foreach line [dict get $optout console] {
    if {[string first "** WARNING: CPM DMA shim timing violates" $line] == 0} { set warned 1 }
}
require_equal $warned 1 "opt-out loud warning"

puts "CPM_DMA_TIMING_BEHAVIOR_PASS"
