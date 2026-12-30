###
### V80 QSFP3 peer link (PEER_BACKEND=aurora_gtm, PEER_QSFP=3).
###
###   QSFP3 -> GTM_QUAD_X0Y9, bank 111
###   AL17  GTM_REFCLKP0_111   BANK 111      AL16  GTM_REFCLKN0_111
###
### Same cage, quad and reference clock as DCMAC index 1 (v80_shell_net_1.xdc);
### the two cannot be enabled together. The serial lanes follow the quad.
###

# The quad reference clock (322.265625 MHz, cr_peer_aurora_gtm.tcl). The block-design port
# frequency does not define a clock in the flat design; without this the GTM output clocks and
# the Aurora user-clock domain are untimed.
create_clock -period 3.103 -name peer_gt_refclk [get_ports gt1_refclk_p]
set_property PACKAGE_PIN AL17 [get_ports gt1_refclk_p]
set_property PACKAGE_PIN AL16 [get_ports gt1_refclk_n]
set_property LOC GTM_QUAD_X0Y9 [get_cells -hierarchical -filter {REF_NAME == GTME5_QUAD && NAME =~ *peer*}]
