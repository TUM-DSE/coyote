// tb_qlink_root_ring -- root as an R-deep ring: (round mod R, line) banks held
// until reuse, late arrivals dropped and counted, per-window erasure descriptor.
// Drives qlink_root directly (round / barrier / latches), NL=8, R=4, W=2.
`timescale 1ns/1ps
module tb_qlink_root_ring;
    import qlink_pkg::*;
    `include "tb_util.svh"

    localparam int NL = 8, R = 4, W = 2;

    logic        clk=0, rstn=0, clr=0, sched_en=0;
    logic [31:0] round=0;
    logic        lat_syn=0;  logic [9:0] lat_line=0;  logic [31:0] lat_round=0;
    logic [3:0]  lat_flags=0;  logic [63:0] lat_events=0;
    logic        barrier=0;  logic [31:0] exp_mask=32'hFF;
    logic [9:0]  frm_line=0;  logic [63:0] frm_frame;  logic frm_trunc;  logic [31:0] frm_round;
    logic [31:0] c_rounds, c_erased, c_complete, c_stale, c_flagged, c_late;
    logic        win_v;  logic [31:0] win_r0;  logic [W*NL-1:0] win_erased;

    qlink_root #(.NL(NL), .R(R), .W(W)) dut (.*);
    always #5 clk = ~clk;

    // deterministic generator: the events of line l in round r
    function automatic logic [63:0] evg(input int r, input int l);
        logic [PAYLOAD_BITS-1:0] p = pattern(32'(r*256 + l));
        return p[63:0];
    endfunction

    // missing lines per round (expected = all 8)
    logic [7:0] holes [6] = '{8'h04, 8'hA0, 8'h00, 8'h01, 8'h08, 8'h40};

    int           nwin = 0;
    logic [31:0]  wr0 [4];
    logic [W*NL-1:0] wer [4];
    always @(posedge clk) if (win_v) begin
        wr0[nwin] <= win_r0; wer[nwin] <= win_erased; nwin <= nwin + 1;
    end

    task automatic latch(input int r, input int l);
        lat_syn=1; lat_line=10'(l); lat_round=32'(r); lat_events=evg(r,l);
    endtask

    // one round: arrivals (minus holes), barrier, optional late latch
    task automatic do_round(input int r, input bit late_after, input int late_l,
                            input bit at_barrier, input int bar_l);
        @(negedge clk) round = 32'(r);
        @(negedge clk);
        for (int l=0; l<NL; l++) if (!holes[r][l]) begin latch(r,l); @(negedge clk); end
        lat_syn = 0;
        if (at_barrier) latch(r, bar_l);              // same cycle as the barrier
        barrier = 1; @(negedge clk); barrier = 0; lat_syn = 0;
        if (late_after) begin latch(r, late_l); @(negedge clk); lat_syn = 0; end
        @(negedge clk);
    endtask

    initial begin
        repeat(3) @(negedge clk); rstn=1; sched_en=1; @(negedge clk);

        do_round(0, 0,0, 0,0);
        do_round(1, 1,5, 0,0);              // missing line 5 shows up after the barrier
        check("late latch dropped (bank 1 line 5 stays clear)", dut.valid[1][5], 1'b0);
        do_round(2, 0,0, 0,0);
        do_round(3, 0,0, 0,0);
        do_round(4, 0,0, 1,3);              // missing line 3 shows up in the barrier cycle
        do_round(5, 0,0, 0,0);
        repeat (2) @(negedge clk);   // qlink_root registers its inputs: updates land a cycle later

        check_u32("late arrivals counted",  c_late,     32'd2);
        check_u32("barriers closed",        c_rounds,   32'd6);
        check_u32("erasures counted",       c_erased,   32'd6);
        check_u32("complete rounds",        c_complete, 32'd1);

        // W=2 windows: slice k = erasure bitmap of round win_r0+k
        check_u32("3 windows emitted", nwin, 32'd3);
        check_u32("win0 r0", wr0[0], 32'd0);  check_u32("win0 erasures", {16'd0, wer[0]}, 32'h0000_A004);
        check_u32("win1 r0", wr0[1], 32'd2);  check_u32("win1 erasures", {16'd0, wer[1]}, 32'h0000_0100);
        check_u32("win2 r0", wr0[2], 32'd4);  check_u32("win2 erasures", {16'd0, wer[2]}, 32'h0000_4008);

        // the ring holds the last R rounds (2..5) in bank round%R, == generator
        begin automatic bit ring_ok = 1;
            for (int r=2; r<=5; r++) begin
                if (dut.valid[r%R] !== ~holes[r]) ring_ok = 0;
                for (int l=0; l<NL; l++)
                    if (!holes[r][l] && dut.ev[r%R][l] !== evg(r,l)) ring_ok = 0;
            end
            check("ring == generator for rounds 2..5", ring_ok, 1'b1);
        end
        // bank 0 was reused by round 4: round 0's line 3 (present then) is gone
        check("reused bank cleared (bank 0 line 3)", dut.valid[0][3], 1'b0);

        // an on-time SYN in the very first cycle of a round is latched, not late
        @(negedge clk) begin round = 32'd6; latch(6, 0); end
        @(negedge clk) lat_syn = 0;
        @(negedge clk);
        check("first-cycle SYN latched",     dut.valid[6%R][0], 1'b1);
        check_u32("first-cycle SYN not late", c_late, 32'd2);
        barrier = 1; @(negedge clk); barrier = 0;

        // a non-consecutive round jump (6 -> 13) clears the bank it lands on
        // (13 mod 4 = bank 1, which held round 5)
        @(negedge clk) round = 32'd13;
        @(negedge clk) latch(13, 2);
        @(negedge clk) lat_syn = 0;
        @(negedge clk);
        check_u32("jump clears landing bank", {24'd0, dut.valid[13%R]}, 32'h04);

        tb_finish("tb_qlink_root_ring");
    end

    initial begin #100000 $display("  FAIL TIMEOUT tb_qlink_root_ring"); $finish; end
endmodule
