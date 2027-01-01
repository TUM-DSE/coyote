"""Execute production Tcl with a recording Vivado boundary; no physical claims."""
import pathlib
import subprocess
import sys
import tempfile

root = pathlib.Path(sys.argv[1]).resolve()

# Retained-region fingerprints need a Vivado design; record the calls instead.
RETAINED_MOCKS = """
proc app_link_integrity_sha256_file {path} { return [string repeat a 64] }
proc app_link_integrity_capture_retained_regions {retained rebuilt prefix} {
    puts "CAPTURE_RETAINED retained={$retained} rebuilt={$rebuilt}"
    return [list $retained]
}
proc app_link_integrity_require_retained_regions {summary phase metadata rebuilt reference candidate} {
    puts "REQUIRE_RETAINED $phase [file tail $summary] rebuilt={$rebuilt}"
}
"""

# Designs without a floorplan model have no Pblocks.
NO_PBLOCKS = """
proc get_pblocks {args} { return {} }
"""

# A region floorplan after implementation. Each leaf cell has a LOC (empty when
# unplaced) and a Pblock (empty when outside every Pblock). Like Vivado,
# update_design collapses a partition that holds a cell outside every Pblock
# into ROOT and deletes the partition's Pblock.
def floorplan(cells):
    entries = " ".join(f"{{{name}}} {{{{{loc}}} {{{pblock}}}}}" for name, loc, pblock in cells)
    pblocks = sorted({pblock for _, _, pblock in cells if pblock})
    return f"""
set ::mock_pblocks {{{' '.join(pblocks)}}}
set ::mock_cells [dict create {entries}]
""" + r"""
proc get_pblocks {args} {
    set i [lsearch $args -of_objects]
    if {$i >= 0} {
        set cell [lindex $args [expr {$i + 1}]]
        if {[dict exists $::mock_cells $cell]} { return [lindex [dict get $::mock_cells $cell] 1] }
        return {}
    }
    set name [lindex $args end]
    if {$name in $::mock_pblocks} { return $name }
    return {}
}
proc get_cells {args} {
    regexp {NAME =~ (\S+)} [lindex $args [expr {[lsearch $args -filter] + 1}]] -> pattern
    set out {}
    dict for {name attrs} $::mock_cells {
        if {[string match $pattern $name]} { lappend out $name }
    }
    return $out
}
proc get_property {property cell} {
    if {$property ne "LOC"} { error "unexpected get_property $property" }
    return [lindex [dict get $::mock_cells $cell] 0]
}
proc add_cells_to_pblock {pblock cells} {
    puts "CALL add_cells_to_pblock $pblock $cells"
    foreach cell $cells {
        dict set ::mock_cells $cell [list [lindex [dict get $::mock_cells $cell] 0] $pblock]
    }
}
proc update_design {args} {
    puts "CALL update_design $args"
    set path [lindex $args end]
    set pblock "pblock_[lindex [split $path /] end]"
    dict for {name attrs} $::mock_cells {
        if {[string match "$path/*" $name] && [lindex $attrs 1] eq ""} {
            set ::mock_pblocks [lsearch -all -inline -not -exact $::mock_pblocks $pblock]
        }
    }
}
"""


def run_flow(
    template, regions=3, configs=1, arch="versal", nested=0, validate_layout=0,
    build_app=0, require_layout=0, require_pr_verify=0, extra_cfg="", design=NO_PBLOCKS,
):
    with tempfile.TemporaryDirectory() as tmp:
        work = pathlib.Path(tmp)
        (work / "config_0").mkdir()
        (work / "config_0/shell_routed_c0.dcp").touch()
        (work / "base.tcl").write_text(f"""
array set cfg {{n_config {configs} n_reg {regions} fpga_arch {arch} en_shell_pblock {nested} fplan_path floorplan.xdc static_path static fdev v80 pcie_gen 4 en_pr 1 build_shell 1 build_app {build_app} validate_region_layout {validate_layout} shell_path {{{work}/shell}} app_parent_reference 0 app_regions {{{' '.join(str(r) for r in range(regions))}}} {extra_cfg}}}
set build_dir {{{work}}}
set dcp_dir {{{work}}}
set rprt_dir {{{work}/reports}}
set hw_dir hardware
set root_dir {{{root}}}
set part test_part
set bit_dir {{{work}/bitstreams}}
set clr_error red
set clr_flow blue
set clr_cmplt green
proc color {{c message}} {{return $message}}
proc version {{args}} {{return 2025.1}}
proc get_files {{args}} {{return $args}}
proc get_filesets {{args}} {{return $args}}
proc get_msg_config {{args}} {{return 0}}
proc add_dynamic_impl_constraints {{}} {{puts "CALL add_dynamic_impl_constraints"}}
foreach cmd {{create_project add_files set_property link_design write_checkpoint close_project open_checkpoint update_design lock_design pr_recombine write_device_image write_debug_probes set_param exec}} {{
    proc $cmd {{args}} {{puts "CALL [lindex [info level 0] 0] $args"}}
}}
""" + design)
        (work / "app_link_integrity.tcl").write_text(f"""
source {{{root}/scripts/dyn/app_link_integrity.tcl}}
""" + RETAINED_MOCKS + """
proc app_link_integrity_validate_region_layout {partitions} {
    puts "NATIVE_LAYOUT_VALIDATE $partitions"
}
proc app_link_integrity_validate_region_layout_policy {partitions {strict 0}} {
    puts "NATIVE_LAYOUT_VALIDATE $partitions strict=$strict"
}
proc require_clean_application_link {args} {
    puts "CLEAN_LINK_GATE $args"
}
proc app_link_integrity_verify_native_pr {reference candidate report expected {strict 0}} {
    puts "NATIVE_PR_VERIFY initial=$reference additional=$candidate report=$report regions=$expected"
}
""")
        script = (root / "scripts" / template).read_text().replace(
            "${CMAKE_BINARY_DIR}", str(work)
        ).replace("${REQUIRE_APPLICATION_PARTITION_LAYOUT}", str(require_layout)).replace(
            "${REQUIRE_PR_VERIFY}", str(require_pr_verify)
        )
        (work / "flow.tcl").write_text(script)
        result = subprocess.run(["tclsh", str(work / "flow.tcl")], text=True, capture_output=True)
        return result.returncode, result.stdout + result.stderr


for regions in (1, 3):
    code, output = run_flow("dyn/flow_dyn_link_versal.tcl.in", regions)
    assert code == 0, output
    cells = [f"inst_shell/inst_dynamic/inst_user_wrapper_{r}" for r in range(regions)]
    for r, cell in enumerate(cells):
        assert f"user_synthed_c0_{r}.dcp" in output, output
        assert f"CALL set_property SCOPED_TO_CELLS {cell} " in output, output
    link = next(line for line in output.splitlines() if line.startswith("CALL link_design"))
    assert all(cell in link for cell in cells), output
    assert f"inst_user_wrapper_{regions}" not in output, output

    code, output = run_flow("dyn/flow_dyn_finalize.tcl.in", regions)
    assert code == 0, output
    blackboxes = [line for line in output.splitlines() if line.startswith("CALL update_design")]
    assert blackboxes == [f"CALL update_design -black_box -cell {cell}" for cell in cells], output
    assert output.index(blackboxes[-1]) < output.index("CALL lock_design -level routing") < output.index("shell_routed_locked.dcp"), output
    assert "pr_recombine" not in output, output

    code, output = run_flow("impl/bitgen.tcl.in", regions)
    assert code == 0, output
    partials = [line for line in output.splitlines() if line.startswith("CALL write_device_image -force -cell")]
    assert len(partials) == regions, output
    for r, line in enumerate(partials):
        assert f"-cell {cells[r]} " in line and line.endswith(f"/config_0/vfpga_c0_{r}.pdi"), output
    assert "shell_top.pdi" not in output, output
    assert "CALL write_device_image -force -no_partial_pdifile" in output, output

# A PR shell without the A72 keeps its single-step image. With the A72 the
# static is re-implemented inside the shell, so the full image gets the same
# base PDI and delayed-handoff A72 image as a static build; partials do not.
code, output = run_flow("impl/bitgen.tcl.in", 3)
assert code == 0, output
assert "cyt_top_base.pdi" not in output and "--combine" not in output, output
code, output = run_flow(
    "impl/bitgen.tcl.in", 3,
    extra_cfg="en_apu 1 en_amc 0 en_v80_r5_provider 0",
)
assert code == 0, output
assert "fw/apu_v80/build.sh" in output and "static_files/apu.elf" in output, output
combine = next(line for line in output.splitlines() if "--combine" in line)
assert "bitstreams/cyt_top_base.pdi - bitstreams/static_files/apu.elf" in combine, output
assert output.index("cyt_top_base.pdi") < output.index("--combine") < output.rindex("cyt_top_combine.bif"), output
assert output.count("CALL write_device_image -force -cell") == 3, output

code, output = run_flow("dyn/flow_dyn_link_versal.tcl.in", 2, validate_layout=1)
assert code == 0, output
assert output.index("CALL link_design") < output.index("NATIVE_LAYOUT_VALIDATE") < output.index("CLEAN_LINK_GATE") < output.index("shell_linked_c0.dcp"), output

code, output = run_flow("impl/bitgen.tcl.in", 2, configs=2, build_app=1)
assert code == 0, output
assert output.count("NATIVE_PR_VERIFY initial=") == 2 and "additional=" in output and "regions=2" in output, output
last_verify = output.rindex("NATIVE_PR_VERIFY")
first_partial = output.index("CALL write_device_image -force -cell")
assert last_verify < first_partial, output

# An app implementing region 2 of 3 checks the retained regions against the
# shell and writes only region 2's partial; the full image is optional.
code, output = run_flow("impl/bitgen.tcl.in", 3, build_app=1, extra_cfg="app_rebuild_regions {2}")
assert code == 0, output
partials = [line for line in output.splitlines() if line.startswith("CALL write_device_image -force -cell")]
assert len(partials) == 1 and "inst_user_wrapper_2 " in partials[0] and partials[0].endswith("/config_0/vfpga_c0_2.pdi"), output
assert "REQUIRE_RETAINED routed app_retained_regions_c0.json" in output, output
assert output.index("REQUIRE_RETAINED") < output.index("CALL write_device_image -force -cell"), output
assert "full_image" not in output, output
code, output = run_flow(
    "impl/bitgen.tcl.in", 3, build_app=1,
    extra_cfg="app_rebuild_regions {2} app_write_full_image 1 en_apu 1 en_amc 0 en_v80_r5_provider 0",
)
assert code == 0, output
assert "-no_partial_pdifile" in output and "config_0/full_image/cyt_top.pdi" in output, output
combine = [line for line in output.splitlines() if "--combine" in line]
assert any("bitstreams/config_0/full_image/cyt_top_base.pdi - bitstreams/config_0/full_image/static_files/apu.elf" in line for line in combine), output

for template in ("dyn/flow_dyn_link_versal.tcl.in", "dyn/flow_dyn_finalize.tcl.in"):
    for overrides in ({"configs": 2}, {"regions": 0}, {"regions": 16}, {"nested": 1}):
        code, output = run_flow(template, **overrides)
        assert code != 0 and "CALL " not in output, output
code, output = run_flow("dyn/flow_dyn_finalize.tcl.in", arch="ultrascale_plus")
assert code != 0 and "CALL " not in output, output

# Locking keeps every region's Pblock. An unplaced cell of region 1 outside
# every Pblock (a constant driver) joins region 1's Pblock before the black box.
regions = [f"inst_shell/inst_dynamic/inst_user_wrapper_{r}" for r in range(3)]
placed = [(f"{cell}/logic/reg", f"SLICE_X{r}Y0", f"pblock_inst_user_wrapper_{r}_primary")
          for r, cell in enumerate(regions)]
parents = [(f"{cell}/edge/reg", f"SLICE_X{r}Y1", f"pblock_inst_user_wrapper_{r}")
           for r, cell in enumerate(regions)]
constant = f"{regions[1]}/fifo/VCC"
code, output = run_flow(
    "dyn/flow_dyn_finalize.tcl.in", 3, design=floorplan(placed + parents + [(constant, "", "")])
)
assert code == 0, output
assign = output.index(f"CALL add_cells_to_pblock pblock_inst_user_wrapper_1 {constant}")
assert assign < output.index(f"CALL update_design -black_box -cell {regions[1]}"), output
assert output.count("CALL add_cells_to_pblock") == 1, output
assert output.index(f"CALL update_design -black_box -cell {regions[2]}") < output.index("CALL lock_design"), output
assert "shell_routed_locked.dcp" in output, output

# A placed cell outside every Pblock still collapses its region; the shell is
# not locked without the region's Pblock.
stray = (f"{regions[1]}/fifo/reg", "SLICE_X9Y9", "")
code, output = run_flow(
    "dyn/flow_dyn_finalize.tcl.in", 3, design=floorplan(placed + parents + [stray])
)
assert code != 0 and f"Black box {regions[1]} lost its Pblock pblock_inst_user_wrapper_1" in output, output
assert "CALL add_cells_to_pblock" not in output and "CALL lock_design" not in output, output
assert "shell_routed_locked.dcp" not in output, output
def run_app_link(
    regions, arch="versal", configs=1, validate_layout=0,
    require_layout=0, require_pr_verify=0, extra_cfg="",
):
    with tempfile.TemporaryDirectory() as tmp:
        work = pathlib.Path(tmp)
        (work / "config_0").mkdir()
        (work / "shell/checkpoints/config_0").mkdir(parents=True)
        (work / "shell/checkpoints/shell_routed_locked.dcp").touch()
        (work / "shell/checkpoints/config_0/shell_routed_c0.dcp").touch()
        (work / "shell/export.cmake").touch()
        (work / "base.tcl").write_text(f"""
array set cfg {{n_config {configs} n_reg {regions} fpga_arch {arch} fdev v80 fplan_path floorplan.xdc validate_region_layout {validate_layout} shell_path {{{work}/shell}} app_regions {{{' '.join(str(r) for r in range(regions))}}} {extra_cfg}}}
set dcp_dir {{{work}}}
set rprt_dir {{{work}/reports}}
set part test_part
set clr_error red
proc color {{c message}} {{return $message}}
proc version {{args}} {{return 2025.1}}
proc get_msg_config {{args}} {{return 0}}
proc get_files {{args}} {{return $args}}
proc get_filesets {{args}} {{return $args}}
proc add_dynamic_impl_constraints {{}} {{puts "CALL add_dynamic_impl_constraints"}}
foreach cmd {{create_project add_file add_files set_property link_design write_checkpoint close_project open_checkpoint update_design lock_design read_checkpoint}} {{
    proc $cmd {{args}} {{puts "CALL [lindex [info level 0] 0] $args"}}
}}
""" + NO_PBLOCKS)
        (work / "app_link_integrity.tcl").write_text(f"""
source {{{root}/scripts/dyn/app_link_integrity.tcl}}
""" + RETAINED_MOCKS + """
proc app_link_integrity_sha256_file {path} { return [string repeat a 64] }
proc app_link_integrity_capture_boundary {partitions path} {
    puts "CAPTURE_BOUNDARY $path $partitions"
    return boundary
}
proc app_link_integrity_capture_protected_static {partitions placement routing} {
    puts "CAPTURE_STATIC $partitions"
    return static
}
proc app_link_integrity_validate_and_write {manifest summary metadata before after static_before static_after {strict 0}} {
    puts "VALIDATE $manifest $summary"
}
proc app_link_integrity_validate_region_layout {partitions} {
    puts "NATIVE_LAYOUT_VALIDATE $partitions"
}
proc app_link_integrity_validate_region_layout_policy {partitions {strict 0}} {
    puts "NATIVE_LAYOUT_VALIDATE $partitions strict=$strict"
}
proc require_clean_application_link {args} { puts "CALL require_clean_application_link $args" }
""")
        script = (root / "scripts/dyn/flow_app_link.tcl.in").read_text().replace(
            "${CMAKE_BINARY_DIR}", str(work)
        ).replace("${REQUIRE_APPLICATION_PARTITION_LAYOUT}", str(require_layout)).replace(
            "${REQUIRE_PR_VERIFY}", str(require_pr_verify)
        )
        (work / "flow.tcl").write_text(script)
        result = subprocess.run(["tclsh", str(work / "flow.tcl")], text=True, capture_output=True)
        return result.returncode, result.stdout + result.stderr

code, output = run_app_link(2, validate_layout=1)
assert code == 0, output
for region in range(2):
    cell = f"inst_shell/inst_dynamic/inst_user_wrapper_{region}"
    assert f"user_synthed_c0_{region}.dcp" in output, output
    assert f"CALL set_property SCOPED_TO_CELLS {cell} " in output, output
    assert output.count(cell) >= 5, output
assert output.count("\nVALIDATE ") == 1, output
assert "NATIVE_LAYOUT_VALIDATE inst_shell/inst_dynamic/inst_user_wrapper_0 inst_shell/inst_dynamic/inst_user_wrapper_1" in output, output
assert "CALL link_design -mode default -reconfig_partitions {inst_shell/inst_dynamic/inst_user_wrapper_0 inst_shell/inst_dynamic/inst_user_wrapper_1}" in output, output

code, output = run_app_link(15)
assert code == 0, output
link = next(line for line in output.splitlines() if line.startswith("CALL link_design"))
assert all(f"inst_shell/inst_dynamic/inst_user_wrapper_{region}" in link for region in range(15)), output
assert "user_synthed_c0_14.dcp" in output and "app_link_integrity_c0.json" in output, output
code, output = run_app_link(1, arch="ultrascale_plus")
assert code == 0, output
assert "inst_shell/inst_dynamic/inst_user_wrapper_0" in output, output

for regions, arch, configs in ((0, "versal", 1), (16, "versal", 1), (2, "ultrascale_plus", 1), (1, "versal", 2)):
    code, output = run_app_link(regions, arch, configs)
    assert code != 0 and "CALL " not in output, output
print("PASS: immutable app link accepts two V80 regions and rejects invalid topology before Vivado calls")

# Implementing one region of three: start from the shell's routed
# configuration 0, black-box and refill only that region, lock everything else,
# and fingerprint the retained regions before and after.
code, output = run_app_link(3, extra_cfg="app_rebuild_regions {2}")
assert code == 0, output
cells = [f"inst_shell/inst_dynamic/inst_user_wrapper_{r}" for r in range(3)]
assert "CALL link_design" not in output, output
opened = [line for line in output.splitlines() if line.startswith("CALL open_checkpoint")]
assert any(line.endswith("/shell/checkpoints/config_0/shell_routed_c0.dcp") for line in opened), output
calls = [line for line in output.splitlines() if line.startswith(("CALL update_design", "CALL lock_design", "CALL read_checkpoint"))]
assert calls[0] == f"CALL update_design -black_box -cell {cells[2]}", output
assert calls[1] == "CALL lock_design -level routing", output
assert len(calls) == 3 and calls[2].startswith(f"CALL read_checkpoint -cell {cells[2]} ") and calls[2].endswith("user_synthed_c0_2.dcp"), output
assert "user_synthed_c0_0.dcp" not in output and "user_synthed_c0_1.dcp" not in output, output
assert output.count(f"CAPTURE_RETAINED retained={{{cells[0]} {cells[1]}}} rebuilt={{{cells[2]}}}") == 2, output
assert f"REQUIRE_RETAINED link app_retained_regions_link_c0.json rebuilt={{{cells[2]}}}" in output, output
assert output.index("REQUIRE_RETAINED") < output.rindex("CALL write_checkpoint"), output
# The static baseline is the composed design before the new module is read.
lock = output.index("CALL lock_design")
assert lock < output.index("CAPTURE_STATIC", lock) < output.index("CALL read_checkpoint"), output
for bad in ("app_rebuild_regions {3}", "app_rebuild_regions {x}"):
    code, output = run_app_link(3, extra_cfg=bad)
    assert code != 0 and "CALL " not in output, output
print("PASS: one-region app link keeps the other regions of the routed shell")

# Exercise CMake's actual public artifact inventory macro, not a copied loop.
for regions in (1, 3):
    with tempfile.TemporaryDirectory() as tmp:
        work = pathlib.Path(tmp)
        floorplan = work / "floorplan.xdc"
        floorplan.touch()
        (work / "FindVivado.cmake").write_text("set(VIVADO_FOUND TRUE)\n")
        script = work / "inventory.cmake"
        script.write_text(f"""
set(CMAKE_MODULE_PATH "{work}")
include("{root}/cmake/FindCoyoteHW.cmake")
set(CYT_DIR "{root}")
set(CMAKE_BINARY_DIR "{work}")
set(N_CONFIG 1)
set(N_REGIONS {regions})
set(FPGA_ARCH versal)
set(FDEV_NAME v80)
set(BUILD_SHELL 1)
set(EN_PR 1)
set(FPLAN_PATH "{floorplan}")
set(IMPLEMENTATION_PHASE link)
gen_dep_lists()
configure_file("{root}/scripts/export.cmake.in" "{work}/export.cmake")
file(WRITE "{work}/inventory.txt" "${{DEP_DCP_LIST_SYNTH_USER}}\n${{DEP_DCP_LIST_BGEN}}\n${{DEP_DCP_LIST_DYN}}")
""")
        result = subprocess.run(["cmake", "-P", str(script)], cwd=work, text=True, capture_output=True)
        assert result.returncode == 0, result.stdout + result.stderr
        lines = (work / "inventory.txt").read_text().splitlines()
        synth, images, dynamic = [set(pathlib.Path(p).relative_to(work).as_posix() for p in line.split(";")) for line in lines]
        assert synth == {f"checkpoints/config_0/user_synthed_c0_{r}.dcp" for r in range(regions)}, synth
        assert images == {"bitstreams/cyt_top.pdi", "bitstreams/cyt_top.ltx"} | {
            f"bitstreams/config_0/vfpga_c0_{r}.{ext}" for r in range(regions) for ext in ("pdi", "ltx")
        }, images
        assert "checkpoints/shell_routed_locked.dcp" in dynamic, dynamic
        exported = (work / "export.cmake").read_text()
        assert f"set(N_CONFIG 1)" in exported and f"set(N_REGIONS {regions})" in exported, exported
# App-only V80 bitgen declares its all-region PR report against the exact parent.
with tempfile.TemporaryDirectory() as tmp:
    work = pathlib.Path(tmp)
    floorplan = work / "floorplan.xdc"
    floorplan.touch()
    (work / "FindVivado.cmake").write_text("set(VIVADO_FOUND TRUE)\n")
    script = work / "app-inventory.cmake"
    script.write_text(f"""
set(CMAKE_MODULE_PATH "{work}")
include("{root}/cmake/FindCoyoteHW.cmake")
set(CYT_DIR "{root}")
set(CMAKE_BINARY_DIR "{work}")
set(N_CONFIG 1)
set(N_REGIONS 2)
set(FPGA_ARCH versal)
set(FDEV_NAME v80)
set(BUILD_SHELL 0)
set(BUILD_APP 1)
set(EN_PR 1)
set(SHELL_PATH "{work}/shell")
set(FPLAN_PATH "{floorplan}")
set(IMPLEMENTATION_PHASE link)
gen_dep_lists()
file(WRITE "{work}/inventory.txt" "${{DEP_DCP_LIST_BGEN}}")
""")
    result = subprocess.run(["cmake", "-P", str(script)], cwd=work, text=True, capture_output=True)
    assert result.returncode == 0, result.stdout + result.stderr
    inventory = set((work / "inventory.txt").read_text().split(";"))
    assert f"{work}/reports/config_0/native_pr_verify.rpt" in inventory, inventory
    assert {f"{work}/bitstreams/config_0/vfpga_c0_{r}.pdi" for r in range(2)} <= inventory, inventory

# APP_REBUILD_REGIONS selects the implemented regions; only their images are declared.
def app_inventory(rebuild, regions=3):
    with tempfile.TemporaryDirectory() as tmp:
        work = pathlib.Path(tmp)
        floorplan = work / "floorplan.xdc"
        floorplan.touch()
        (work / "FindVivado.cmake").write_text("set(VIVADO_FOUND TRUE)\n")
        script = work / "app-inventory.cmake"
        script.write_text(f"""
set(CMAKE_MODULE_PATH "{work}")
include("{root}/cmake/FindCoyoteHW.cmake")
set(CYT_DIR "{root}")
set(CMAKE_BINARY_DIR "{work}")
set(N_CONFIG 1)
set(N_REGIONS {regions})
set(FPGA_ARCH versal)
set(FDEV_NAME v80)
set(BUILD_SHELL 0)
set(BUILD_APP 1)
set(EN_PR 1)
set(SHELL_PATH "{work}/shell")
set(FPLAN_PATH "{floorplan}")
set(IMPLEMENTATION_PHASE link)
set(APP_REBUILD_REGIONS "{rebuild}")
_validate_application_rebuild_regions()
gen_dep_lists()
file(WRITE "{work}/inventory.txt" "${{APP_REBUILD_REGIONS_TCL}}\n${{DEP_DCP_LIST_BGEN}}\n${{DEP_APP_LINK_EVIDENCE}}")
""")
        result = subprocess.run(["cmake", "-P", str(script)], cwd=work, text=True, capture_output=True)
        if result.returncode != 0:
            return None
        normalized, images, evidence = (work / "inventory.txt").read_text().split("\n")
        rel = lambda line: {pathlib.Path(p).relative_to(work).as_posix() for p in line.split(";") if p}
        return normalized, rel(images), rel(evidence)

normalized, images, evidence = app_inventory("2,0")
assert normalized == "0 2", normalized
assert {p for p in images if p.startswith("bitstreams/")} == {
    f"bitstreams/config_0/vfpga_c0_{r}.{ext}" for r in (0, 2) for ext in ("pdi", "ltx")
}, images
assert "reports/config_0/app_retained_regions_c0.json" in images, images
assert "reports/config_0/app_retained_regions_link_c0.json" in evidence, evidence
normalized, images, evidence = app_inventory("")
assert normalized == "" and "reports/config_0/app_retained_regions_c0.json" not in images, images
assert {f"bitstreams/config_0/vfpga_c0_{r}.pdi" for r in range(3)} <= images, images
for bad in ("3", "1,1", "-1", ";"):
    assert app_inventory(bad) is None, bad
print("PASS: one/three-region shell flows, app-only PR verification inventory, and exports; invalid inputs reject")
