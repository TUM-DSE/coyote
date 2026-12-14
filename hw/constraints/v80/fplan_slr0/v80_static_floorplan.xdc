# SLR0-only application shell envelope for the V80 mesh floorplans.
#
# This XDC is intentionally separate from fplan/v80_static_floorplan.xdc so
# existing builds keep their historical placement. It is selected only with
# V80_STATIC_FLOORPLAN_STRATEGY=slr0-only and must be applied to the integrated
# static+shell+application design before placement.

create_pblock pblock_inst_shell
add_cells_to_pblock [get_pblocks pblock_inst_shell] \
    [get_cells -quiet [list inst_shell]]

# Keep the fabric shell in SLR0. Use site ranges rather than full clock-region
# ranges: the latter also claim the X0 clock/interconnect spine used by CPM5 and
# PS9. V80 SLR0 fabric spans slice rows 0..331.
resize_pblock [get_pblocks pblock_inst_shell] -add \
    {SLICE_X0Y0:SLICE_X391Y331}
resize_pblock [get_pblocks pblock_inst_shell] -add [get_sites -quiet -filter {
    SITE_TYPE =~ RAMB18* && (CLOCK_REGION =~ *Y0 || CLOCK_REGION =~ *Y1 ||
    CLOCK_REGION =~ *Y2 || CLOCK_REGION =~ *Y3 || CLOCK_REGION =~ *Y4)
}]
resize_pblock [get_pblocks pblock_inst_shell] -add [get_sites -quiet -filter {
    SITE_TYPE =~ RAMB36* && (CLOCK_REGION =~ *Y0 || CLOCK_REGION =~ *Y1 ||
    CLOCK_REGION =~ *Y2 || CLOCK_REGION =~ *Y3 || CLOCK_REGION =~ *Y4)
}]
resize_pblock [get_pblocks pblock_inst_shell] -add [get_sites -quiet -filter {
    SITE_TYPE =~ DSP58* && (CLOCK_REGION =~ *Y0 || CLOCK_REGION =~ *Y1 ||
    CLOCK_REGION =~ *Y2 || CLOCK_REGION =~ *Y3 || CLOCK_REGION =~ *Y4)
}]
resize_pblock [get_pblocks pblock_inst_shell] -add [get_sites -quiet -filter {
    SITE_TYPE =~ DSP* && (CLOCK_REGION =~ *Y0 || CLOCK_REGION =~ *Y1 ||
    CLOCK_REGION =~ *Y2 || CLOCK_REGION =~ *Y3 || CLOCK_REGION =~ *Y4)
}]
resize_pblock [get_pblocks pblock_inst_shell] -add [get_sites -quiet -filter {
    SITE_TYPE =~ URAM288* && (CLOCK_REGION =~ *Y0 || CLOCK_REGION =~ *Y1 ||
    CLOCK_REGION =~ *Y2 || CLOCK_REGION =~ *Y3 || CLOCK_REGION =~ *Y4)
}]
set_property SNAPPING_MODE ON [get_pblocks pblock_inst_shell]
set_property IS_SOFT FALSE [get_pblocks pblock_inst_shell]

# Preserve the existing static placement guards for the host AXI stage and
# QDMA metadata cells; they are independent of the shell's SLR envelope.
create_pblock pblock_static_axi_first_stage
add_cells_to_pblock [get_pblocks pblock_static_axi_first_stage] \
    [get_cells -quiet -hierarchical -filter \
        {IS_PRIMITIVE && NAME =~ "inst_static/inst_cnvrt_static/inst_s0_axi_main/genblk1[0].inst_reg/*"}]
resize_pblock [get_pblocks pblock_static_axi_first_stage] -add \
    {CLOCKREGION_X2Y2:CLOCKREGION_X3Y3}
set_property IS_SOFT FALSE [get_pblocks pblock_static_axi_first_stage]

create_pblock pblock_qdma_h2c_critical_metadata
add_cells_to_pblock [get_pblocks pblock_qdma_h2c_critical_metadata] \
    [get_cells -quiet -hierarchical -filter {
        IS_PRIMITIVE && (
            NAME =~ "inst_static/inst_int_static/versal_cips_0/inst/cpm_0/inst/qdma_1_wrapper_i/AXIST.u_demux/mdma_axis_h2c_tl_slv/ch_sink_fifo[0].u_ch_fifo/sram_radr_reg*" ||
            NAME =~ "inst_static/inst_int_static/versal_cips_0/inst/cpm_0/inst/qdma_1_wrapper_i/AXIST.u_demux/u_h2c_axis_desegmenter/u_eop_info_fifo/RAM_INST[0].u_ram/sram_reg[5]*"
        )
    }]
resize_pblock [get_pblocks pblock_qdma_h2c_critical_metadata] -add \
    {SLICE_X68Y238:SLICE_X80Y260}
set_property IS_SOFT FALSE [get_pblocks pblock_qdma_h2c_critical_metadata]
