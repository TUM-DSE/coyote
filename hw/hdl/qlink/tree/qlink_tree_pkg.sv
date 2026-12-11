/**
 * QLink tree-specific definitions (hw/hdl/qlink/tree/).
 *
 * Shared by the QLink examples with the portable cores in hw/hdl/qlink/
 * (added to the vFPGA project when EN_QLINK_GTY=1); a module enters a bitstream
 * only if that example's vfpga_top instantiates it.
 * Portable: plain logic / int, no Coyote types.
 */
package qlink_tree_pkg;
    import qlink_pkg::*;

    // On-wire 12-bit LVDS beats for a record of `bytes` content bytes,
    // rounded up to a whole beat (3 data pairs x 4-bit = 12 bits per beat).
    function automatic int lvds_beats(input int bytes);
        return (bytes*8 + 11) / 12;
    endfunction

    // A node's port counters as one bus (pc), 32 bits each, in this order:
    //   0 launch  1 late  2 latch  3 unsched  4 hdr_bad  5 row_miss  6 cal_stale
    //   7 dropped 8 phase_sw 9 start_rx 10 slip 11 skip 12 lock_err 13 resync
    //   14 phase_late   (qlink_port's c_* counters)
    localparam int N_PC = 15;
    // The root ring's counters (rc): 0 rounds 1 erased 2 complete 3 stale 4 flagged 5 late
    localparam int N_RC = 6;

    // Keep the first nb bytes of a 64-B record (>= 64: all). One compare per
    // byte, not a 512-bit variable shift.
    function automatic logic [511:0] byte_mask(input logic [15:0] nb);
        logic [511:0] m;
        for (int b = 0; b < 64; b++) m[b*8 +: 8] = (16'(b) < nb) ? 8'hFF : 8'h00;
        return m;
    endfunction

    // A 64-B record, byte 0 first: {FLAGS,TYPE}, SRC, DST, PHASE, ROUND,
    // PAYLOAD, CRC (left 0: the link adds it).
    function automatic logic [511:0] mk_rec(
        input logic [3:0] ty, input logic [3:0] fl, input logic [7:0] src,
        input logic [7:0] dst, input logic [7:0] ph, input logic [31:0] rnd,
        input logic [PAYLOAD_BITS-1:0] pl);
        return {32'd0, pl, rnd, ph, dst, src, fl, ty};
    endfunction

endpackage
