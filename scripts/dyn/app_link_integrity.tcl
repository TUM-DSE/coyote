######################################################################################
# Application-link partition-boundary and protected-static integrity evidence.
######################################################################################

proc app_link_integrity_json_escape {value} {
    return [string map [list \\ \\\\ \" \\\" \n \\n \r \\r \t \\t] $value]
}

proc app_link_integrity_json_string {value} {
    return "\"[app_link_integrity_json_escape $value]\""
}

proc app_link_integrity_json_bool {value} {
    return [expr {$value ? "true" : "false"}]
}

proc app_link_integrity_json_string_array {values} {
    set encoded {}
    foreach value $values {
        lappend encoded [app_link_integrity_json_string $value]
    }
    return "\[[join $encoded {, }]\]"
}

proc app_link_integrity_is_true {value} {
    return [expr {[string tolower [string trim $value]] in {1 true yes on}}]
}

proc app_link_integrity_property {object property {required false}} {
    if {[catch {set value [get_property $property $object]} reason]} {
        if {$required} {
            error "Unable to read $property from $object: $reason"
        }
        return ""
    }
    if {$required && [string trim $value] eq ""} {
        error "Required property $property is empty on $object"
    }
    return $value
}

# Returns the pin's physical partition-pin locations, or an empty list when
# Vivado assigned none. That is normal on Versal for pins driven by a
# constant, pins the static region does not use and pins sharing one static
# driver; an unplaced pin is still recorded and must stay unplaced.
#
# get_pplocs is asked first: on Versal, link_design drops HD.PARTPIN_LOCS
# from the pins of a linked application, while get_pplocs still reports the
# locations the locked shell fixed.
proc app_link_integrity_partition_locations {pin} {
    if {[llength [info commands get_pplocs]] > 0 &&
        ![catch {set value [get_pplocs -pins $pin]}]} {
        set locations {}
        foreach location $value {
            set location [string trim $location]
            if {$location ne ""} {
                lappend locations $location
            }
        }
        if {[llength $locations] > 0} {
            return [lsort -ascii -unique $locations]
        }
    }
    foreach property {HD.PARTPIN_LOCS HD.PARTPIN_LOC} {
        if {![catch {set value [get_property $property $pin]}] &&
            [string trim $value] ne ""} {
            set locations {}
            foreach location $value {
                if {[string trim $location] ne ""} {
                    lappend locations $location
                }
            }
            if {[llength $locations] > 0} {
                return [lsort -ascii -unique $locations]
            }
        }
    }
    return {}
}

proc app_link_integrity_write_canonical_records {path records} {
    file mkdir [file dirname $path]
    set normalized {}
    foreach record $records {
        lappend normalized [list {*}$record]
    }
    set fd [open $path w]
    fconfigure $fd -encoding utf-8 -translation lf
    foreach record [lsort -ascii $normalized] {
        puts $fd $record
    }
    close $fd
}

proc app_link_integrity_sha256_file {path} {
    if {![file isfile $path]} {
        error "Cannot fingerprint missing file: $path"
    }
    if {[catch {set output [exec sha256sum -- $path]} reason]} {
        error "Unable to fingerprint $path: $reason"
    }
    set digest [string tolower [lindex $output 0]]
    if {![regexp {^[0-9a-f]{64}$} $digest]} {
        error "sha256sum returned a malformed digest for $path: $digest"
    }
    return $digest
}

proc app_link_integrity_density_ppm {locations sites} {
    if {![string is integer -strict $locations] || $locations < 0 ||
        ![string is integer -strict $sites] || $sites <= 0} {
        error "Partition-pin density requires non-negative locations and positive pblock sites"
    }
    return [expr {($locations * 1000000 + ($sites / 2)) / $sites}]
}

proc app_link_integrity_boundary_snapshot_from_regions {regions canonical_path} {
    if {[llength $regions] == 0} {
        error "Application link has no reconfigurable partitions"
    }

    set canonical_records [list [list format coyote-app-link-partition-pins-v1]]
    set normalized_regions {}
    set total_pins 0
    set total_locations 0
    set total_sites 0
    set all_locations {}

    set sorted_regions {}
    foreach region $regions {
        lappend sorted_regions [list [dict get $region path] $region]
    }
    foreach decorated_region [lsort -ascii -index 0 $sorted_regions] {
        set region [lindex $decorated_region 1]
        foreach required {path pblock gridRanges derivedRanges siteCount pins} {
            if {![dict exists $region $required]} {
                error "Partition-region fixture is missing $required"
            }
        }
        set path [dict get $region path]
        set pblock [dict get $region pblock]
        set grid_ranges [lsort -ascii -unique [dict get $region gridRanges]]
        set derived_ranges [lsort -ascii -unique [dict get $region derivedRanges]]
        set site_count [dict get $region siteCount]
        if {![string is integer -strict $site_count] || $site_count <= 0} {
            error "Partition $path has no physical pblock sites"
        }
        if {[llength $grid_ranges] == 0 && [llength $derived_ranges] == 0} {
            error "Partition $path has no physical pblock ranges"
        }

        set pins {}
        set pin_names {}
        set location_occupancy {}
        set physical_location_count 0
        foreach pin [dict get $region pins] {
            foreach required {name direction locations} {
                if {![dict exists $pin $required]} {
                    error "Partition pin fixture in $path is missing $required"
                }
            }
            set name [dict get $pin name]
            set direction [string toupper [dict get $pin direction]]
            set locations [lsort -ascii -unique [dict get $pin locations]]
            if {$name eq "" || $direction ni {IN OUT INOUT}} {
                error "Partition $path has a malformed physical pin record"
            }
            if {$name in $pin_names} {
                error "Partition $path has duplicate pin $name"
            }
            lappend pin_names $name
            foreach location $locations {
                dict incr location_occupancy $location
                lappend all_locations $location
            }
            incr physical_location_count [llength $locations]
            lappend pins [dict create \
                name $name direction $direction locations $locations]
            lappend canonical_records [list \
                pin $path $name $direction {*}$locations]
        }
        if {[llength $pins] == 0} {
            error "Partition $path has no physical partition pins"
        }
        set sorted_pins {}
        foreach pin $pins {
            lappend sorted_pins [list [dict get $pin name] $pin]
        }
        set normalized_pins {}
        foreach decorated_pin [lsort -ascii -index 0 $sorted_pins] {
            lappend normalized_pins [lindex $decorated_pin 1]
        }

        set unique_location_count [dict size $location_occupancy]
        set maximum_occupancy 0
        dict for {_ occupancy} $location_occupancy {
            if {$occupancy > $maximum_occupancy} {
                set maximum_occupancy $occupancy
            }
        }
        set logical_pin_count [llength $normalized_pins]
        set density_ppm [app_link_integrity_density_ppm \
            $physical_location_count $site_count]
        lappend canonical_records [list \
            region $path $pblock $site_count \
            [list {*}$grid_ranges] [list {*}$derived_ranges]]
        lappend normalized_regions [dict create \
            path $path \
            pblock $pblock \
            gridRanges $grid_ranges \
            derivedRanges $derived_ranges \
            siteCount $site_count \
            logicalPinCount $logical_pin_count \
            physicalLocationCount $physical_location_count \
            uniquePhysicalLocationCount $unique_location_count \
            maximumLocationOccupancy $maximum_occupancy \
            locationsPerMillionPblockSites $density_ppm \
            pins $normalized_pins]
        incr total_pins $logical_pin_count
        incr total_locations $physical_location_count
        incr total_sites $site_count
    }

    if {$total_pins <= 0 || $total_locations <= 0 || $total_sites <= 0} {
        error "Application partition-pin evidence is empty"
    }
    app_link_integrity_write_canonical_records $canonical_path $canonical_records
    return [dict create \
        canonicalSha256 [app_link_integrity_sha256_file $canonical_path] \
        canonicalRecordCount [llength $canonical_records] \
        logicalPinCount $total_pins \
        physicalLocationCount $total_locations \
        uniquePhysicalLocationCount [llength [lsort -ascii -unique $all_locations]] \
        pblockSiteCount $total_sites \
        locationsPerMillionPblockSites \
            [app_link_integrity_density_ppm $total_locations $total_sites] \
        regions $normalized_regions]
}

proc app_link_integrity_capture_boundary {partition_paths canonical_path} {
    set regions {}
    foreach path $partition_paths {
        set cells [get_cells -quiet $path]
        if {[llength $cells] != 1} {
            error "Expected exactly one application partition $path, found [llength $cells]"
        }
        set cell [lindex $cells 0]
        set tail [lindex [split $path /] end]
        set pblock_name "pblock_$tail"
        set pblocks [get_pblocks -quiet $pblock_name]
        if {[llength $pblocks] != 1} {
            error "Expected exactly one application pblock $pblock_name, found [llength $pblocks]"
        }
        set pblock [lindex $pblocks 0]
        set sites [get_sites -quiet -of_objects $pblock]
        set grid_ranges [app_link_integrity_property $pblock GRID_RANGES]
        set derived_ranges [app_link_integrity_property $pblock DERIVED_RANGES]
        set pins {}
        foreach pin [get_pins -quiet -of_objects $cell] {
            lappend pins [dict create \
                name [app_link_integrity_property $pin NAME true] \
                direction [app_link_integrity_property $pin DIRECTION true] \
                locations [app_link_integrity_partition_locations $pin]]
        }
        lappend regions [dict create \
            path $path \
            pblock $pblock_name \
            gridRanges $grid_ranges \
            derivedRanges $derived_ranges \
            siteCount [llength $sites] \
            pins $pins]
    }
    return [app_link_integrity_boundary_snapshot_from_regions \
        $regions $canonical_path]
}

proc app_link_integrity_is_partition_object {name partition_paths} {
    foreach path $partition_paths {
        if {$name eq $path || [string first "${path}/" $name] == 0} {
            return true
        }
    }
    return false
}

proc app_link_integrity_static_snapshot_from_records {
    placement_records routing_records placement_path routing_path
} {
    if {[llength $placement_records] == 0} {
        error "Protected-static placement set is empty"
    }
    if {[llength $routing_records] == 0} {
        error "Protected-static routing set is empty"
    }
    app_link_integrity_write_canonical_records $placement_path \
        [linsert $placement_records 0 [list format coyote-protected-static-placement-v1]]
    app_link_integrity_write_canonical_records $routing_path \
        [linsert $routing_records 0 [list format coyote-protected-static-routing-v2]]
    return [dict create \
        placement [dict create \
            objectCount [llength $placement_records] \
            canonicalSha256 [app_link_integrity_sha256_file $placement_path]] \
        routing [dict create \
            objectCount [llength $routing_records] \
            canonicalSha256 [app_link_integrity_sha256_file $routing_path]]]
}

proc app_link_integrity_capture_protected_static {
    partition_paths placement_path routing_path
} {
    set placement_records {}
    set fixed_cells [get_cells -quiet -hierarchical \
        -filter {IS_LOC_FIXED == 1 || IS_BEL_FIXED == 1}]
    foreach cell $fixed_cells {
        set name [app_link_integrity_property $cell NAME true]
        if {[app_link_integrity_is_partition_object $name $partition_paths]} {
            continue
        }
        set loc_fixed [app_link_integrity_is_true \
            [app_link_integrity_property $cell IS_LOC_FIXED]]
        set bel_fixed [app_link_integrity_is_true \
            [app_link_integrity_property $cell IS_BEL_FIXED]]
        if {!$loc_fixed && !$bel_fixed} {
            continue
        }
        lappend placement_records [list \
            cell $name \
            [app_link_integrity_property $cell REF_NAME] \
            [app_link_integrity_property $cell LOC] \
            [app_link_integrity_property $cell BEL] \
            $loc_fixed $bel_fixed]
    }

    set routing_records {}
    set fixed_nets [get_nets -quiet -hierarchical -filter {IS_ROUTE_FIXED == 1}]
    foreach net $fixed_nets {
        set name [app_link_integrity_property $net NAME true]
        if {[app_link_integrity_is_partition_object $name $partition_paths]} {
            continue
        }
        if {![app_link_integrity_is_true \
            [app_link_integrity_property $net IS_ROUTE_FIXED]]} {
            continue
        }
        # Only the set of nets with fixed routing is recorded. FIXED_ROUTE
        # is too large (well over 100 GB of text for a V80 shell), and
        # ROUTE_STATUS covers whole nets: nets entering the application
        # become UNPLACED once its unplaced loads are linked. The shell is
        # locked (lock_design -level routing), so Vivado cannot reroute these
        # nets; the record catches nets that lose their fixed routing.
        lappend routing_records [list net $name]
    }

    return [app_link_integrity_static_snapshot_from_records \
        $placement_records $routing_records $placement_path $routing_path]
}

proc app_link_integrity_compare {
    before_boundary after_boundary before_static after_static
} {
    set reasons {}
    set boundary_identical true
    foreach key {
        canonicalRecordCount logicalPinCount physicalLocationCount
        uniquePhysicalLocationCount pblockSiteCount canonicalSha256
    } {
        if {[dict get $before_boundary $key] ne [dict get $after_boundary $key]} {
            set boundary_identical false
            lappend reasons "application partition-pin $key changed"
        }
    }
    set static_identical {}
    foreach kind {placement routing} {
        dict set static_identical $kind true
        foreach key {objectCount canonicalSha256} {
            if {[dict get $before_static $kind $key] ne
                [dict get $after_static $kind $key]} {
                dict set static_identical $kind false
                lappend reasons "protected-static $kind $key changed"
            }
        }
    }
    return [dict create \
        accepted [expr {[llength $reasons] == 0}] \
        boundaryIdentical $boundary_identical \
        placementIdentical [dict get $static_identical placement] \
        routingIdentical [dict get $static_identical routing] \
        reasons $reasons]
}

proc app_link_integrity_write_partition_state {fd indent state} {
    puts $fd "${indent}{"
    puts $fd "${indent}  \"canonicalSha256\": [app_link_integrity_json_string [dict get $state canonicalSha256]],"
    puts $fd "${indent}  \"canonicalRecordCount\": [dict get $state canonicalRecordCount],"
    puts $fd "${indent}  \"logicalPinCount\": [dict get $state logicalPinCount],"
    puts $fd "${indent}  \"physicalLocationCount\": [dict get $state physicalLocationCount],"
    puts $fd "${indent}  \"uniquePhysicalLocationCount\": [dict get $state uniquePhysicalLocationCount],"
    puts $fd "${indent}  \"pblockSiteCount\": [dict get $state pblockSiteCount],"
    puts $fd "${indent}  \"locationsPerMillionPblockSites\": [dict get $state locationsPerMillionPblockSites],"
    puts $fd "${indent}  \"regions\": \["
    set regions [dict get $state regions]
    for {set region_index 0} {$region_index < [llength $regions]} {incr region_index} {
        set region [lindex $regions $region_index]
        puts $fd "${indent}    {"
        puts $fd "${indent}      \"path\": [app_link_integrity_json_string [dict get $region path]],"
        puts $fd "${indent}      \"pblock\": [app_link_integrity_json_string [dict get $region pblock]],"
        puts $fd "${indent}      \"gridRanges\": [app_link_integrity_json_string_array [dict get $region gridRanges]],"
        puts $fd "${indent}      \"derivedRanges\": [app_link_integrity_json_string_array [dict get $region derivedRanges]],"
        puts $fd "${indent}      \"logicalPinCount\": [dict get $region logicalPinCount],"
        puts $fd "${indent}      \"physicalLocationCount\": [dict get $region physicalLocationCount],"
        puts $fd "${indent}      \"uniquePhysicalLocationCount\": [dict get $region uniquePhysicalLocationCount],"
        puts $fd "${indent}      \"maximumLocationOccupancy\": [dict get $region maximumLocationOccupancy],"
        puts $fd "${indent}      \"pblockSiteCount\": [dict get $region siteCount],"
        puts $fd "${indent}      \"locationsPerMillionPblockSites\": [dict get $region locationsPerMillionPblockSites],"
        puts $fd "${indent}      \"pins\": \["
        set pins [dict get $region pins]
        for {set pin_index 0} {$pin_index < [llength $pins]} {incr pin_index} {
            set pin [lindex $pins $pin_index]
            set comma [expr {$pin_index + 1 < [llength $pins] ? "," : ""}]
            puts $fd "${indent}        {\"name\": [app_link_integrity_json_string [dict get $pin name]], \"direction\": [app_link_integrity_json_string [dict get $pin direction]], \"locations\": [app_link_integrity_json_string_array [dict get $pin locations]]}$comma"
        }
        puts $fd "${indent}      \]"
        set comma [expr {$region_index + 1 < [llength $regions] ? "," : ""}]
        puts $fd "${indent}    }$comma"
    }
    puts $fd "${indent}  \]"
    puts -nonewline $fd "${indent}}"
}

proc app_link_integrity_write_partition_manifest {
    path metadata before_boundary after_boundary comparison
} {
    file mkdir [file dirname $path]
    set fd [open $path w]
    fconfigure $fd -encoding utf-8 -translation lf
    puts $fd "{"
    puts $fd {  "schemaVersion": 1,}
    puts $fd {  "api": "coyote.app-link-partition-pins/v1",}
    puts $fd {  "kind": "coyote-application-partition-pin-manifest",}
    puts $fd "  \"board\": [app_link_integrity_json_string [dict get $metadata board]],"
    puts $fd "  \"fpgaArchitecture\": [app_link_integrity_json_string [dict get $metadata architecture]],"
    puts $fd "  \"fpgaPart\": [app_link_integrity_json_string [dict get $metadata part]],"
    puts $fd "  \"configuration\": [dict get $metadata configuration],"
    puts $fd "  \"identical\": [app_link_integrity_json_bool [dict get $comparison boundaryIdentical]],"
    puts $fd {  "densityUnit": "physical-partition-pin-locations-per-million-pblock-sites",}
    puts $fd {  "lockedShell": }
    app_link_integrity_write_partition_state $fd "  " $before_boundary
    puts $fd ","
    puts $fd {  "linkedApplication": }
    app_link_integrity_write_partition_state $fd "  " $after_boundary
    puts $fd ""
    puts $fd "}"
    close $fd
}

proc app_link_integrity_write_static_pair {fd indent before after identical} {
    puts $fd "${indent}{"
    puts $fd "${indent}  \"before\": {\"objectCount\": [dict get $before objectCount], \"sha256\": [app_link_integrity_json_string [dict get $before canonicalSha256]]},"
    puts $fd "${indent}  \"after\": {\"objectCount\": [dict get $after objectCount], \"sha256\": [app_link_integrity_json_string [dict get $after canonicalSha256]]},"
    puts $fd "${indent}  \"identical\": [app_link_integrity_json_bool $identical]"
    puts -nonewline $fd "${indent}}"
}

proc app_link_integrity_write_summary {
    path partition_manifest_name metadata before_boundary after_boundary
    before_static after_static comparison
} {
    set boundary_identical [expr {
        [dict get $before_boundary canonicalSha256] eq
        [dict get $after_boundary canonicalSha256]
    }]
    set placement_identical [expr {
        [dict get $before_static placement canonicalSha256] eq
        [dict get $after_static placement canonicalSha256] &&
        [dict get $before_static placement objectCount] ==
        [dict get $after_static placement objectCount]
    }]
    set routing_identical [expr {
        [dict get $before_static routing canonicalSha256] eq
        [dict get $after_static routing canonicalSha256] &&
        [dict get $before_static routing objectCount] ==
        [dict get $after_static routing objectCount]
    }]
    set outcome [expr {[dict get $comparison accepted] ? "accepted" : "rejected"}]

    file mkdir [file dirname $path]
    set fd [open $path w]
    fconfigure $fd -encoding utf-8 -translation lf
    puts $fd "{"
    puts $fd {  "schemaVersion": 1,}
    puts $fd {  "api": "coyote.app-link-integrity/v1",}
    puts $fd {  "kind": "coyote-application-link-integrity",}
    puts $fd "  \"outcome\": [app_link_integrity_json_string $outcome],"
    puts $fd "  \"board\": [app_link_integrity_json_string [dict get $metadata board]],"
    puts $fd "  \"fpgaArchitecture\": [app_link_integrity_json_string [dict get $metadata architecture]],"
    puts $fd "  \"fpgaPart\": [app_link_integrity_json_string [dict get $metadata part]],"
    puts $fd "  \"configuration\": [dict get $metadata configuration],"
    puts $fd "  \"vivadoVersion\": [app_link_integrity_json_string [dict get $metadata vivadoVersion]],"
    puts $fd "  \"shell\": {"
    puts $fd "    \"exportCmakeSha256\": [app_link_integrity_json_string [dict get $metadata shellContractSha256]],"
    puts $fd "    \"routedLockedCheckpointSha256\": [app_link_integrity_json_string [dict get $metadata shellCheckpointSha256]]"
    puts $fd "  },"
    puts $fd "  \"partitionPins\": {"
    puts $fd "    \"manifest\": [app_link_integrity_json_string $partition_manifest_name],"
    puts $fd "    \"beforeSha256\": [app_link_integrity_json_string [dict get $before_boundary canonicalSha256]],"
    puts $fd "    \"afterSha256\": [app_link_integrity_json_string [dict get $after_boundary canonicalSha256]],"
    puts $fd "    \"logicalPinCount\": [dict get $after_boundary logicalPinCount],"
    puts $fd "    \"physicalLocationCount\": [dict get $after_boundary physicalLocationCount],"
    puts $fd "    \"pblockSiteCount\": [dict get $after_boundary pblockSiteCount],"
    puts $fd "    \"locationsPerMillionPblockSites\": [dict get $after_boundary locationsPerMillionPblockSites],"
    puts $fd "    \"identical\": [app_link_integrity_json_bool $boundary_identical]"
    puts $fd "  },"
    puts $fd "  \"protectedStatic\": {"
    puts $fd {    "selection": "objects outside every application RP with IS_LOC_FIXED, IS_BEL_FIXED, or IS_ROUTE_FIXED",}
    if {[dict exists $metadata protectedStaticReference]} {
        puts $fd "    \"reference\": [app_link_integrity_json_string [dict get $metadata protectedStaticReference]],"
    }
    puts $fd {    "placement": }
    app_link_integrity_write_static_pair $fd "    " \
        [dict get $before_static placement] [dict get $after_static placement] \
        $placement_identical
    puts $fd ","
    puts $fd {    "routing": }
    app_link_integrity_write_static_pair $fd "    " \
        [dict get $before_static routing] [dict get $after_static routing] \
        $routing_identical
    puts $fd ""
    puts $fd "  },"
    puts $fd "  \"reasons\": [app_link_integrity_json_string_array [dict get $comparison reasons]]"
    puts $fd "}"
    close $fd
}

proc app_link_integrity_validate_region_layout {partition_paths} {
    if {[llength $partition_paths] == 0} {
        error "Native region-layout validation has no application partitions"
    }

    set regions {}
    foreach path $partition_paths {
        set cells [get_cells -quiet $path]
        if {[llength $cells] != 1} {
            error "Expected exactly one application partition $path, found [llength $cells]"
        }
        set cell [lindex $cells 0]
        # Vivado may omit parent Pblocks from get_pblocks -of_objects when
        # fabric descendants belong to the primary child; the XDC name is stable.
        set tail [lindex [split $path /] end]
        set pblock_name "pblock_$tail"
        set pblocks [get_pblocks -quiet $pblock_name]
        if {[llength $pblocks] != 1} {
            error "Expected exactly one application pblock $pblock_name, found [llength $pblocks]"
        }
        set pblock [lindex $pblocks 0]
        set pblock_name [app_link_integrity_property $pblock NAME true]
        set sites [get_sites -quiet -of_objects $pblock]
        if {[llength $sites] == 0} {
            error "Application pblock $pblock_name has no native sites after link"
        }
        set parent [app_link_integrity_property $pblock PARENT]
        # Parent-only layouts (empty clockRanges) intentionally have no child.
        set children [get_pblocks -quiet -filter "PARENT == $pblock_name"]
        if {[llength $children] > 1} {
            error "Application pblock $pblock_name has multiple primary child pblocks"
        }
        set primary_child ""
        set primary_cells {}
        if {[llength $children] == 1} {
            set primary_child [lindex $children 0]
            if {[app_link_integrity_property $primary_child PARENT true] ne $pblock_name} {
                error "Primary pblock parent association changed for $path"
            }
            if {[llength [get_sites -quiet -of_objects $primary_child]] == 0} {
                error "Primary pblock [app_link_integrity_property $primary_child NAME true] has no native sites"
            }
            if {[llength [get_sites -quiet -of_objects $primary_child \
                -filter {SITE_TYPE == SLICEL || SITE_TYPE == SLICEM}]] == 0} {
                error "Primary pblock for $path has no native SLICE fabric sites"
            }
            set primary_cells [get_cells -quiet -of_objects $primary_child]
            if {[llength $primary_cells] == 0} {
                error "Native primary pblock membership is empty for $path"
            }
        }
        set clock_sites [get_sites -quiet -of_objects $pblock \
            -filter {SITE_TYPE == BUFGCE_DIV}]
        if {$primary_child eq "" && [llength $clock_sites] > 0} {
            error "Application pblock $pblock_name reserves clock sites without a primary child"
        }
        if {$primary_child eq "" &&
            [llength [get_sites -quiet -of_objects $pblock \
                -filter {SITE_TYPE == SLICEL || SITE_TYPE == SLICEM}]] == 0} {
            error "Parent-only pblock for $path has no native SLICE fabric sites"
        }
        set root_cells [get_cells -quiet -of_objects $pblock]
        set primitives [get_cells -quiet -hierarchical \
            -filter "NAME =~ ${path}/* && IS_PRIMITIVE == 1"]
        if {[llength $root_cells] == 0 || [llength $primitives] == 0} {
            error "Native pblock membership is incomplete for $path"
        }
        set memberships [dict create]
        set parent_contains_rp false
        set membership_inputs [list parent $root_cells]
        if {$primary_child ne ""} {
            lappend membership_inputs primary $primary_cells
        }
        foreach {role cells_in_pblock} $membership_inputs {
            foreach member $cells_in_pblock {
                set name [app_link_integrity_property $member NAME true]
                if {![app_link_integrity_is_partition_object $name [list $path]]} {
                    error "Native $role pblock for $path contains foreign cell $name"
                }
                if {$role eq "parent" && $name eq $path} {
                    set parent_contains_rp true
                }
                if {[dict exists $memberships $name]} {
                    error "Native primitive $name belongs to multiple RP pblocks"
                }
                dict set memberships $name $role
            }
        }
        foreach primitive $primitives {
            set name [app_link_integrity_property $primitive NAME true]
            if {![dict exists $memberships $name]} {
                # Device subprimitives inherit their logical primitive's
                # assignment. In a split layout, the RP root alone does not
                # prove that an otherwise unassigned fabric cell is legal.
                set ancestor [file dirname $name]
                while {$ancestor ne $path && $ancestor ne "."} {
                    if {[dict exists $memberships $ancestor]} {
                        dict set memberships $name [dict get $memberships $ancestor]
                        break
                    }
                    set ancestor [file dirname $ancestor]
                }
                if {[dict exists $memberships $name]} {continue}
                if {$primary_child eq "" && $parent_contains_rp} {
                    dict set memberships $name parent
                } else {
                    error "RP primitive $name has no primary/parent pblock membership"
                }
            }
        }
        set clock_sites [get_sites -quiet -of_objects $pblock \
            -filter {SITE_TYPE == BUFGCE_DIV}]
        if {$primary_child ne ""} {
            set child_clock_sites [get_sites -quiet -of_objects $primary_child \
                -filter {SITE_TYPE == BUFGCE_DIV}]
            if {[llength [lsort -ascii -unique $child_clock_sites]] > 0} {
                error "Primary pblock for $path overlaps its parent clock reservation"
            }
        }
        set place_footprint [get_dfx_footprint -place -of_objects $cell]
        set route_footprint [get_dfx_footprint -route -of_objects $cell]
        if {[llength $place_footprint] == 0 || [llength $route_footprint] == 0} {
            error "Native DFX footprint is incomplete for $path"
        }
        # Raw route footprints can share legal global clock tiles; use Vivado's
        # native overlap classification instead of rejecting shared tiles.
        set route_overlaps [get_dfx_footprint -overlap -quiet -of_objects $cell]
        if {[llength $route_overlaps] > 0} {
            error "Application RP $path has native illegal route-footprint overlaps: [lindex $route_overlaps 0]"
        }
        set layout_sets {}
        foreach {kind objects} [list clockSites $clock_sites place $place_footprint] {
            set membership [dict create]
            foreach object $objects {
                dict set membership $object 1
            }
            dict set layout_sets $kind $membership
        }
        lappend regions [dict create \
            path $path pblock $pblock_name parent $parent \
            {*}$layout_sets]
    }

    for {set i 0} {$i < [llength $regions]} {incr i} {
        set left [lindex $regions $i]
        for {set j [expr {$i + 1}]} {$j < [llength $regions]} {incr j} {
            set right [lindex $regions $j]
            foreach kind {place clockSites} {
                set right_set [dict get $right $kind]
                dict for {object _} [dict get $left $kind] {
                    if {[dict exists $right_set $object]} {
                        error "Application regions [dict get $left path] and [dict get $right path] overlap in native $kind footprint: $object"
                    }
                }
            }
        }
    }
}

proc app_link_integrity_validate_region_layout_policy {partition_paths {strict 0}} {
    if {[catch {app_link_integrity_validate_region_layout $partition_paths} reason]} {
        # Only downgrade findings emitted by the layout checker itself. Missing
        # link objects, unreadable Vivado properties, and API/tool failures stay fatal.
        if {![regexp {^(Expected exactly one application pblock|Application pblock .* (?:has no native sites|reserves clock sites)|Application pblock .* multiple primary child pblocks|Primary pblock|Parent-only pblock|Native primary pblock|Native pblock membership|Native parent pblock|Native .* pblock .* contains foreign cell|Native primitive .* belongs to multiple RP pblocks|Native primitive|RP primitive|Primary pblock for|Application RP .* native illegal route-footprint overlaps|Native DFX footprint is incomplete|Application regions .* overlap in native)} $reason]} {
            error $reason
        }
        if {$strict} { error $reason }
        puts "WARNING: $reason"
        return 0
    }
    return 1
}

proc app_link_integrity_validate_pr_verify_report {report_path expected_partitions} {
    if {![file isfile $report_path] || [file size $report_path] == 0} {
        error "Native PR verification report is missing or empty: $report_path"
    }
    set fd [open $report_path r]
    set report [read $fd]
    close $fd
    if {[regexp -line {^[[:space:]]*(WARNING|ERROR|CRITICAL WARNING):} $report]} {
        error "Native PR verification report contains warnings or errors: $report_path"
    }
    foreach {message code} [regexp -all -inline {HDPRVerify-([0-9]+)} $report] {
        if {$code ne "42"} {
            error "Native PR verification report contains HDPRVerify-$code: $report_path"
        }
    }
    if {![regexp {PR_VERIFY: check points[^\n]* are compatible} $report] ||
        ![regexp {HDPRVerify-42: All DCPS provided to pr_verify have locked static} $report]} {
        error "Native PR verification did not establish locked-static compatibility: $report_path"
    }

    set evidence [dict create]
    foreach {field pattern} {
        partitions {Number of reconfigurable modules compared\s*=\s*([0-9]+)}
        partitionPins {Number of partition pins compared\s*=\s*([0-9]+)}
        staticCells {Number of static cells compared\s*=\s*([0-9]+)}
        staticNodes {Number of static routed nodes compared\s*=\s*([0-9]+)}
        staticPips {Number of static routed pips compared\s*=\s*([0-9]+)}
    } {
        set matches [regexp -all -inline $pattern $report]
        if {[llength $matches] != 4} {
            error "Native PR verification report has incomplete $field coverage: $report_path"
        }
        set reference_count [lindex $matches 1]
        set candidate_count [lindex $matches 3]
        if {$reference_count <= 0 || $reference_count != $candidate_count} {
            error "Native PR verification report has inconsistent $field coverage: $report_path"
        }
        if {$field eq "partitions" && $reference_count != $expected_partitions} {
            error "Native PR verification compared $reference_count RPs, expected $expected_partitions"
        }
        dict set evidence $field $reference_count
    }
    return $evidence
}

proc app_link_integrity_verify_native_pr {reference candidate report_path expected_partitions {strict 0}} {
    foreach path [list $reference $candidate] {
        if {![file isfile $path]} {
            error "Native PR verification checkpoint is missing: $path"
        }
    }
    file mkdir [file dirname $report_path]
    file delete -force $report_path
    set initial_errors [get_msg_config -severity ERROR -count]
    set initial_warnings [get_msg_config -severity WARNING -count]
    set initial_critical_warnings \
        [get_msg_config -severity {CRITICAL WARNING} -count]
    set failure ""
    if {[catch {pr_verify -full_check -file $report_path \
        -initial $reference -additional [list $candidate]} reason]} {
        set failure "Native PR verification failed: $reason"
    } elseif {[get_msg_config -severity ERROR -count] != $initial_errors ||
        [get_msg_config -severity WARNING -count] != $initial_warnings ||
        [get_msg_config -severity {CRITICAL WARNING} -count] != $initial_critical_warnings} {
        set failure "Native PR verification emitted a Vivado warning or error"
    } else {
        if {[catch {app_link_integrity_validate_pr_verify_report \
            $report_path $expected_partitions} evidence]} {
            set failure $evidence
        }
    }
    if {$failure ne ""} {
        if {$strict} { error $failure }
        puts "WARNING: $failure (report: $report_path)"
        return {}
    }
    return $evidence
}

proc app_link_integrity_validate_and_write {
    partition_manifest_path summary_path metadata before_boundary after_boundary
    before_static after_static {strict 0}
} {
    set comparison [app_link_integrity_compare \
        $before_boundary $after_boundary $before_static $after_static]
    app_link_integrity_write_partition_manifest \
        $partition_manifest_path $metadata $before_boundary $after_boundary $comparison
    app_link_integrity_write_summary \
        $summary_path [file tail $partition_manifest_path] $metadata \
        $before_boundary $after_boundary $before_static $after_static $comparison
    if {![dict get $comparison accepted]} {
        set message "Application link integrity check failed: [join [dict get $comparison reasons] {; }]"
        if {$strict} { error $message }
        puts "WARNING: $message (report: $summary_path)"
    }
    return $comparison
}

######################################################################################
# Region black boxes.
######################################################################################

# Turns a region's reconfigurable partition into a black box that keeps its
# Pblock. Implementation can leave unplaced primitives in a partition outside
# every Pblock, for example the constant drivers of tied-off pins. With such a
# cell, update_design collapses the partition into ROOT and deletes its Pblock,
# and the locked design no longer floorplans the region. Those cells therefore
# join the partition's Pblock first, and the Pblock must survive the black box.
# A partition without a Pblock of the floorplan's name is black-boxed as is.
proc app_link_integrity_black_box_region {path} {
    set pblock_name "pblock_[lindex [split $path /] end]"
    set pblock [get_pblocks -quiet $pblock_name]
    if {[llength $pblock] == 1} {
        set unassigned {}
        foreach cell [get_cells -quiet -hierarchical \
                -filter "NAME =~ $path/* && IS_PRIMITIVE == 1"] {
            if {[get_property LOC $cell] eq "" &&
                [llength [get_pblocks -quiet -of_objects $cell]] == 0} {
                lappend unassigned $cell
            }
        }
        if {[llength $unassigned] > 0} {
            puts "INFO: $pblock_name takes [llength $unassigned] unplaced cells of $path outside every Pblock"
            add_cells_to_pblock $pblock $unassigned
        }
    }
    update_design -black_box -cell $path
    if {[llength $pblock] == 1 && [llength [get_pblocks -quiet $pblock_name]] != 1} {
        error "Black box $path lost its Pblock $pblock_name"
    }
}

######################################################################################
# Retained application regions.
#
# An application build may implement only some regions. Every other region
# keeps the module, placement, and routing of the shell's routed configuration
# 0, locked. These procedures fingerprint the retained regions so a build can
# show they are identical to the shell's.
######################################################################################

proc app_link_integrity_region_path {region} {
    return "inst_shell/inst_dynamic/inst_user_wrapper_$region"
}

# Splits the region indices of an application into the implemented and the
# retained partition paths. An empty rebuild list implements every region.
proc app_link_integrity_rebuild_partitions {region_count rebuild_regions} {
    set rebuilt {}
    set retained {}
    for {set j 0} {$j < $region_count} {incr j} {
        if {[llength $rebuild_regions] == 0 || $j in $rebuild_regions} {
            lappend rebuilt [app_link_integrity_region_path $j]
        } else {
            lappend retained [app_link_integrity_region_path $j]
        }
    }
    foreach region $rebuild_regions {
        if {![string is integer -strict $region] || $region < 0 ||
            $region >= $region_count} {
            error "Rebuilt application region $region is not below the region count $region_count"
        }
    }
    return [list $rebuilt $retained]
}

# Top-level names of the nets connected to the boundary pins of a partition.
proc app_link_integrity_partition_parent_nets {path} {
    set cells [get_cells -quiet $path]
    if {[llength $cells] != 1} {
        error "Expected exactly one application partition $path, found [llength $cells]"
    }
    set nets [get_nets -quiet -of_objects [get_pins -quiet -of_objects $cells]]
    if {[llength $nets] == 0} {
        return {}
    }
    set parents {}
    foreach net $nets parent [get_property -quiet PARENT $nets] {
        if {$parent eq ""} {
            set parent [get_property NAME $net]
        }
        lappend parents $parent
    }
    return [lsort -ascii -unique $parents]
}

# Fingerprints the placement and routing of one retained partition:
#   - every primitive cell below the partition with its LOC and BEL;
#   - the ROUTE of every net wholly inside the partition, and of every net
#     crossing its boundary that no implemented partition shares.
# Boundary nets shared with an implemented partition (for example a clock
# that also enters it) legitimately gain routes there and are counted only;
# their static part is covered by native PR verification. Power and ground
# nets are excluded for the same reason. Lock state is not recorded, so a
# locked and an unlocked copy of the same implementation are identical.
proc app_link_integrity_capture_region_implementation {
    path shared_parents placement_path routing_path
} {
    set cells [get_cells -quiet $path]
    if {[llength $cells] != 1} {
        error "Expected exactly one retained application partition $path, found [llength $cells]"
    }
    if {[app_link_integrity_is_true [app_link_integrity_property $cells IS_BLACKBOX]]} {
        error "Retained application partition $path is a black box"
    }
    current_instance -quiet
    current_instance -quiet $path
    set primitives [get_cells -quiet -hierarchical -filter {IS_PRIMITIVE == 1}]
    set nets [get_nets -quiet -hierarchical \
        -filter {TYPE != "POWER" && TYPE != "GROUND"}]
    current_instance -quiet

    set placement_records {}
    if {[llength $primitives] > 0} {
        foreach name [get_property NAME $primitives] \
            ref [get_property REF_NAME $primitives] \
            loc [get_property LOC $primitives] \
            bel [get_property BEL $primitives] {
            lappend placement_records [list cell $name $ref $loc $bel]
        }
    }
    if {[llength $placement_records] == 0} {
        error "Retained application partition $path has no primitive cells"
    }

    # Vivado names a hierarchical net group after one of its segments (PARENT),
    # not necessarily the topmost one, so a net driven inside the partition
    # can carry an inner name even when it leaves the partition.
    set shared [dict create]
    foreach parent $shared_parents {
        dict set shared $parent 1
    }
    set boundary_parents [dict create]
    foreach parent [app_link_integrity_partition_parent_nets $path] {
        dict set boundary_parents $parent 1
    }
    set internal {}
    if {[llength $nets] > 0} {
        foreach net $nets name [get_property NAME $nets] \
            parent [get_property -quiet PARENT $nets] {
            if {($parent eq "" || $parent eq $name) &&
                ![dict exists $boundary_parents $name]} {
                lappend internal $net
            }
        }
    }
    set boundary_names {}
    set shared_count 0
    foreach parent [dict keys $boundary_parents] {
        if {[dict exists $shared $parent]} {
            incr shared_count
        } else {
            lappend boundary_names $parent
        }
    }
    set boundary {}
    if {[llength $boundary_names] > 0} {
        set boundary [get_nets -quiet $boundary_names \
            -filter {TYPE != "POWER" && TYPE != "GROUND"}]
    }

    set routing_records {}
    foreach {kind group} [list internal $internal boundary $boundary] {
        if {[llength $group] == 0} {
            continue
        }
        foreach name [get_property NAME $group] \
            route [get_property ROUTE $group] {
            lappend routing_records [list $kind $name $route]
        }
    }
    if {[llength $routing_records] == 0} {
        error "Retained application partition $path has no routed nets"
    }

    app_link_integrity_write_canonical_records $placement_path \
        [linsert $placement_records 0 [list format coyote-retained-region-placement-v1]]
    app_link_integrity_write_canonical_records $routing_path \
        [linsert $routing_records 0 [list format coyote-retained-region-routing-v1]]
    return [dict create \
        path $path \
        primitiveCount [llength $placement_records] \
        placementSha256 [app_link_integrity_sha256_file $placement_path] \
        internalNetCount [llength $internal] \
        boundaryNetCount [llength $boundary] \
        sharedBoundaryNetCount $shared_count \
        routingSha256 [app_link_integrity_sha256_file $routing_path]]
}

# Fingerprints every retained partition of the open design.
proc app_link_integrity_capture_retained_regions {
    retained_paths rebuilt_paths scratch_prefix
} {
    set shared {}
    foreach path $rebuilt_paths {
        lappend shared {*}[app_link_integrity_partition_parent_nets $path]
    }
    set shared [lsort -ascii -unique $shared]
    set snapshots {}
    foreach path $retained_paths {
        set tail [lindex [split $path /] end]
        lappend snapshots [app_link_integrity_capture_region_implementation \
            $path $shared \
            "${scratch_prefix}_${tail}_placement.txt" \
            "${scratch_prefix}_${tail}_routing.txt"]
    }
    return $snapshots
}

proc app_link_integrity_compare_retained_regions {reference candidate} {
    set reasons {}
    if {[llength $reference] != [llength $candidate]} {
        return [list "retained region count changed from [llength $reference] to [llength $candidate]"]
    }
    foreach before $reference after $candidate {
        set path [dict get $before path]
        if {[dict get $after path] ne $path} {
            lappend reasons "retained region order changed at $path"
            continue
        }
        foreach key {
            primitiveCount placementSha256 internalNetCount boundaryNetCount
            sharedBoundaryNetCount routingSha256
        } {
            if {[dict get $before $key] ne [dict get $after $key]} {
                lappend reasons "retained region $path $key changed"
            }
        }
    }
    return $reasons
}

proc app_link_integrity_write_retained_snapshot {fd indent snapshot} {
    puts $fd "${indent}\{"
    puts $fd "${indent}  \"primitiveCount\": [dict get $snapshot primitiveCount],"
    puts $fd "${indent}  \"placementSha256\": [app_link_integrity_json_string [dict get $snapshot placementSha256]],"
    puts $fd "${indent}  \"internalNetCount\": [dict get $snapshot internalNetCount],"
    puts $fd "${indent}  \"boundaryNetCount\": [dict get $snapshot boundaryNetCount],"
    puts $fd "${indent}  \"sharedBoundaryNetCount\": [dict get $snapshot sharedBoundaryNetCount],"
    puts $fd "${indent}  \"routingSha256\": [app_link_integrity_json_string [dict get $snapshot routingSha256]]"
    puts -nonewline $fd "${indent}\}"
}

# Writes coyote.app-retained-regions/v1 evidence and fails when a retained
# region differs from the reference. Partial images are written only for the
# implemented regions, so a retained region that changed would leave the
# device running a module that no image describes; this check is never
# advisory.
proc app_link_integrity_require_retained_regions {
    summary_path phase metadata rebuilt_paths reference candidate
} {
    set reasons [app_link_integrity_compare_retained_regions $reference $candidate]
    file mkdir [file dirname $summary_path]
    set fd [open $summary_path w]
    fconfigure $fd -encoding utf-8 -translation lf
    puts $fd "\{"
    puts $fd "  \"schemaVersion\": 1,"
    puts $fd "  \"api\": \"coyote.app-retained-regions/v1\","
    puts $fd "  \"phase\": [app_link_integrity_json_string $phase],"
    puts $fd "  \"outcome\": \"[expr {[llength $reasons] == 0 ? {accepted} : {rejected}}]\","
    puts $fd "  \"reasons\": [app_link_integrity_json_string_array $reasons],"
    foreach key [lsort [dict keys $metadata]] {
        puts $fd "  [app_link_integrity_json_string $key]: [app_link_integrity_json_string [dict get $metadata $key]],"
    }
    puts $fd "  \"implementedRegions\": [app_link_integrity_json_string_array $rebuilt_paths],"
    puts $fd "  \"retainedRegions\": \["
    set count [llength $reference]
    for {set k 0} {$k < $count} {incr k} {
        set before [lindex $reference $k]
        set after [lindex $candidate $k]
        set identical [expr {[llength [app_link_integrity_compare_retained_regions \
            [list $before] [list $after]]] == 0}]
        puts $fd "    \{"
        puts $fd "      \"path\": [app_link_integrity_json_string [dict get $before path]],"
        puts $fd "      \"identical\": [app_link_integrity_json_bool $identical],"
        puts -nonewline $fd "      \"reference\": "
        app_link_integrity_write_retained_snapshot $fd "      " $before
        puts $fd ","
        puts -nonewline $fd "      \"candidate\": "
        app_link_integrity_write_retained_snapshot $fd "      " $after
        puts $fd ""
        puts -nonewline $fd "    \}"
        if {$k + 1 < $count} { puts $fd "," } else { puts $fd "" }
    }
    puts $fd "  \]"
    puts $fd "\}"
    close $fd
    if {[llength $reasons] > 0} {
        error "Retained application regions differ from the shell: [join $reasons {; }] (report: $summary_path)"
    }
}

# Names of the sites that carry PROHIBIT, as a sorted list.
proc app_link_integrity_prohibited_sites {} {
    set sites {}
    foreach site [get_sites -quiet -filter {PROHIBIT == 1}] {
        lappend sites [get_property NAME $site]
    }
    return [lsort -unique $sites]
}

# place_design prohibits the sites of a reconfigurable partition that static
# nets route through. In a one-region application the retained partitions are
# routed and locked, so their boundary nets route through them and the sites
# of their own locked cells become prohibited, which bitstream DRC then
# reports as PLDL-1. The shell implemented those modules without these
# prohibits. This restores that state for the sites the phase newly
# prohibited that hold locked cells of a retained partition. A site that also
# holds any other cell is an error, so the release never covers a newly
# placed cell; newly prohibited sites without retained cells stay prohibited.
proc app_link_integrity_release_retained_prohibits {
    retained_partitions before_sites report_path
} {
    set released {}
    set fd [open $report_path w]
    fconfigure $fd -encoding utf-8 -translation lf
    puts $fd "# Newly prohibited sites holding locked cells of retained application partitions, released"
    foreach site [app_link_integrity_prohibited_sites] {
        if {$site in $before_sites} { continue }
        set retained 0
        set other {}
        foreach cell [get_cells -quiet -of_objects [get_sites $site]] {
            set name [get_property NAME $cell]
            set owned 0
            foreach path $retained_partitions {
                if {[string first "$path/" $name] == 0} { set owned 1 }
            }
            if {$owned && [get_property IS_LOC_FIXED $cell]} {
                incr retained
            } else {
                lappend other $name
            }
        }
        if {$retained == 0} { continue }
        if {[llength $other] > 0} {
            close $fd
            error "Prohibited site $site holds locked retained-region cells and [llength $other] other cell(s), e.g. [lindex $other 0]"
        }
        puts $fd "$site $retained"
        lappend released $site
    }
    close $fd
    if {[llength $released] > 0} {
        set_property PROHIBIT false [get_sites $released]
    }
    puts "** Released [llength $released] retained-region site prohibit(s) (report: $report_path)"
    return [llength $released]
}
