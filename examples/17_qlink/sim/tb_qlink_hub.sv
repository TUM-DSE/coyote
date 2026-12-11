// tb_qlink_hub -- hub, both directions, one round under test (round 6).
//   UP:   8 staggered children latched and relaunched up one uplink, contiguous
//         and in child order; a silent child (3) becomes an idle slot.
//   DOWN: the root's 8 per-child FRMs latched off the uplink and relaunched on
//         child lane i (line 8+i) with that child's FRM length; a missing FRM
//         (child 5) becomes an idle slot on child 5 only.
//   The port's own counters must agree: 14 latched, 2 missed, 0 unscheduled.
//   Round 6 also: a parent CTL lands in the very cycle child 0's SYN does --
//   the single arrival input must not lose the SYN (the CTL waits a cycle).
//   Round 8: child 2's link is held busy across its FRM launch tick -- the hub
//   waits for it (launch when free, counted late), never launches into it.
`timescale 1ns/1ps
module tb_qlink_hub;
    import qlink_pkg::*;
    import qlink_round_pkg::*;
    `include "tb_util.svh"

    localparam int NCHILD=8, UPLINK=8, T_REC=17, RC=480, WIN=4, CAL=2, FRMB=14;
    localparam int SIL_UP=3, SIL_DN=5;        // silent child up, missing FRM down

    logic clk=0, rstn=0, clr=0;
    logic sched_en=0, master=1, start_req=0, cal_valid=1;
    logic [15:0] round_cycles=RC, cal_d=CAL, fault_syn_n=0, fault_frm_n=0;
    logic [7:0]  win=WIN, prog_len=1, start_lead=4, ann_lead=2;
    logic [7:0]  tx_ra, rx_ra, cf_ra;  logic [63:0] tx_rd=0, rx_rd=0, cf_rd=0;
    logic [NCHILD-1:0]        ch_valid;
    logic [NCHILD-1:0][511:0] ch_data;
    logic [NCHILD-1:0][15:0]  ch_bytes, ch_frm_bytes;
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

    // single-registered table RAM (data one cycle after the registered *_ra)
    logic [63:0] tram [256];
    always_ff @(posedge clk) begin
        tx_rd <= tram[tx_ra]; rx_rd <= tram[rx_ra]; cf_rd <= tram[cf_ra];
    end

    function automatic logic [63:0] trow(input int tk, input bit rx, input int rt,
            input int s, input int d, input int ln, input int lane, input bit fw);
        return 64'(tk) | (64'(lane)<<16) | (64'(rx)<<21) | (64'(rt)<<22)
             | (64'(s)<<24) | (64'(d)<<32) | (64'(ln)<<42) | (64'(fw)<<52);
    endfunction

    // 64-B record: {crc, payload, round, phase, dst, src, flags|type}
    function automatic logic [511:0] rec(input logic [3:0] ty, input int s, input int d,
            input logic [31:0] r, input logic [PAYLOAD_BITS-1:0] pl, input int tag);
        logic [511:0] x = '0;
        x[7:0] = {4'h0, ty}; x[15:8] = 8'(s); x[23:16] = 8'(d); x[31:24] = 8'd0;
        x[63:32] = r; x[64 +: PAYLOAD_BITS] = pl; x[511:480] = 32'hC0DE_0000 | 32'(tag);
        return x;
    endfunction
    function automatic logic [511:0] syn(input int i, input logic [31:0] r);   // child i -> hub
        return rec(TYPE_SYN, i+1, 0, r, syn_payload(r, 4'd0, 4'd0), i);
    endfunction
    function automatic logic [511:0] frm(input int i, input logic [31:0] r);   // root -> child i
        return rec(TYPE_FRM, 0, i+1, r, pattern(r ^ 32'(i << 20)), 16 + i);
    endfunction

    // ---- stimulus: children (up) and the root (down), combinational off tick
    localparam int UP_LAT = 16, UP_TX = 160, DN_LAT = 300, DN_TX = 310;
    genvar gi;
    generate for (gi=0; gi<NCHILD; gi++) begin : child
        assign ch_valid[gi]     = running && gi != SIL_UP && tick == 16'(UP_LAT + gi*T_REC + CAL);
        assign ch_data[gi]      = syn(gi, round);
        assign ch_bytes[gi]     = 16'd64;
        assign ch_frm_bytes[gi] = 16'(FRMB + gi);   // distinct per child
    end endgenerate
    always_comb begin
        pa_valid = 1'b0; pa_data = '0;
        for (int i=0; i<NCHILD; i++)
            if (running && i != SIL_DN && tick == 16'(DN_LAT + i*T_REC + CAL)) begin
                pa_valid = 1'b1; pa_data = frm(i, round);
            end
        if (running && round == 32'd6 && tick == 16'(UP_LAT + CAL)) begin   // = child 0's arrival
            pa_valid = 1'b1; pa_data = '0; pa_data[7:0] = {CTL_ANN, TYPE_CTL};
        end
    end

    // ---- capture round 6
    logic [511:0] up_at [NCHILD], dn_at [NCHILD];
    logic         up_v_at[NCHILD], up_idle_at[NCHILD], dn_v_at[NCHILD], dn_idle_at[NCHILD];
    logic [9:0]   up_order[NCHILD], dn_line_at[NCHILD];
    logic [15:0]  dn_bytes_at[NCHILD];
    int           n_up, dn_cnt[NCHILD], n_other, n_up_not64;
    logic [31:0]  lat5, lat6, miss5, miss6, uns5, uns6;

    int dn2_tick = -1;  logic [31:0] late7;
    always @(posedge clk) if (round == 32'd8 && tx_v && tx_lane == 5'd2) dn2_tick <= tick;
    always @(posedge clk) begin
        if (round == 32'd6 && (tx_v || tx_idle)) begin
            if (tx_lane == 5'(UPLINK)) begin
                up_at[tx_line] <= tx_data; up_v_at[tx_line] <= tx_v; up_idle_at[tx_line] <= tx_idle;
                up_order[n_up] <= tx_line; n_up <= n_up + 1;
                if (tx_bytes !== 16'd64) n_up_not64 <= n_up_not64 + 1;
            end else if (tx_lane < NCHILD) begin
                dn_at[tx_lane] <= tx_data; dn_v_at[tx_lane] <= tx_v; dn_idle_at[tx_lane] <= tx_idle;
                dn_line_at[tx_lane] <= tx_line; dn_bytes_at[tx_lane] <= tx_bytes;
                dn_cnt[tx_lane] <= dn_cnt[tx_lane] + 1;
            end else n_other <= n_other + 1;
        end
        if (new_round) begin
            if (round == 32'd5) begin lat5 <= c_latch; miss5 <= c_row_miss; uns5 <= c_unsched; end
            if (round == 32'd6) begin lat6 <= c_latch; miss6 <= c_row_miss; uns6 <= c_unsched; end
        end
    end

    initial begin
        int n;
        for (int i=0;i<256;i++) tram[i]='0;
        for (int i=0;i<NCHILD;i++) begin up_v_at[i]=0; up_idle_at[i]=0; dn_v_at[i]=0; dn_idle_at[i]=0; dn_cnt[i]=0; end
        n_up=0; n_other=0; n_up_not64=0;

        // table 0, 32 rows sorted by tick
        n = 0;
        for (int i=0;i<NCHILD;i++) tram[n++] = trow(UP_LAT + i*T_REC, 1, RT_SYN, i+1, 0, i,   i,      1); // up latch
        for (int k=0;k<NCHILD;k++) tram[n++] = trow(UP_TX  + k*T_REC, 0, RT_SYN, 0,   0, k,   UPLINK, 0); // up relaunch
        for (int i=0;i<NCHILD;i++) begin
            tram[n++] = trow(DN_LAT + i*T_REC, 1, RT_FRM, 0, i+1, 8+i, UPLINK, 1);                         // root FRM in
            tram[n++] = trow(DN_TX  + i*T_REC, 0, RT_FRM, 0, i+1, 8+i, i,      0);                         // FRM to child i
        end
        tram[128] = 64'(460) | (64'(n)<<16) | (64'(32'hFF)<<32);   // hdr: barrier, 32 rows, exp lines 0..7
        tram[144] = 64'(0) | (64'(12)<<32);                         // prog: table 0, 12 rounds

        repeat(4) @(posedge clk); rstn=1; sched_en=1;
        repeat(2) @(posedge clk); start_req=1; @(posedge clk); start_req=0;
        wait (round == 32'd7);

        // ---- up
        check_u32("up: 8 relaunches", n_up, 32'd8);
        begin automatic bit ok = 1;
            for (int k=0;k<NCHILD;k++) if (up_order[k] !== 10'(k)) ok = 0;
            check("up: contiguous, child order 0..7", ok, 1'b1);
        end
        check("up: silent child 3 -> idle", up_idle_at[SIL_UP] && !up_v_at[SIL_UP], 1'b1);
        begin automatic bit ok = 1;
            for (int i=0;i<NCHILD;i++) if (i != SIL_UP && (!up_v_at[i] || up_at[i] !== syn(i, 32'd6))) ok = 0;
            check("up: each relaunch == its child's SYN", ok, 1'b1);
        end
        // ---- down
        begin automatic bit ok = 1;
            for (int i=0;i<NCHILD;i++) if (dn_cnt[i] != 1 || dn_line_at[i] !== 10'(8+i)) ok = 0;
            check("down: exactly one FRM per child, on its lane, line 8+i", ok, 1'b1);
        end
        check("down: missing FRM -> child 5 idle", dn_idle_at[SIL_DN] && !dn_v_at[SIL_DN], 1'b1);
        begin automatic bit ok = 1;
            for (int i=0;i<NCHILD;i++) if (i != SIL_DN &&
                (!dn_v_at[i] || dn_at[i] !== frm(i, 32'd6) || dn_bytes_at[i] !== 16'(FRMB + i))) ok = 0;
            check("down: each child gets the root's FRM for it, its own FRM length", ok, 1'b1);
        end
        check_u32("up: every uplink launch is 64 B", n_up_not64, 32'd0);
        check_u32("no launch on any other lane", n_other, 32'd0);
        // ---- the port agrees, independent of the hand-written table order
        check_u32("round 6: port latched 14",        lat6  - lat5,  32'd14);
        check_u32("round 6: port missed 2 rows",     miss6 - miss5, 32'd2);
        check_u32("round 6: no unscheduled arrival", uns6  - uns5,  32'd0);

        // ---- round 8: child 2's link busy from tick 340 to 348 (its FRM is due at 344)
        late7 = dut.port.c_late;
        wait (round == 32'd8 && tick == 16'd340);  ch_ready[2] = 1'b0;
        wait (round == 32'd8 && tick == 16'd349);  ch_ready[2] = 1'b1;
        wait (round == 32'd9);
        check_u32("busy child link: FRM waits until it is free", dn2_tick, 32'd349);
        check_u32("busy child link: that launch counted late", dut.port.c_late - late7, 32'd1);

        tb_finish("tb_qlink_hub");
    end

    initial begin #600000 $display("  FAIL TIMEOUT tb_qlink_hub"); $finish; end
endmodule
