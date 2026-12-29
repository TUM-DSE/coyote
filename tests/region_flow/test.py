"""Execute production Tcl with a recording Vivado boundary; no physical claims."""
import pathlib
import subprocess
import sys
import tempfile

root = pathlib.Path(sys.argv[1]).resolve()


def run_flow(
    template, regions=3, configs=1, arch="versal", nested=0, validate_layout=0,
    build_app=0, require_layout=0, require_pr_verify=0, extra_cfg="",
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
""")
        (work / "app_link_integrity.tcl").write_text("""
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

for template in ("dyn/flow_dyn_link_versal.tcl.in", "dyn/flow_dyn_finalize.tcl.in"):
    for overrides in ({"configs": 2}, {"regions": 0}, {"regions": 16}, {"nested": 1}):
        code, output = run_flow(template, **overrides)
        assert code != 0 and "CALL " not in output, output
code, output = run_flow("dyn/flow_dyn_finalize.tcl.in", arch="ultrascale_plus")
assert code != 0 and "CALL " not in output, output
def run_app_link(
    regions, arch="versal", configs=1, validate_layout=0,
    require_layout=0, require_pr_verify=0,
):
    with tempfile.TemporaryDirectory() as tmp:
        work = pathlib.Path(tmp)
        (work / "config_0").mkdir()
        (work / "shell/checkpoints").mkdir(parents=True)
        (work / "shell/checkpoints/shell_routed_locked.dcp").touch()
        (work / "shell/export.cmake").touch()
        (work / "base.tcl").write_text(f"""
array set cfg {{n_config {configs} n_reg {regions} fpga_arch {arch} fdev v80 fplan_path floorplan.xdc validate_region_layout {validate_layout} shell_path {{{work}/shell}} app_regions {{{' '.join(str(r) for r in range(regions))}}}}}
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
foreach cmd {{create_project add_file add_files set_property link_design write_checkpoint close_project open_checkpoint}} {{
    proc $cmd {{args}} {{puts "CALL [lindex [info level 0] 0] $args"}}
}}
""")
        (work / "app_link_integrity.tcl").write_text("""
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
print("PASS: one/three-region shell flows, app-only PR verification inventory, and exports; invalid inputs reject")
