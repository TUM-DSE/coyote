# CPM5 DMA soft shim next to the CPM (selected by EN_CPM_SHIM_PBLOCK=1).
#
# The QDMA's soft shim (about 20k LUT-class and 11k register primitives) and
# the static register slices it feeds have no placement constraint otherwise.
# In a densely floorplanned shell the placer can spread them over two clock
# regions; the shim's internal paths (up to five logic levels, fanout up to
# 146) then miss 333 MHz on routing delay alone. This keeps them in the
# clock-region row the CPM5 sits beside (X0Y2): all of X1Y2 and the western
# third of X2Y2. The Pblock is not exclusive; other static and shell logic
# may still use the free sites.
create_pblock pblock_cpm_dma_shim
resize_pblock [get_pblocks pblock_cpm_dma_shim] -add {SLICE_X48Y92:SLICE_X99Y187}
set_property IS_SOFT FALSE [get_pblocks pblock_cpm_dma_shim]
add_cells_to_pblock [get_pblocks pblock_cpm_dma_shim] [get_cells -quiet -hierarchical -filter {(NAME =~ inst_static/inst_int_static/versal_cips_0/inst/cpm_0/inst/* || NAME =~ inst_static/inst_qdma_reg_slice/*) && IS_PRIMITIVE == 1 && (PRIMITIVE_GROUP == CLB || PRIMITIVE_GROUP == REGISTER)}]
