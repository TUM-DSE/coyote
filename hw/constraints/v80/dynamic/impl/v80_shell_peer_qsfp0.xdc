###
### V80 QSFP0 peer link (PEER_BACKEND=aurora_gtm, PEER_QSFP=0).
###
###   QSFP0 -> GTM_QUAD_X1Y7, bank 209
###   AR51  GTM_REFCLKP0_209   BANK 209      AR52  GTM_REFCLKN0_209
###
### Same cage, quad and reference clock as DCMAC index 0 (v80_shell_net_0.xdc);
### the two cannot be enabled together. The serial lanes follow the quad.
###

# The quad reference clock (322.265625 MHz, cr_peer_aurora_gtm.tcl). The block-design port
# frequency does not define a clock in the flat design; without this the GTM output clocks and
# the Aurora user-clock domain are untimed.
create_clock -period 3.103 -name peer_gt_refclk [get_ports gt0_refclk_p]
set_property PACKAGE_PIN AR51 [get_ports gt0_refclk_p]
set_property PACKAGE_PIN AR52 [get_ports gt0_refclk_n]
set_property LOC GTM_QUAD_X1Y7 [get_cells -hierarchical -filter {REF_NAME == GTME5_QUAD && NAME =~ *peer*}]
