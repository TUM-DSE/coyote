if {$argc != 5} {
    puts stderr "usage: template_contract.tcl APP_LINK_INTEGRITY.tcl FLOW_APP_LINK.tcl FindCoyoteHW.cmake U280_FIXTURE.tcl V80_FIXTURE.tcl"
    exit 2
}

lassign $argv helper_path flow_path cmake_path u280_fixture_path v80_fixture_path

proc read_source {path} {
    set fd [open $path r]
    set source [read $fd]
    close $fd
    if {![info complete $source]} {
        error "incomplete Tcl source: $path"
    }
    return $source
}

proc require_true {condition label} {
    if {!$condition} {
        error "$label"
    }
}

proc require_equal {actual expected label} {
    if {$actual ne $expected} {
        error "$label: expected '$expected', got '$actual'"
    }
}

proc require_text {source needle label} {
    if {[string first $needle $source] < 0} {
        error "$label is missing '$needle'"
    }
}

proc require_order {source needles label} {
    set previous -1
    foreach needle $needles {
        set current [string first $needle $source]
        if {$current < 0 || $current <= $previous} {
            error "$label does not preserve required order at '$needle'"
        }
        set previous $current
    }
}

proc load_fixture {path} {
    source $path
    return [dict create \
        name $fixture_name \
        architecture $fixture_architecture \
        part $fixture_part \
        expectedDensity $fixture_expected_density \
        boundaryRegions $fixture_boundary_regions \
        placementRecords $fixture_placement_records \
        routingRecords $fixture_routing_records]
}

proc reverse_boundary_fixture {regions} {
    set reversed {}
    foreach region [lreverse $regions] {
        dict set region pins [lreverse [dict get $region pins]]
        dict set region gridRanges [lreverse [dict get $region gridRanges]]
        dict set region derivedRanges [lreverse [dict get $region derivedRanges]]
        lappend reversed $region
    }
    return $reversed
}

proc mutate_boundary_location {regions} {
    set region [lindex $regions 0]
    set pins [dict get $region pins]
    set pin [lindex $pins 0]
    dict set pin locations [list INT_X999Y999/DRIFT]
    lset pins 0 $pin
    dict set region pins $pins
    lset regions 0 $region
    return $regions
}

# Gives the first pin without a physical location one, or returns {} when
# every pin is placed.
proc mutate_unplaced_location {regions} {
    set region [lindex $regions 0]
    set pins [dict get $region pins]
    for {set i 0} {$i < [llength $pins]} {incr i} {
        set pin [lindex $pins $i]
        if {[llength [dict get $pin locations]] == 0} {
            dict set pin locations [list INT_X999Y999/NEW]
            lset pins $i $pin
            dict set region pins $pins
            lset regions 0 $region
            return $regions
        }
    }
    return {}
}

proc mutate_placement {records} {
    set record [lindex $records 0]
    lset record 3 SLICE_X999Y999
    lset records 0 $record
    return $records
}

# A net that lost its fixed routing drops out of the protected set.
proc mutate_routing {records} {
    return [lrange $records 1 end]
}

proc require_json {path expression label} {
    if {[catch {exec jq -e $expression $path} output]} {
        error "$label: $output"
    }
}

set helper [read_source $helper_path]
source $helper_path
set flow [read_source $flow_path]
set cmake [read_source $cmake_path]

foreach required {
    app_link_integrity_capture_boundary
    {app_link_integrity_property $pblock PARENT]}
    HD.PARTPIN_LOCS
    IS_LOC_FIXED
    IS_BEL_FIXED
    IS_ROUTE_FIXED
    FIXED_ROUTE
    locationsPerMillionPblockSites
    get_dfx_footprint
    {-overlap -quiet}
    BUFGCE_DIV
    pr_verify -full_check
    {app_link_integrity_verify_native_pr}
    coyote.app-link-partition-pins/v1
    coyote.app-link-integrity/v1
} {
    require_text $helper $required "application-link integrity helper"
}
require_order $flow [list \
    {set before_boundary [app_link_integrity_capture_boundary} \
    {link_design -mode default} \
    {app_link_integrity_validate_region_layout_policy} \
    {set after_boundary [app_link_integrity_capture_boundary} \
    {app_link_integrity_validate_and_write} \
    {write_checkpoint -force}] \
    "application-link integrity gate"
foreach forbidden {opt_design place_design phys_opt_design route_design write_bitstream} {
    if {[string first $forbidden $flow] >= 0} {
        error "link-only template contains forbidden implementation command: $forbidden"
    }
}
foreach required {
    {scripts/dyn/app_link_integrity.tcl}
    {reports/config_${i}/app_link_partition_pins_c${i}.json}
    {reports/config_${i}/app_link_integrity_c${i}.json}
    {BYPRODUCTS ${DEP_DCP_LIST_APP_LINK} ${DEP_APP_LINK_EVIDENCE}}
    {${CMAKE_BINARY_DIR}/app_link_integrity.tcl}
    {VALIDATE_REGION_LAYOUT}
} {
    require_text $cmake $required "CMake application-link artifact contract"
}

set output_root [file normalize [file join [pwd] "app-link-integrity-contract-[pid]"]]
file delete -force $output_root
file mkdir $output_root

foreach fixture_path [list $u280_fixture_path $v80_fixture_path] {
    set fixture [load_fixture $fixture_path]
    set name [dict get $fixture name]
    set case_dir [file join $output_root $name]
    file mkdir $case_dir

    set before_boundary [app_link_integrity_boundary_snapshot_from_regions \
        [dict get $fixture boundaryRegions] \
        [file join $case_dir before-boundary.txt]]
    set after_boundary [app_link_integrity_boundary_snapshot_from_regions \
        [reverse_boundary_fixture [dict get $fixture boundaryRegions]] \
        [file join $case_dir after-boundary.txt]]
    require_equal [dict get $before_boundary canonicalSha256] \
        [dict get $after_boundary canonicalSha256] \
        "$name partition-pin canonical ordering"
    require_equal [dict get $after_boundary locationsPerMillionPblockSites] \
        [dict get $fixture expectedDensity] \
        "$name partition-pin density"

    set before_static [app_link_integrity_static_snapshot_from_records \
        [dict get $fixture placementRecords] \
        [dict get $fixture routingRecords] \
        [file join $case_dir before-placement.txt] \
        [file join $case_dir before-routing.txt]]
    set after_static [app_link_integrity_static_snapshot_from_records \
        [lreverse [dict get $fixture placementRecords]] \
        [lreverse [dict get $fixture routingRecords]] \
        [file join $case_dir after-placement.txt] \
        [file join $case_dir after-routing.txt]]

    # Different application sizes/distances are intentionally absent from the
    # physical ABI snapshots. If they consume one shell contract and preserve
    # its boundary/static state, the generic gate accepts both variants.
    set accepted [app_link_integrity_compare \
        $before_boundary $after_boundary $before_static $after_static]
    require_true [dict get $accepted accepted] \
        "$name ABI-identical application variants were rejected"
    require_true [app_link_integrity_is_partition_object \
        inst_shell/inst_dynamic/inst_user_wrapper_0/variant_internal_reg \
        [list inst_shell/inst_dynamic/inst_user_wrapper_0]] \
        "$name application internals are not excluded from protected static"

    set metadata [dict create \
        board $name \
        architecture [dict get $fixture architecture] \
        part [dict get $fixture part] \
        configuration 0 \
        vivadoVersion fixture \
        shellContractSha256 [string repeat a 64] \
        shellCheckpointSha256 [string repeat b 64]]
    set partition_json [file join $case_dir app_link_partition_pins_c0.json]
    set summary_json [file join $case_dir app_link_integrity_c0.json]
    app_link_integrity_validate_and_write \
        $partition_json $summary_json $metadata \
        $before_boundary $after_boundary $before_static $after_static
    require_json $partition_json \
        {.schemaVersion == 1 and .identical == true and .lockedShell.logicalPinCount > 0 and .lockedShell.locationsPerMillionPblockSites > 0 and (.linkedApplication.regions[0].pins | length) > 0} \
        "$name partition-pin JSON"
    require_json $summary_json \
        {.outcome == "accepted" and .partitionPins.identical == true and .protectedStatic.placement.identical == true and .protectedStatic.routing.identical == true and (.reasons | length) == 0} \
        "$name accepted integrity JSON"

    set drift_boundary [app_link_integrity_boundary_snapshot_from_regions \
        [mutate_boundary_location [dict get $fixture boundaryRegions]] \
        [file join $case_dir drift-boundary.txt]]
    set rejected_partition_json [file join $case_dir rejected-partition.json]
    set rejected_summary_json [file join $case_dir rejected-boundary.json]
    set boundary_result [app_link_integrity_validate_and_write \
        $rejected_partition_json $rejected_summary_json $metadata \
        $before_boundary $drift_boundary $before_static $after_static]
    require_true [expr {![dict get $boundary_result accepted]}] \
        "$name boundary drift was accepted"
    require_json $rejected_summary_json \
        {.outcome == "rejected" and .partitionPins.identical == false and (.reasons | any(contains("partition-pin")))} \
        "$name boundary-drift rejection JSON"
    if {![catch {
        app_link_integrity_validate_and_write \
            $rejected_partition_json $rejected_summary_json $metadata \
            $before_boundary $drift_boundary $before_static $after_static 1
    } reason] || [string first "partition-pin" $reason] < 0} {
        error "$name strict boundary drift did not fail: $reason"
    }

    set placed_regions [mutate_unplaced_location [dict get $fixture boundaryRegions]]
    if {[llength $placed_regions] > 0} {
        set placed_boundary [app_link_integrity_boundary_snapshot_from_regions \
            $placed_regions [file join $case_dir placed-boundary.txt]]
        if {![catch {
            app_link_integrity_validate_and_write \
                [file join $case_dir rejected-placed-partition.json] \
                [file join $case_dir rejected-placed.json] $metadata \
                $before_boundary $placed_boundary $before_static $after_static 1
        } reason] || [string first "partition-pin" $reason] < 0} {
            error "$name newly placed partition pin did not fail closed: $reason"
        }
    }

    set drift_placement [app_link_integrity_static_snapshot_from_records \
        [mutate_placement [dict get $fixture placementRecords]] \
        [dict get $fixture routingRecords] \
        [file join $case_dir drift-placement.txt] \
        [file join $case_dir stable-routing.txt]]
    set placement_comparison [app_link_integrity_compare \
        $before_boundary $after_boundary $before_static $drift_placement]
    require_true [expr {![dict get $placement_comparison accepted]}] \
        "$name protected-static placement drift was accepted"
    require_true [expr {![dict get $placement_comparison placementIdentical]}] \
        "$name placement fingerprint did not change"
    set static_summary [file join $case_dir drift-static.json]
    set static_result [app_link_integrity_validate_and_write \
        [file join $case_dir drift-static-partition.json] $static_summary \
        $metadata $before_boundary $after_boundary $before_static $drift_placement]
    require_true [expr {![dict get $static_result accepted]}] \
        "$name protected-static drift was accepted by default"
    require_json $static_summary \
        {.outcome == "rejected" and (.reasons | any(contains("protected-static placement")))} \
        "$name protected-static warning evidence"
    if {![catch {app_link_integrity_validate_and_write \
        [file join $case_dir drift-static-partition.json] $static_summary \
        $metadata $before_boundary $after_boundary $before_static $drift_placement 1} reason] ||
        [string first "protected-static placement" $reason] < 0} {
        error "$name strict protected-static drift did not fail: $reason"
    }

    set drift_routing [app_link_integrity_static_snapshot_from_records \
        [dict get $fixture placementRecords] \
        [mutate_routing [dict get $fixture routingRecords]] \
        [file join $case_dir stable-placement.txt] \
        [file join $case_dir drift-routing.txt]]
    set routing_comparison [app_link_integrity_compare \
        $before_boundary $after_boundary $before_static $drift_routing]
    require_true [expr {![dict get $routing_comparison accepted]}] \
        "$name protected-static route drift was accepted"
    require_true [expr {![dict get $routing_comparison routingIdentical]}] \
        "$name route fingerprint did not change"
}

# A complete V80 configuration must fingerprint each RP, not just region 0.
set v80_regions [dict get $fixture boundaryRegions]
set second_region [lindex $v80_regions 0]
dict set second_region path inst_shell/inst_dynamic/inst_user_wrapper_1
dict set second_region pblock pblock_inst_user_wrapper_1
lappend v80_regions $second_region
set multi_before [app_link_integrity_boundary_snapshot_from_regions \
    $v80_regions [file join $output_root v80-multi-before.txt]]
set multi_after [app_link_integrity_boundary_snapshot_from_regions \
    [reverse_boundary_fixture $v80_regions] [file join $output_root v80-multi-after.txt]]
require_equal [llength [dict get $multi_before regions]] 2 \
    "V80 full-configuration RP inventory"
require_true [dict get [app_link_integrity_compare \
    $multi_before $multi_after $before_static $after_static] accepted] \
    "V80 multi-region identical configuration was rejected"
set second_region [lindex $v80_regions 1]
set second_pins [dict get $second_region pins]
set second_pin [lindex $second_pins 0]
dict set second_pin locations [list INT_X999Y999/DRIFT]
lset second_pins 0 $second_pin
dict set second_region pins $second_pins
lset v80_regions 1 $second_region
set multi_drift [app_link_integrity_boundary_snapshot_from_regions \
    $v80_regions [file join $output_root v80-multi-drift.txt]]
set multi_comparison [app_link_integrity_compare \
    $multi_before $multi_drift $before_static $after_static]
require_true [expr {![dict get $multi_comparison accepted] && \
    ![dict get $multi_comparison boundaryIdentical]}] \
    "V80 region-1 partition-pin drift was accepted"

# Check the native PR verifier receipt parser with a representative Vivado report.
set pr_report [file join $output_root pr_verify.rpt]
set pr_fd [open $pr_report w]
puts $pr_fd {INFO: [Constraints 18-1020] PR Verify Summary:
DCP1: parent.dcp
  Number of reconfigurable modules compared = 2
  Number of partition pins compared = 17
  Number of static cells compared = 100
  Number of static routed nodes compared = 200
  Number of static routed pips compared = 300
DCP2: candidate.dcp
  Number of reconfigurable modules compared = 2
  Number of partition pins compared = 17
  Number of static cells compared = 100
  Number of static routed nodes compared = 200
  Number of static routed pips compared = 300
INFO: [Constraints 18-13353] HDPRVerify-42: All DCPS provided to pr_verify have locked static.
INFO: [Vivado 12-3253] PR_VERIFY: check points parent.dcp and candidate.dcp are compatible}
close $pr_fd
set pr_evidence [app_link_integrity_validate_pr_verify_report $pr_report 2]
require_equal [dict get $pr_evidence partitions] 2 "native PR RP coverage"
set pr_initial [file join $output_root initial-config.dcp]
set pr_candidate [file join $output_root routed-config.dcp]
set pr_native_report [file join $output_root pr_verify-native.rpt]
foreach path [list $pr_initial $pr_candidate] {close [open $path w]}
set ::native_pr_error_count 0
proc get_msg_config {args} {return $::native_pr_error_count}
proc pr_verify {args} {
    set initial_index [lsearch -exact $args -initial]
    set additional_index [lsearch -exact $args -additional]
    set report_index [lsearch -exact $args -file]
    if {$initial_index < 0 || $additional_index < 0 || $report_index < 0 ||
        "-full_check" ni $args} {
        error "Native PR verification used an unexpected invocation"
    }
    set ::native_pr_arguments $args
    file copy -force $::pr_report [lindex $args [expr {$report_index + 1}]]
}
set native_pr_evidence [app_link_integrity_verify_native_pr \
    $pr_initial $pr_candidate $pr_native_report 2]
require_equal [dict get $native_pr_evidence partitions] 2 \
    "native full-configuration PR coverage"
require_true [expr {[lindex $native_pr_arguments \
    [expr {[lsearch -exact $native_pr_arguments -initial] + 1}]] eq $pr_initial && \
    [lindex $native_pr_arguments \
    [expr {[lsearch -exact $native_pr_arguments -additional] + 1}]] eq [list $pr_candidate]}] \
    "native PR verifier did not use exact initial/additional checkpoints"
if {![catch {app_link_integrity_validate_pr_verify_report $pr_report 3}]} {
    error "Native PR verification accepted incomplete RP coverage"
}
set pr_fd [open $pr_report a]
puts $pr_fd {WARNING: Native PR verification warning}
close $pr_fd
if {![catch {app_link_integrity_validate_pr_verify_report $pr_report 2}]} {
    error "Native PR report validator accepted a warning"
}
require_equal [catch {app_link_integrity_verify_native_pr \
    $pr_initial $pr_candidate $pr_native_report 2}] 0 \
    "warn on native PR verification warning by default"
require_equal [catch {app_link_integrity_verify_native_pr \
    $pr_initial $pr_candidate $pr_native_report 2 1}] 1 \
    "strictly reject native PR verification warning"
rename pr_verify {}
proc pr_verify {args} {
    set ::native_pr_error_count 1
    error "Vivado pr_verify command failed"
}
require_equal [catch {app_link_integrity_verify_native_pr \
    $pr_initial $pr_candidate $pr_native_report 2}] 0 \
    "warn on native PR tool failure by default"
require_equal [catch {app_link_integrity_verify_native_pr \
    $pr_initial $pr_candidate $pr_native_report 2 1}] 1 \
    "strictly reject native PR tool failure"
set ::native_pr_error_count 0

# Exercise the opt-in native layout gate with Vivado-like object collections.
set ::native_layout [dict create \
    rp0 inst_shell/inst_dynamic/inst_user_wrapper_0 \
    rp1 inst_shell/inst_dynamic/inst_user_wrapper_1 \
    pb0 pblock_inst_user_wrapper_0 \
    pb1 pblock_inst_user_wrapper_1 \
    child0 pblock_inst_user_wrapper_0_primary \
    child1 pblock_inst_user_wrapper_1_primary]
set ::native_sites [dict create \
    pblock_inst_user_wrapper_0 {SLICE_X0Y0 BUFGCE_DIV_X0Y0} \
    pblock_inst_user_wrapper_1 {SLICE_X1Y0 BUFGCE_DIV_X1Y0} \
    pblock_inst_user_wrapper_0_primary {SLICE_X0Y0} \
    pblock_inst_user_wrapper_1_primary {SLICE_X1Y0}]
set ::native_places [dict create \
    inst_shell/inst_dynamic/inst_user_wrapper_0 {INT_X0Y0 CLE_X0Y0} \
    inst_shell/inst_dynamic/inst_user_wrapper_1 {INT_X1Y0 CLE_X1Y0}]
set ::native_routes [dict create \
    inst_shell/inst_dynamic/inst_user_wrapper_0 {INT_X0Y0 NODE_X0Y0} \
    inst_shell/inst_dynamic/inst_user_wrapper_1 {INT_X1Y0 NODE_X1Y0}]
set ::native_parent_only false
set ::native_internal_primitive false
set ::native_orphan_primitive false
set ::native_overlaps [dict create \
    inst_shell/inst_dynamic/inst_user_wrapper_0 {} \
    inst_shell/inst_dynamic/inst_user_wrapper_1 {}]
proc get_cells {args} {
    if {[lsearch -exact $args -of_objects] >= 0} {
        set pblock [lindex $args end]
        if {$pblock eq [dict get $::native_layout pb0]} {
            if {$::native_parent_only} {return [list [dict get $::native_layout rp0]]}
            return [list "[dict get $::native_layout rp0]/GND"]
        }
        if {$pblock eq [dict get $::native_layout pb1]} {return [list "[dict get $::native_layout rp1]/GND"]}
        if {$pblock eq [dict get $::native_layout child0]} {return [list "[dict get $::native_layout rp0]/lut"]}
        if {$pblock eq [dict get $::native_layout child1]} {return [list "[dict get $::native_layout rp1]/lut"]}
    }
    if {[lsearch -exact $args -filter] >= 0} {
        set filter [lindex $args end]
        foreach key {rp0 rp1} {
            set rp [dict get $::native_layout $key]
            if {[string first $rp $filter] >= 0} {
                set primitives [list "$rp/GND" "$rp/lut"]
                if {$::native_internal_primitive} {lappend primitives "$rp/lut/device_internal"}
                if {$::native_orphan_primitive} {lappend primitives "$rp/unassigned/device_internal"}
                return $primitives
            }
        }
        return {}
    }
    set path [lindex $args end]
    if {$path in [list [dict get $::native_layout rp0] [dict get $::native_layout rp1]]} {return [list $path]}
    return {}
}
proc get_pblocks {args} {
    set name [lindex $args end]
    foreach key {pb0 pb1 child0 child1} {
        if {$name eq [dict get $::native_layout $key]} {return [list $name]}
    }
    set filter_index [lsearch -exact $args -filter]
    if {$filter_index >= 0} {
        set parent [lindex [split [lindex $args [expr {$filter_index + 1}]]] end]
        if {$parent eq [dict get $::native_layout pb0]} {
            if {$::native_parent_only} {return {}}
            return [list [dict get $::native_layout child0]]
        }
        if {$parent eq [dict get $::native_layout pb1]} {return [list [dict get $::native_layout child1]]}
    }
    return {}
}
proc get_property {property object} {
    if {$property eq "NAME"} {return $object}
    if {$property eq "PARENT"} {
        if {$object eq [dict get $::native_layout child0]} {return [dict get $::native_layout pb0]}
        if {$object eq [dict get $::native_layout child1]} {return [dict get $::native_layout pb1]}
        return ""
    }
    return ""
}
proc get_sites {args} {
    set object [lindex $args [expr {[lsearch -exact $args -of_objects] + 1}]]
    set sites [dict get $::native_sites $object]
    if {[lsearch -exact $args -filter] >= 0} {
        set filter [lindex $args [expr {[lsearch -exact $args -filter] + 1}]]
        set result {}
        foreach site $sites {
            if {[string first BUFGCE_DIV $filter] >= 0 && [string match BUFGCE_DIV_* $site]} {lappend result $site}
            if {[string first SLICEL $filter] >= 0 && [string match SLICE_* $site]} {lappend result $site}
        }
        return $result
    }
    return $sites
}
proc get_dfx_footprint {kind args} {
    set cell [lindex $args end]
    if {$kind eq "-place"} {return [dict get $::native_places $cell]}
    if {$kind eq "-overlap"} {return [dict get $::native_overlaps $cell]}
    return [dict get $::native_routes $cell]
}
set native_partitions [list [dict get $::native_layout rp0] [dict get $::native_layout rp1]]
app_link_integrity_validate_region_layout $native_partitions
rename get_cells native_get_cells
proc get_cells {args} {error "Vivado get_cells query failed"}
if {![catch {app_link_integrity_validate_region_layout_policy \
    $native_partitions} reason] || [string first "Vivado get_cells query failed" $reason] < 0} {
    error "Native layout query failure was downgraded: $reason"
}
rename get_cells {}
rename native_get_cells get_cells
set ::native_internal_primitive true
app_link_integrity_validate_region_layout $native_partitions
set ::native_orphan_primitive true
require_equal [app_link_integrity_validate_region_layout_policy \
    $native_partitions] 0 "warn on native layout finding by default"
if {![catch {app_link_integrity_validate_region_layout_policy \
    $native_partitions 1} reason] ||
    [string first "no primary/parent pblock membership" $reason] < 0} {
    error "Strict native membership validation did not reject finding: $reason"
}
set ::native_internal_primitive false
set ::native_orphan_primitive false
set original_sites $::native_sites
set ::native_parent_only true
dict set ::native_sites pblock_inst_user_wrapper_0 {SLICE_X0Y0}
app_link_integrity_validate_region_layout [list [dict get $::native_layout rp0]]
set ::native_parent_only false
set ::native_sites $original_sites
set original_places $::native_places
set original_routes $::native_routes
set original_sites $::native_sites
set first [dict get $::native_layout rp0]
set second [dict get $::native_layout rp1]
set left_place {}
set right_place {}
set left_route {}
set right_route {}
for {set i 0} {$i < 4096} {incr i} {
    lappend left_place PLACE_LEFT_$i
    lappend right_place PLACE_RIGHT_$i
    lappend left_route ROUTE_LEFT_$i
    lappend right_route ROUTE_RIGHT_$i
}
dict set ::native_places $first $left_place
dict set ::native_places $second $right_place
dict set ::native_routes $first $left_route
dict set ::native_routes $second $right_route
app_link_integrity_validate_region_layout $native_partitions
lset right_place end PLACE_LEFT_4095
dict set ::native_places $second $right_place
if {![catch {app_link_integrity_validate_region_layout $native_partitions} reason] ||
    [string first "native place footprint" $reason] < 0} {error "Large native placement overlap passed: $reason"}
set ::native_places $original_places
set ::native_routes $original_routes
set second [dict get $::native_layout rp1]
dict set ::native_places $second {INT_X0Y0}
if {![catch {app_link_integrity_validate_region_layout $native_partitions} reason] ||
    [string first "native place footprint" $reason] < 0} {error "Native placement overlap passed: $reason"}
set ::native_places $original_places
dict set ::native_routes $second {}
if {![catch {app_link_integrity_validate_region_layout $native_partitions} reason] ||
    [string first "Native DFX footprint is incomplete" $reason] < 0} {error "Missing native route footprint passed: $reason"}
set ::native_routes $original_routes
dict set ::native_overlaps $second {CLK_REBUF_VERT_X0}
if {![catch {app_link_integrity_validate_region_layout $native_partitions} reason] ||
    [string first "native illegal route-footprint overlaps" $reason] < 0} {error "Native DFX overlap was accepted: $reason"}
dict set ::native_overlaps $second {}
dict set ::native_sites pblock_inst_user_wrapper_1 {SLICE_X1Y0 BUFGCE_DIV_X0Y0}
if {![catch {app_link_integrity_validate_region_layout $native_partitions} reason] ||
    [string first "native clockSites footprint" $reason] < 0} {error "Native clock reservation overlap passed: $reason"}
set ::native_sites $original_sites
dict set ::native_sites pblock_inst_user_wrapper_1_primary {RAMB36_X1Y0}
if {![catch {app_link_integrity_validate_region_layout $native_partitions} reason] ||
    [string first "no native SLICE fabric sites" $reason] < 0} {error "Clock-only primary pblock passed: $reason"}
set ::native_sites $original_sites
# Empty top-level parent is valid; a broken primary-child parent must reject.
rename get_property native_get_property
proc get_property {property object} {
    if {$property eq "PARENT" && $object eq [dict get $::native_layout child1]} {return wrong_parent}
    return [native_get_property $property $object]
}
if {![catch {app_link_integrity_validate_region_layout $native_partitions} reason] ||
    [string first "parent association" $reason] < 0} {error "Native primary-parent mismatch passed: $reason"}
rename get_property {}
rename native_get_property get_property

file delete -force $output_root
puts "APP_LINK_INTEGRITY_TEMPLATE_PASS boards=u280,v80 multi_region=2 native_layout=pass/reject"
