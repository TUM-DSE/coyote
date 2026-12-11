// tb_qlink_hub_follow -- a FOLLOWER hub takes time and phase from the root.
//   a) it hears the root's START on the uplink although its RX walker sits on a
//      child lane before running (otherwise the hub never starts);
//   b) a relayed FRM never changes its phase, whatever its payload holds
//      (the announcement is a CTL record, not FRM payload);
//   c) a CTL_ANN from the root arms (next phase, r0), the hub re-announces it
//      to its children once per round (from the first running round), and
//      switches at r0;
//   d) a missed announcement: a report of a phase it is not in resyncs it
//      (switch two rounds on, c_resync);
//   e) an announcement that would land past the wrap is held to the next round.
`timescale 1ns/1ps
module tb_qlink_hub_follow;
    import qlink_pkg::*;
    `include "tb_util.svh"

    localparam int NCHILD=8, UPLINK=8, RC=480, CAL=2, FRM_TK=100;

    logic clk=0, rstn=0, clr=0;
    logic sched_en=0, master=0, start_req=0, cal_valid=1;
    logic [15:0] round_cycles=RC, cal_d=CAL, fault_syn_n=0, fault_frm_n=0;
    logic [7:0]  win=8'd4, prog_len=8'd3, start_lead=8'd4, ann_lead=8'd2;
    logic [7:0]  tx_ra, rx_ra, cf_ra;  logic [63:0] tx_rd=0, rx_rd=0, cf_rd=0;
    logic [NCHILD-1:0]        ch_valid = '0;
    logic [NCHILD-1:0][511:0] ch_data  = '0;
    logic [NCHILD-1:0][15:0]  ch_bytes = '0, ch_frm_bytes = '0;
    logic         pa_valid;  logic [511:0] pa_data;
    logic         tx_v, tx_idle;  logic [1:0] tx_rtype;  logic [9:0] tx_line;
    logic [4:0]   tx_lane;  logic [511:0] tx_data;  logic [15:0] tx_bytes;
    logic         ctl_v;  logic [511:0] ctl_data;  logic [15:0] ctl_bytes;
    logic [NCHILD-1:0] ch_ready = '1;  logic up_ready = 1'b1;   // links always free
    logic [31:0]  round;  logic [15:0] tick;  logic new_round, running, barrier;
    logic [qlink_tree_pkg::N_PC*32-1:0] pc;   // the hub's port counters
    logic [7:0]   cur_phase;
    wire  [31:0]  c_latch = pc[2*32 +: 32], c_unsched = pc[3*32 +: 32],
                  c_row_miss = pc[5*32 +: 32], c_start_rx = pc[9*32 +: 32];

    qlink_hub #(.NCHILD(NCHILD), .UPLINK_LANE(UPLINK)) dut (.*);
    always #1.28 clk = ~clk;

    logic [63:0] tram [256];
    always_ff @(posedge clk) begin
        tx_rd <= tram[tx_ra]; rx_rd <= tram[rx_ra]; cf_rd <= tram[cf_ra];
    end

    function automatic logic [511:0] ctl_ann(input logic [7:0] ph, input logic [31:0] r0);
        logic [511:0] x = '0;
        x[7:0] = {CTL_ANN, TYPE_CTL}; x[64 +: 8] = ph; x[72 +: 32] = r0;
        return x;
    endfunction

    function automatic logic [511:0] start_rec();     // r_start 10, launched round 3 tick 5
        logic [511:0] x = '0;
        x[7:0] = {CTL_START, TYPE_CTL};
        x[64 +: 32] = 32'd10; x[96 +: 32] = 32'd3; x[128 +: 16] = 16'd5;
        return x;
    endfunction
    // an on-time FRM (root -> child 0, round 11) whose payload holds the OLD
    // announcement bits "next phase 7 at r0=20" -- must not touch the phase
    function automatic logic [511:0] frm_rec();
        logic [511:0] x = '0;
        x[7:0] = {4'h0, TYPE_FRM}; x[23:16] = 8'd1; x[63:32] = 32'd11;
        x[64+128 +: 8] = 8'd7; x[64+136 +: 32] = 32'd20; x[64+168] = 1'b1;
        return x;
    endfunction

    // ---- the root, combinational off (round, tick)
    logic start_go = 0;
    always_comb begin
        pa_valid = 1'b0; pa_data = '0;
        if (start_go)                                         begin pa_valid = 1; pa_data = start_rec(); end
        else if (running && round == 11 && tick == FRM_TK + CAL) begin pa_valid = 1; pa_data = frm_rec(); end
        else if (running && round == 12 && tick == 300)       begin pa_valid = 1; pa_data = ctl_ann(8'd1, 32'd15); end
        else if (running && round == 18 && tick == 300)       begin pa_valid = 1; pa_data = ctl_ann(8'd2, 32'd18); end
    end

    // hub announcements to the children, per round
    int an_n [32];  logic [511:0] an_last [32];
    wire an_v = ctl_v && ctl_data[7:4] == CTL_ANN;
    always @(posedge clk) if (an_v && round < 32) begin
        an_n[round] <= an_n[round] + 1; an_last[round] <= ctl_data;
    end
    // the hub's START relay to the children
    int st_n = 0;  logic [511:0] st_rec;  logic [15:0] st_tick, st_bytes;  logic [31:0] st_round;
    always @(posedge clk) if (ctl_v && ctl_data[7:4] == CTL_START) begin
        st_n <= st_n + 1; st_rec <= ctl_data; st_tick <= tick; st_round <= round; st_bytes <= ctl_bytes;
    end

    initial begin
        for (int i=0;i<256;i++) tram[i]='0;
        for (int i=0;i<32;i++) an_n[i]=0;
        // table 0: one FRM latch row on the uplink (root -> child 0, line 8)
        tram[0]   = 64'(FRM_TK) | (64'(UPLINK)<<16) | (64'd1<<21) | (64'(RT_FRM)<<22)
                  | (64'd1<<32) | (64'd8<<42) | (64'd1<<52);
        tram[128] = 64'd0 | (64'd1<<16);                  // no barrier, 1 row
        tram[144] = 64'd0;                                // phase 0: table 0, forever
        tram[145] = 64'd0;                                // phase 1: table 0, forever
        tram[146] = 64'd0;                                // phase 2: table 0, forever

        repeat(4) @(posedge clk); rstn=1; sched_en=1;
        repeat(4) @(posedge clk);
        check_u32("walker waits on a child lane, not the uplink", {27'd0, dut.rx_lane}, 32'd0);

        // ---- a) START
        @(negedge clk) start_go = 1;  @(negedge clk) start_go = 0;
        repeat(4) @(posedge clk);
        check_u32("follower hub accepted the root's START", c_start_rx, 32'd1);
        check_u32("hub relays START once to the children", st_n, 32'd1);
        check_u32("relayed START: r_start 10", st_rec[64 +: 32], 32'd10);
        check_u32("relayed START: the hub's own launch round/tick",
                  {st_rec[96 +: 32] ^ st_round} | {16'd0, st_rec[128 +: 16] ^ st_tick}, 32'd0);
        check_u32("relayed START is a full 64-B record", {16'd0, st_bytes}, 32'd64);

        // ---- b) round 11: the relayed FRM
        wait (round == 32'd12);
        check_u32("relayed FRM latched", c_latch, 32'd1);
        check    ("relayed FRM leaves no pending phase", dut.pend_v, 1'b0);
        check_u32("relayed FRM causes no resync", dut.port.c_resync, 32'd0);
        check_u32("still phase 0", {24'd0, dut.cur_phase}, 32'd0);

        // ---- c) round 12 tick 300, in the gap: root announces phase 1 at r0=15
        wait (round == 32'd12 && tick == 16'd302);
        check    ("CTL_ANN arms a pending phase", dut.pend_v, 1'b1);
        check_u32("pending phase 1", {24'd0, dut.pend_phase}, 32'd1);
        check_u32("pending r0 15",   dut.pend_r0, 32'd15);

        wait (round == 32'd16);
        repeat(2) @(posedge clk);
        check_u32("switched to phase 1 at r0", {24'd0, dut.cur_phase}, 32'd1);
        check_u32("phase 1 started at 15", dut.phase_start, 32'd15);
        check    ("one announcement per round to the children, from the first running round",
                  an_n[10]==1 && an_n[11]==1 && an_n[12]==1 && an_n[13]==1 && an_n[14]==1 && an_n[15]==1, 1'b1);
        check_u32("round 11 reports phase 0 from 10",
                  32'(an_last[11][64 +: 8]) << 16 | 32'(an_last[11][72 +: 32]), 32'h0000A);
        check_u32("round 13 relays (phase 1, r0 15)",
                  32'(an_last[13][64 +: 8]) << 16 | 32'(an_last[13][72 +: 32]), 32'h1000F);
        check_u32("announcement is a CTL_ANN record",
                  {24'd0, an_last[13][7:0]}, {24'd0, CTL_ANN, TYPE_CTL});
        check_u32("round 15 reports phase 1 from 15",
                  32'(an_last[15][64 +: 8]) << 16 | 32'(an_last[15][72 +: 32]), 32'h1000F);


        // ---- d) round 18: a report "phase 2 since 18" it never heard announced
        wait (round == 32'd19);
        check_u32("missed announcement -> resync", dut.port.c_resync, 32'd1);
        check_u32("resync arms phase 2 at round 20",
                  32'(dut.pend_phase) << 16 | 32'(dut.pend_r0), 32'h20014);
        wait (round == 32'd21);
        check_u32("resynced into phase 2 at 20",
                  32'(dut.cur_phase) << 16 | 32'(dut.phase_start), 32'h20014);

        // ---- e) round 22: no free wire until tick 453. ctl_ok alone would
        //      still send there (453+24 < 480), but the copy would land past the
        //      last tick that leaves the receiver its margin (480-2-17-8 = 453)
        wait (round == 32'd22);
        force dut.ctl_ok = 1'b0;
        wait (round == 32'd22 && tick == 16'd453);
        release dut.ctl_ok;
        wait (round == 32'd24);
        check_u32("late in the round: no announcement", an_n[22], 32'd0);
        check_u32("held to the next round",            an_n[23], 32'd1);

        tb_finish("tb_qlink_hub_follow");
    end
    initial begin #200000 $display("  FAIL TIMEOUT tb_qlink_hub_follow"); $finish; end
endmodule
