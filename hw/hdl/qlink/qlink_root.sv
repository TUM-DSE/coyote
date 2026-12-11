/**
 * QLink root aggregator: slot registers, barrier, Pauli frame unit stub
 * (paper §5.2 "The root aggregator", App. B.1).
 *
 * RING. A latched SYN lands in bank (round mod R), line = its row's line +
 * burst seq, if its ROUND is the round now running; any other round sets
 * nothing and counts as stale. A SYN flagged erasure sets nothing either.
 * A bank is cleared when the round that maps to it begins, so each round's
 * arrivals stay readable for R rounds (the decoder's window). Only the
 * detection events (payload[63:0]) are kept. R=2 is the original round[0]
 * banking.
 *
 * BARRIER. A timer, not a count: at the table's barrier tick the round closes
 * with whatever arrived. erased = expected & ~valid; the difference is the
 * erasure mask. The barrier never waits for a straggler: a SYN for the round
 * that lands in or after its barrier cycle is dropped and counted late.
 *
 * WINDOW. Every W barriers the last W rounds' erasure bitmaps are emitted as a
 * descriptor {win_r0, win_erased}, slice k = round win_r0+k (minimal stub,
 * aligned to the first barrier; to be reconciled with the compiler's window
 * list). Needs W <= R so the window's banks are still held.
 *
 * CONTRACT. No barrier in a round's first cycle (the bank is cleared on that
 * edge). qlink_port guarantees it: barrier_tick > 0, and a START reload holds
 * running low. The window history counts barriers, not round numbers, so it
 * assumes consecutive rounds -- true at the root, which is the master and
 * never reloads time.
 *
 * PAULI FRAME UNIT (stub). Each expected line keeps a 64-bit frame folded
 * from its detection events: frame ^= events when the line arrived. A line
 * erased at the barrier keeps its previous frame and its next FRM goes out
 * flagged truncated, re-asserting the old state. FRM content is cumulative,
 * so a lost FRM is healed by the next. The FRM ROUND is the last round whose
 * barrier closed. No outcomes are produced (no decoder), so outcomes stay 0.
 *
 * Portable: plain logic ports, transmit clock.
 */

`timescale 1ns/1ps

module qlink_root
    import qlink_pkg::*;
#(
    parameter int NL = 8,         // slot lines
    parameter int R  = 2,         // ring depth in rounds (power of 2)
    parameter int W  = 1          // rounds per window descriptor (W <= R)
) (
    input  logic          clk,
    input  logic          rstn,
    input  logic          clr,

    input  logic          sched_en,
    input  logic [31:0]   round,

    // latched SYN (from qlink_port, same cycle as the arrival)
    input  logic          lat_syn,
    input  logic [9:0]    lat_line,
    input  logic [31:0]   lat_round,
    input  logic [3:0]    lat_flags,
    input  logic [63:0]   lat_events,

    input  logic          barrier,
    input  logic [31:0]   exp_mask,

    // FRM content for a launch row's line
    input  logic [9:0]    frm_line,
    output logic [63:0]   frm_frame,
    output logic          frm_trunc,
    output logic [31:0]   frm_round,

    output logic [31:0]   c_rounds,     // barriers closed
    output logic [31:0]   c_erased,     // expected lines missing at a barrier
    output logic [31:0]   c_complete,   // rounds complete by counting
    output logic [31:0]   c_stale,      // SYN for a round other than the current one
    output logic [31:0]   c_flagged,    // SYN that arrived flagged erasure
    output logic [31:0]   c_late,       // SYN for the round at/after its barrier (dropped)

    // window descriptor: pulse every W barriers
    output logic          win_v,
    output logic [31:0]   win_r0,       // first round of the window
    output logic [W*NL-1:0] win_erased  // slice k = erasure bitmap of round win_r0+k
);
    localparam int RB = $clog2(R);
    localparam int WN = W * NL;
    if (R < 2 || (R & (R - 1)) != 0) $error("qlink_root: R must be a power of 2, >= 2");
    if (W < 1 || W > R)              $error("qlink_root: need 1 <= W <= R");


    logic [NL-1:0]        valid [R];
    logic [63:0]          ev    [R][NL];
    logic [63:0]          frame [NL];
    logic [NL-1:0]        trunc;

    // Inputs registered once: every ring update (take, bank clear, barrier)
    // happens one cycle after the port's decision, all by the same cycle, so
    // relative order is unchanged and the port's arrival/latch cone stays off
    // the ring's write paths. FRM content (frm_*) reflects a barrier from the
    // second cycle after it.
    logic          syn_d, bar_d;
    logic [9:0]    line_d;
    logic [3:0]    flags_d;
    logic [31:0]   lround_d, round_d, exp_d;
    logic [63:0]   events_d;
    always_ff @(posedge clk) begin
        syn_d <= rstn && lat_syn;  bar_d   <= rstn && barrier;
        line_d <= lat_line;        flags_d <= lat_flags;   lround_d <= lat_round;
        events_d <= lat_events;    round_d <= round;       exp_d    <= exp_mask;
    end

    wire [RB-1:0]         b       = round_d[RB-1:0];
    wire [NL-1:0]         exp     = exp_d[NL-1:0];
    wire [NL-1:0]         erased  = exp & ~valid[b];

    function automatic logic [31:0] popcount(input logic [NL-1:0] v);
        logic [31:0] n = 0;
        for (int i = 0; i < NL; i++) n += v[i];
        return n;
    endfunction

    wire fl_ok = frm_line < 10'(NL);
    assign frm_frame = fl_ok ? frame[frm_line[$clog2(NL)-1:0]] : '0;
    assign frm_trunc = fl_ok ? trunc[frm_line[$clog2(NL)-1:0]] : 1'b1;

    // Round-change detect (the bank of the new round is cleared) and the
    // per-round closed flag (set by the barrier, so late SYNs are dropped).
    logic [31:0]          round_q;
    logic                 closed;
    wire                  rnew    = round_d != round_q;
    wire                  syn_cur = syn_d && lround_d == round_d && !(flags_d & FLAG_ERASURE);
    wire                  open    = !closed || rnew;   // rnew: last round's closed is stale
    wire                  late    = syn_cur && (!open || bar_d);
    wire                  take    = syn_cur && open && !bar_d && line_d < 10'(NL);

    // erasure history: newest round enters the top slice
    logic [WN-1:0]        er_hist;
    wire  [WN-1:0]        er_next = (er_hist >> NL) | (WN'(erased) << ((W - 1) * NL));
    logic [$clog2(W+1)-1:0] wcnt;

    // The descriptor reuses registers that already hold it: er_hist is the
    // window after its last barrier, frm_round is that barrier's round.
    assign win_erased = er_hist;
    assign win_r0     = frm_round - 32'(W - 1);

    always_ff @(posedge clk) begin
        if (!rstn || clr || !sched_en) begin
            for (int r = 0; r < R; r++) valid[r] <= '0;
            trunc     <= '1;
            frm_round <= '0;
            round_q   <= round_d;
            closed    <= 1'b0;
            er_hist   <= '0;
            wcnt      <= '0;
            win_v     <= 1'b0;
            for (int l = 0; l < NL; l++) begin
                frame[l] <= '0;
                for (int r = 0; r < R; r++) ev[r][l] <= '0;
            end
        end else begin
            win_v <= 1'b0;
            if (rnew) begin
                round_q  <= round_d;
                closed   <= 1'b0;
                valid[b] <= '0;
            end
            if (take) begin
                valid[b][line_d[$clog2(NL)-1:0]] <= 1'b1;
                ev[b][line_d[$clog2(NL)-1:0]]    <= events_d;
            end
            if (bar_d) begin
                for (int l = 0; l < NL; l++) if (exp[l]) begin
                    if (valid[b][l]) begin
                        frame[l] <= frame[l] ^ ev[b][l];
                        trunc[l] <= 1'b0;
                    end else begin
                        trunc[l] <= 1'b1;
                    end
                end
                closed    <= 1'b1;
                frm_round <= round_d;
                er_hist   <= er_next;
                if (wcnt == W - 1) begin
                    wcnt       <= '0;
                    win_v      <= 1'b1;
                end else begin
                    wcnt <= wcnt + 1'b1;
                end
            end
        end
    end

    always_ff @(posedge clk) begin
        if (!rstn || clr) begin
            c_rounds <= '0; c_erased <= '0; c_complete <= '0;
            c_stale  <= '0; c_flagged <= '0; c_late <= '0;
        end else begin
            if (bar_d) begin
                c_rounds <= c_rounds + 32'd1;
                c_erased <= c_erased + popcount(erased);
                if (erased == '0) c_complete <= c_complete + 32'd1;
            end
            if (syn_d) begin
                if (lround_d != round_d)          c_stale   <= c_stale + 32'd1;
                else if (flags_d & FLAG_ERASURE)  c_flagged <= c_flagged + 32'd1;
            end
            if (late) c_late <= c_late + 32'd1;
        end
    end

endmodule
