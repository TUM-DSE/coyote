/**
 * QLink shared definitions: record format, timetable rows, phase program.
 *
 * Follows the paper (QLink.pdf §5.5, App. B.8/B.9). Portable: no Coyote types.
 *
 * RECORD (64 B on the wire)
 *   byte 0     {FLAGS[3:0], TYPE[3:0]}   TYPE in the low nibble
 *   byte 1     SRC                        audit, never routed on
 *   byte 2     DST                        audit, never routed on
 *   byte 3     PHASE                      program phase in force for ROUND
 *   bytes 4-7  ROUND                      32-bit, modular compare
 *   bytes 8-59 PAYLOAD (416 bits)         per type, below
 *   bytes 60-63 CRC-32
 *
 * PAYLOAD bit 0 is byte 8 bit 0.
 *   SYN: [63:0] detection events, [351:64] 18 x 16-bit soft values,
 *        [359:352] partial parity, [367:360] {seq[3:0], count[3:0]}
 *   FRM: [63:0] logical frames (2 b/patch), [127:64] outcomes
 *   CTL START: [31:0] r_start, [63:32] launch round, [79:64] launch tick
 *   CTL ANN:   [7:0] phase, [39:8] r0 (5 B: on LVDS the CTL is 8 head + 5 +
 *              4 CRC = 17 B). Sent once per round in a gap. r0 after the
 *              receiver's round = the next phase; otherwise a report of the
 *              phase in force since r0 (resyncs a node that missed one).
 *   CTL TICK echo: [31:0] the echoing side's turnaround in its tx cycles
 *
 * TIMETABLE ROW (64 bits; App. B.8 Table 9)
 *   [15:0] tick  [20:16] lane  [21] dir (0 launch, 1 latch)
 *   [23:22] type (0 SYN, 1 FRM, 2 CTL gap, 3 reserved)
 *   [31:24] src  [39:32] dst   [41:40] burst-1  [51:42] line
 *   [52] fwd     [60:53] patch [63:61] reserved
 *
 * TABLE RAM (host-written over AXI-Lite while scheduling is off)
 *   0..127    rows: table t, row i at t*32 + i (rows sorted by tick)
 *   128..131  table header t: [15:0] barrier tick, [23:16] n_rows,
 *             [63:32] expected-line mask (lines a barrier counts against)
 *   144..159  phase program p: [1:0] table, [63:32] rounds (0 = forever)
 */

package qlink_pkg;

    localparam int PAYLOAD_BITS = 416;

    // Record types (header TYPE nibble). FUS is reserved: the paper leaves
    // decoder-to-decoder traffic to the decoder layer.
    localparam logic [3:0] TYPE_SYN = 4'h1;
    localparam logic [3:0] TYPE_FRM = 4'h2;
    localparam logic [3:0] TYPE_FUS = 4'h3;
    localparam logic [3:0] TYPE_CTL = 4'h4;

    // Flags, per type. SYN: erasure, soft-present, last-of-burst.
    // FRM: truncated (decoder missed its deadline; frame re-asserted), byte 0 bit 7.
    localparam logic [3:0] FLAG_ERASURE = 4'b0001;
    localparam logic [3:0] FLAG_TRUNC   = 4'b1000;
    localparam logic [3:0] FLAG_SOFT    = 4'b0010;
    localparam logic [3:0] FLAG_LAST    = 4'b0100;

    // CTL subtypes, carried in FLAGS.
    localparam logic [3:0] CTL_TICK_PROBE = 4'b0001;
    localparam logic [3:0] CTL_ANN        = 4'b0010;
    localparam logic [3:0] CTL_TICK_ECHO  = 4'b0011;
    localparam logic [3:0] CTL_START      = 4'b0100;

    // Row type codes.
    localparam logic [1:0] RT_SYN = 2'd0;
    localparam logic [1:0] RT_FRM = 2'd1;
    localparam logic [1:0] RT_CTL = 2'd2;

    // Table RAM geometry.
    localparam int N_TBL     = 4;
    localparam int TBL_ROWS  = 32;
    localparam int HDR_BASE  = 128;
    localparam int PROG_BASE = 144;
    localparam int PROG_MAX  = 16;

    localparam logic [7:0] PHASE_NONE = 8'hFF;   // "stop" / "no phase yet"

    // ---- row field access
    function automatic logic [15:0] row_tick (input logic [63:0] r); return r[15:0];  endfunction
    function automatic logic [4:0]  row_lane (input logic [63:0] r); return r[20:16]; endfunction
    function automatic logic        row_rx   (input logic [63:0] r); return r[21];    endfunction
    function automatic logic [1:0]  row_type (input logic [63:0] r); return r[23:22]; endfunction
    function automatic logic [7:0]  row_src  (input logic [63:0] r); return r[31:24]; endfunction
    function automatic logic [7:0]  row_dst  (input logic [63:0] r); return r[39:32]; endfunction
    function automatic logic [1:0]  row_burst(input logic [63:0] r); return r[41:40]; endfunction
    function automatic logic [9:0]  row_line (input logic [63:0] r); return r[51:42]; endfunction
    function automatic logic        row_fwd  (input logic [63:0] r); return r[52];    endfunction
    function automatic logic [7:0]  row_patch(input logic [63:0] r); return r[60:53]; endfunction

    // Deterministic synthetic syndrome: both ends compute it from (round,
    // seq), so the root can check content with no side channel.
    function automatic logic [PAYLOAD_BITS-1:0] pattern(input logic [31:0] r);
        logic [PAYLOAD_BITS+31:0] p;
        for (int k = 0; k <= (PAYLOAD_BITS/32); k++)
            p[k*32 +: 32] = r ^ (32'h9E3779B9 * (k + 1));
        return p[PAYLOAD_BITS-1:0];
    endfunction

    function automatic logic [PAYLOAD_BITS-1:0] syn_payload(
        input logic [31:0] r, input logic [3:0] seq, input logic [3:0] count
    );
        logic [PAYLOAD_BITS-1:0] p;
        p = pattern(r ^ {seq, 28'd0});
        p[367:360] = {seq, count};
        return p;
    endfunction

    // CTL payloads (decoded in qlink_port): START and CTL_ANN.
    function automatic logic [PAYLOAD_BITS-1:0] start_pl(
        input logic [31:0] r_start, input logic [31:0] lround, input logic [15:0] ltick);
        return {336'd0, ltick, lround, r_start};
    endfunction
    function automatic logic [PAYLOAD_BITS-1:0] ann_pl(input logic [7:0] ph, input logic [31:0] r0);
        return {376'd0, r0, ph};
    endfunction

    function automatic logic [3:0] syn_seq(input logic [PAYLOAD_BITS-1:0] p);
        return p[367:364];
    endfunction

endpackage
