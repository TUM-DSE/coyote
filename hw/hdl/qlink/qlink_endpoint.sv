/**
 * QLink controller endpoint: frame register, fence, loop timing
 * (paper §5.2 "Controller nodes", §3.4 R4).
 *
 * FRAME REGISTER. One writer: the latched FRM, which overwrites it whole. It
 * commits only if its ROUND is newer (modular) than the round held, so a late
 * FRM can never roll the frame back. A truncated FRM commits like any other
 * (its tag is current, its content re-asserted) and is counted.
 *
 * FENCE. Once per round, at fence_tick, the sequencer would check that the
 * frame is recent enough for the gate it is about to issue:
 *     held_round >= round - s
 * A miss is counted with the round it happened in. fence_tick = 0 disables
 * the check (a node with no frame to hold, such as the root).
 *
 * LOOP TIME. From this node's SYN launch for round r (readout hand-off) to
 * the commit of a non-truncated FRM for round r (frame in the register), in
 * transmit-clock cycles: last, min, max, sum, count.
 *
 * Portable: plain logic ports, transmit clock.
 */

`timescale 1ns/1ps

module qlink_endpoint
    import qlink_round_pkg::*;
(
    input  logic        clk,
    input  logic        rstn,
    input  logic        clr,

    input  logic        sched_en,
    input  logic        running,
    input  logic        new_round,
    input  logic [31:0] round,
    input  logic [15:0] tick,
    input  logic [31:0] cyc,

    input  logic [15:0] fence_tick,
    input  logic [15:0] fence_s,

    // own SYN launch (first record of the burst)
    input  logic        syn_launch,

    // latched FRM
    input  logic        lat_frm,
    input  logic [31:0] frm_round,
    input  logic        frm_trunc,
    input  logic [63:0] frm_frames,
    input  logic [63:0] frm_outcomes,

    output logic [63:0] frame_reg,
    output logic [63:0] outcome_reg,
    output logic        held_v,
    output logic [31:0] held_round,

    output logic [31:0] c_commit, c_old, c_trunc,
    output logic [31:0] c_fence_ok, c_fence_miss, c_last_miss,
    output logic [31:0] c_loop_last, c_loop_min, c_loop_max, c_loop_sum, c_loop_cnt
);

    logic [31:0] ts     [4];
    logic [31:0] ts_rnd [4];
    logic [3:0]  ts_v;

    wire commit = lat_frm && (!held_v || round_gt(frm_round, held_round));
    wire [1:0]  ti   = frm_round[1:0];
    wire        timed = commit && !frm_trunc && ts_v[ti] && ts_rnd[ti] == frm_round;
    wire [31:0] loop = cyc - ts[ti];

    logic f_done;
    wire  fence_now = running && fence_tick != 0 && !f_done && !new_round &&
                      tick >= fence_tick;
    wire  fence_bad = !held_v || round_lt(held_round, round - {16'd0, fence_s});

    always_ff @(posedge clk) begin
        if (!rstn || !sched_en || new_round) f_done <= 1'b0;
        else if (fence_now)                  f_done <= 1'b1;
    end

    always_ff @(posedge clk) begin
        if (!rstn || clr || !sched_en) begin
            frame_reg   <= '0;
            outcome_reg <= '0;
            held_v      <= 1'b0;
            held_round  <= '0;
            ts_v        <= '0;
        end else begin
            if (syn_launch) begin
                ts[round[1:0]]     <= cyc;
                ts_rnd[round[1:0]] <= round;
                ts_v[round[1:0]]   <= 1'b1;
            end
            if (commit) begin
                frame_reg   <= frm_frames;
                outcome_reg <= frm_outcomes;
                held_v      <= 1'b1;
                held_round  <= frm_round;
            end
        end
    end

    always_ff @(posedge clk) begin
        if (!rstn || clr) begin
            c_commit <= '0; c_old <= '0; c_trunc <= '0;
            c_fence_ok <= '0; c_fence_miss <= '0; c_last_miss <= '0;
            c_loop_last <= '0; c_loop_min <= '1; c_loop_max <= '0;
            c_loop_sum <= '0; c_loop_cnt <= '0;
        end else begin
            if (commit) begin
                c_commit <= c_commit + 32'd1;
                if (frm_trunc) c_trunc <= c_trunc + 32'd1;
            end else if (lat_frm) begin
                c_old <= c_old + 32'd1;
            end
            if (timed) begin
                c_loop_last <= loop;
                c_loop_sum  <= c_loop_sum + loop;
                c_loop_cnt  <= c_loop_cnt + 32'd1;
                if (loop < c_loop_min) c_loop_min <= loop;
                if (loop > c_loop_max) c_loop_max <= loop;
            end
            if (fence_now) begin
                if (fence_bad) begin
                    c_fence_miss <= c_fence_miss + 32'd1;
                    c_last_miss  <= round;
                end else begin
                    c_fence_ok <= c_fence_ok + 32'd1;
                end
            end
        end
    end

endmodule
