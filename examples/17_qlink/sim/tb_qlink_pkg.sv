// tb_qlink_pkg -- package accessors and LVDS beat math.
// Pure combinational package checks; no DUT, no clock.
`timescale 1ns/1ps
module tb_qlink_pkg;
    import qlink_pkg::*;
    import qlink_tree_pkg::*;
    `include "tb_util.svh"

    initial begin
        // row_fwd = bit 52
        check    ("row_fwd set",   qlink_pkg::row_fwd  (64'h0010_0000_0000_0000), 1'b1);
        check    ("row_fwd clear",  qlink_pkg::row_fwd (64'h0000_0000_0000_0000), 1'b0);
        // row_patch = bits 60:53 ; bits 53..60 all set == 255
        check_u32("row_patch=255", {24'd0, qlink_pkg::row_patch(64'h1FE0_0000_0000_0000)}, 32'd255);
        check_u32("row_patch=0",   {24'd0, qlink_pkg::row_patch(64'h0000_0000_0000_0000)}, 32'd0);

        // lvds_beats = ceil(bytes*8 / 12)
        check_u32("beats 18B",       lvds_beats(18), 32'd12);  // 144/12
        check_u32("beats 50B",       lvds_beats(50), 32'd34);  // ceil(400/12)
        check_u32("beats 14B",       lvds_beats(14), 32'd10);  // ceil(112/12)
        check_u32("beats 3B boundary", lvds_beats(3), 32'd2);  // 24/12 exact, no rounding

        // record format (spec 2026-11-29): truncated = byte 0 bit 7
        check_u32("FRM truncated byte 0 = 0x82", {24'd0, FLAG_TRUNC, TYPE_FRM}, 32'h82);
        check("CTL_ANN is its own CTL subtype",
              CTL_ANN != CTL_START && CTL_ANN != CTL_TICK_PROBE && CTL_ANN != CTL_TICK_ECHO, 1'b1);

        tb_finish("tb_qlink_pkg");
    end
endmodule
