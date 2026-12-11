/**
 * tb_qlink_top — two full vFPGAs back to back, driven through their CSRs.
 *
 * Uses the real design_user_logic_c0_0 + vfpga_top.svh (from lint_elab.sv)
 * for card A and card B, joined by two qlink_framer_raw instances in place
 * of the GTs. Each card's RX clock is the peer's TX clock (recovered clock),
 * and the two TX clocks differ by ~390 ppm, so every CDC is exercised and the
 * follower's lock has real drift to correct.
 *
 * Bench path:
 *   a) reflector with ECHO|ARM only returns an FRM; RTT measured
 *   b) `cal` on A and on B: TICK out, echo (with turnaround) back
 *   c) 40 bench SYN into B: class counters and content check
 *   d) CLEAR zeroes B
 * Scheduled network (A = root/master, B = controller/follower):
 *   e) tables loaded, START, three phases (8, 5 burst-2, 8 rounds), stop:
 *      barrier complete every round, FRM committed every round, fence clean,
 *      phase switches on both sides, B locked to A
 *   f) B drops every 4th SYN: erasures at A's barrier, truncated FRMs at B
 *   g) A drops every 5th FRM: fence misses at B, nothing else
 *
 * CSR indices and bits mirror sw/src/constants.hpp.
 */

`timescale 1ns/1ps

module tb_qlink_top;

    `include "tb_util.svh"

    localparam int CTRL = 0, N_ROUNDS = 2, INTERVAL = 3, TX_FRAMES = 4,
                   RX_FRAMES = 6, RX_ERRORS = 7, RX_MISMATCH = 8, RTT_CYCLES = 11,
                   CAL_CTRL = 14, CAL_D = 15, RX_SYN = 18, RX_FRM = 19, RX_FUS = 20,
                   RX_CTL = 21, RX_CDC_DROP = 22, SCHED_CTRL = 23, ROUND_CYC = 24,
                   WIN = 25, PROG_CFG = 26, FENCE_CFG = 27, FAULT = 28, TBL_HASH = 29,
                   CUR_ROUND = 32, PHASE_STATE = 33, S_LAUNCH = 36, S_LATE = 37,
                   S_LATCH = 38, S_UNSCHED = 39, S_HDR_BAD = 40, S_ROW_MISS = 41,
                   S_CAL_STALE = 42, S_DROPPED = 43, PHASE_SW = 44, START_RX = 45,
                   LOCK_SLIP = 46, LOCK_SKIP = 47, LOCK_ERR = 48, B_ROUNDS = 49,
                   B_ERASED = 50, B_STALE = 51, B_COMPLETE = 52, B_FLAGGED = 53,
                   F_COMMIT = 54, F_OLD = 55, F_TRUNC = 56, FENCE_OK = 57,
                   FENCE_MISS = 58, HELD_ROUND = 60, LOOP_LAST = 61, LOOP_MIN = 62,
                   LOOP_MAX = 63, LOOP_SUM = 64, LOOP_CNT = 65, RESYNC = 66,
                   PHASE_LATE = 67, TBL_BASE = 256;
    localparam logic [63:0] RUN = 1, ARM = 2, CLEAR = 4, ECHO = 8, SCHED = 16, MASTER = 32;
    localparam logic [63:0] CAL_TRIGGER = 1, CAL_RETRAIN_CLR = 2;
    localparam int T_REC = 17, RC = 391, W = 4;

    // ------------------------------------------------------------ clocks
    logic aclk = 0, clk_a = 0, clk_b = 0;
    always #1.25  aclk  = ~aclk;    // 400 MHz
    always #1.28  clk_a = ~clk_a;   // 390.625 MHz, card A TX = card B RX
    always #1.2805 clk_b = ~clk_b;  // 390 ppm slow, card B TX = card A RX

    logic aresetn = 0, rstn = 0, channel_up = 0;

    // ------------------------------------------------------------ cards
    AXI4L  ctl_a(), ctl_b();
    metaIntf notify_a(), sq_rd_a(), sq_wr_a(), cq_rd_a(), cq_wr_a();
    metaIntf notify_b(), sq_rd_b(), sq_wr_b(), cq_rd_b(), cq_wr_b();
    AXI4SR hr_a[lynxTypes::N_STRM_AXI](), hs_a[lynxTypes::N_STRM_AXI]();
    AXI4SR hr_b[lynxTypes::N_STRM_AXI](), hs_b[lynxTypes::N_STRM_AXI]();
    AXI4S #(.AXI4S_DATA_BITS(256)) arx_a(), atx_a(), arx_b(), atx_b();
    wire [2:0] lb_a, lb_b;

    design_user_logic_c0_0 card_a (
        .axi_ctrl(ctl_a), .notify(notify_a), .sq_rd(sq_rd_a), .sq_wr(sq_wr_a),
        .cq_rd(cq_rd_a), .cq_wr(cq_wr_a),
        .axis_host_recv(hr_a), .axis_host_send(hs_a),
        .axis_aurora_rx(arx_a), .axis_aurora_tx(atx_a),
        .aurora_channel_up(channel_up), .aurora_lane_up(4'b0),
        .qlink_tx_clk(clk_a), .qlink_rx_clk(clk_b),
        .qlink_tx_rstn(rstn), .qlink_rx_rstn(rstn),
        .qlink_loopback_sel(lb_a), .aclk(aclk), .aresetn(aresetn));

    design_user_logic_c0_0 card_b (
        .axi_ctrl(ctl_b), .notify(notify_b), .sq_rd(sq_rd_b), .sq_wr(sq_wr_b),
        .cq_rd(cq_rd_b), .cq_wr(cq_wr_b),
        .axis_host_recv(hr_b), .axis_host_send(hs_b),
        .axis_aurora_rx(arx_b), .axis_aurora_tx(atx_b),
        .aurora_channel_up(channel_up), .aurora_lane_up(4'b0),
        .qlink_tx_clk(clk_b), .qlink_rx_clk(clk_a),
        .qlink_tx_rstn(rstn), .qlink_rx_rstn(rstn),
        .qlink_loopback_sel(lb_b), .aclk(aclk), .aresetn(aresetn));

    // ------------------------------------------- framers standing in for GTs
    // Stream layouts as in qlink_gty_wrapper:
    //   TX: [31:0] data  [63:32] hdr  [95:64] cks
    //   RX: [31:0] data  [32] 0  [64:33] hdr  [96:65] cks  [97] sof
    logic [31:0] wire_ab, wire_ba;

    `define QLINK_LANE(NAME, TXCLK, TX, RXCLK, RX, TXW, RXW)                    \
        logic [31:0] NAME``_rd, NAME``_rh, NAME``_rc;                           \
        logic        NAME``_rv, NAME``_re, NAME``_rs;                           \
        qlink_framer_raw NAME (                                                 \
            .clk_tx(TXCLK), .rstn_tx(rstn), .link_up_tx(1'b1),                  \
            .phy_tx_data(TX.tdata[31:0]), .phy_tx_valid(TX.tvalid),             \
            .phy_tx_last(TX.tlast), .phy_tx_ready(TX.tready),                   \
            .phy_tx_hdr(TX.tdata[63:32]), .phy_tx_cks(TX.tdata[95:64]),         \
            .gt_txdata(TXW),                                                    \
            .clk_rx(RXCLK), .rstn_rx(rstn), .link_up_rx(1'b1),                  \
            .phy_rx_data(NAME``_rd), .phy_rx_valid(NAME``_rv),                  \
            .phy_rx_eof(NAME``_re), .phy_rx_err(),                              \
            .phy_rx_hdr(NAME``_rh), .phy_rx_sof(NAME``_rs),                     \
            .phy_rx_cks(NAME``_rc), .gt_rxdata(RXW),                            \
            .rxslide(), .rx_aligned(), .ber_count(), .dbg());                   \
        assign RX.tdata  = {158'b0, NAME``_rs, NAME``_rc, NAME``_rh, 1'b0, NAME``_rd}; \
        assign RX.tvalid = NAME``_rv;                                           \
        assign RX.tlast  = NAME``_re;                                           \
        assign RX.tkeep  = '1;

    // Framer fa: TX half serialises card A, RX half deserialises card B's wire.
    `QLINK_LANE(fa, clk_a, atx_a, clk_b, arx_a, wire_ab, wire_ba)
    `QLINK_LANE(fb, clk_b, atx_b, clk_a, arx_b, wire_ba, wire_ab)

    // ------------------------------------------------------- AXI4-Lite master
    task automatic axil_init(virtual AXI4L c);
        c.awvalid = 0; c.wvalid = 0; c.arvalid = 0; c.bready = 1; c.rready = 1;
        c.awaddr = 0; c.araddr = 0; c.wdata = 0; c.wstrb = '1;
    endtask

    task automatic csr_wr(virtual AXI4L c, input int idx, input logic [63:0] val);
        @(posedge aclk);
        c.awaddr <= 64'(idx * 8); c.wdata <= val; c.wstrb <= '1;
        c.awvalid <= 1; c.wvalid <= 1;
        do @(posedge aclk); while (!(c.awready && c.wready));
        c.awvalid <= 0; c.wvalid <= 0;
        do @(posedge aclk); while (!c.bvalid);
    endtask

    task automatic csr_rd(virtual AXI4L c, input int idx, output logic [63:0] val);
        @(posedge aclk);
        c.araddr <= 64'(idx * 8); c.arvalid <= 1;
        do @(posedge aclk); while (!c.arready);
        c.arvalid <= 0;
        do @(posedge aclk); while (!c.rvalid);
        val = c.rdata;
    endtask

    task automatic expect_csr(virtual AXI4L c, input string name, input int idx,
                              input logic [31:0] exp);
        logic [63:0] v;
        csr_rd(c, idx, v);
        check_u32(name, v[31:0], exp);
    endtask

    // Counters cross to aclk as free-running snapshots; give them time to land.
    task automatic settle(); #500; endtask

    // ------------------------------------------------- scheduled-mode helpers
    function automatic logic [63:0] row(input int tick, input bit rx, input int rtype,
                                        input int src, input int dst, input int burst,
                                        input int line);
        return 64'(tick) | (64'(rx) << 21) | (64'(rtype) << 22) | (64'(src) << 24) |
               (64'(dst) << 32) | (64'(burst) << 40) | (64'(line) << 42);
    endfunction
    function automatic logic [63:0] hdr(input int barrier, input int nrows, input int exp);
        return 64'(barrier) | (64'(nrows) << 16) | (64'(exp) << 32);
    endfunction
    function automatic logic [63:0] prog(input int tbl, input int rounds);
        return 64'(tbl) | (64'(rounds) << 32);
    endfunction

    task automatic cal(virtual AXI4L c, input string who, output logic [31:0] d);
        logic [63:0] v;
        int t;
        csr_wr(c, CAL_CTRL, CAL_TRIGGER | CAL_RETRAIN_CLR);
        csr_wr(c, CAL_CTRL, 0);
        v = 0;
        for (t = 0; t < 400 && !v[0]; t++) csr_rd(c, CAL_CTRL, v);
        check({"b: ", who, " cal_valid rose"}, v[0], 1'b1);
        settle();
        csr_rd(c, CAL_D, v);
        d = v[31:0];
        $display("  %s CAL_D = %0d tx_clk cycles", who, d);
        check({"b: ", who, " CAL_D in (0, 100)"}, (d > 0) && (d < 100), 1'b1);
    endtask

    // A is the root, B the controller. Table 0: one SYN up at tick 16, one
    // FRM down at tick 240. Table 1 (the "merge"): the SYN is a burst of two.
    // Program: table 0 x 8, table 1 x 5, table 0 x 8, then stop.
    // Hash the host computes over what it wrote (mirrors vfpga_top).
    function automatic logic [63:0] mix(input int a, input logic [63:0] d);
        logic [5:0] n = 6'(a);
        logic [63:0] r = (n == 0) ? d : ((d << n) | (d >> (64 - n)));
        return r ^ {8{8'(a)}};
    endfunction

    task automatic tbl_wr(virtual AXI4L c, input int a, input logic [63:0] d,
                          inout logic [63:0] h);
        csr_wr(c, TBL_BASE + a, d);
        h ^= mix(a, d);
    endtask

    // The FRM leaves two ticks after the later barrier, which is where the
    // host tool puts it: the shortest loop the timetable allows.
    task automatic load_tables(input logic [31:0] d);
        int bar0 = 16 + d + T_REC + W + 8;
        int bar1 = 16 + d + 2 * T_REC + W + 8;
        int frm  = bar1 + 2;
        logic [63:0] ha = 0, hb = 0, v;
        csr_wr(ctl_a, SCHED_CTRL, 2); csr_wr(ctl_b, SCHED_CTRL, 2);   // clear hashes
        // root
        tbl_wr(ctl_a, 0,   row(16,  1, 0, 1, 0, 0, 0), ha);
        tbl_wr(ctl_a, 1,   row(frm, 0, 1, 0, 1, 0, 0), ha);
        tbl_wr(ctl_a, 32,  row(16,  1, 0, 1, 0, 1, 0), ha);
        tbl_wr(ctl_a, 33,  row(frm, 0, 1, 0, 1, 0, 0), ha);
        tbl_wr(ctl_a, 128, hdr(bar0, 2, 'b01), ha);
        tbl_wr(ctl_a, 129, hdr(bar1, 2, 'b11), ha);
        // controller
        tbl_wr(ctl_b, 0,   row(16,  0, 0, 1, 0, 0, 0), hb);
        tbl_wr(ctl_b, 1,   row(frm, 1, 1, 0, 1, 0, 0), hb);
        tbl_wr(ctl_b, 32,  row(16,  0, 0, 1, 0, 1, 0), hb);
        tbl_wr(ctl_b, 33,  row(frm, 1, 1, 0, 1, 0, 0), hb);
        tbl_wr(ctl_b, 128, hdr(0, 2, 0), hb);
        tbl_wr(ctl_b, 129, hdr(0, 2, 0), hb);
        tbl_wr(ctl_a, 144, prog(0, 8), ha); tbl_wr(ctl_b, 144, prog(0, 8), hb);
        tbl_wr(ctl_a, 145, prog(1, 5), ha); tbl_wr(ctl_b, 145, prog(1, 5), hb);
        tbl_wr(ctl_a, 146, prog(0, 8), ha); tbl_wr(ctl_b, 146, prog(0, 8), hb);
        $display("  barrier ticks: table 0 = %0d, table 1 = %0d; FRM at tick %0d",
                 bar0, bar1, frm);
        csr_rd(ctl_a, TBL_HASH, v); check("e: A table hash echoes the host's", v == ha, 1'b1);
        csr_rd(ctl_b, TBL_HASH, v); check("e: B table hash echoes the host's", v == hb, 1'b1);
    endtask

    // Clear both cards, configure, START on A, wait for the program to end.
    task automatic run_program(input int syn_drop, input int frm_drop);
        logic [63:0] v;
        int t;
        csr_wr(ctl_b, CTRL, CLEAR); csr_wr(ctl_b, CTRL, 0);
        csr_wr(ctl_a, CTRL, CLEAR); csr_wr(ctl_a, CTRL, 0);
        csr_wr(ctl_a, ROUND_CYC, RC);            csr_wr(ctl_b, ROUND_CYC, RC);
        csr_wr(ctl_a, WIN, W);                   csr_wr(ctl_b, WIN, W);
        csr_wr(ctl_a, PROG_CFG, 3 | (4 << 8) | (2 << 16));
        csr_wr(ctl_b, PROG_CFG, 3 | (4 << 8) | (2 << 16));
        csr_wr(ctl_a, FENCE_CFG, 0);
        csr_wr(ctl_b, FENCE_CFG, 380);           // check at tick 380, staleness 0
        csr_wr(ctl_a, FAULT, frm_drop << 16);
        csr_wr(ctl_b, FAULT, syn_drop);
        #200;
        csr_wr(ctl_b, CTRL, SCHED | ARM);
        csr_wr(ctl_a, CTRL, SCHED | MASTER | ARM);
        #200;
        csr_wr(ctl_a, SCHED_CTRL, 1);            // START
        v = 0;
        for (t = 0; t < 2000 && !v[17]; t++) csr_rd(ctl_a, PHASE_STATE, v);
        check("program started on A", v[17], 1'b1);
        for (t = 0; t < 20000 && v[17]; t++) csr_rd(ctl_a, PHASE_STATE, v);
        check("program ended on A", v[17], 1'b0);
        #3000;
        csr_rd(ctl_b, PHASE_STATE, v);
        check("program ended on B", v[17], 1'b0);
        settle();
    endtask

    task automatic check_clean(input string tag);
        expect_csr(ctl_a, {tag, ": A PHASE_SW"},    PHASE_SW,    4);
        expect_csr(ctl_b, {tag, ": B PHASE_SW"},    PHASE_SW,    4);
        expect_csr(ctl_b, {tag, ": B START_RX"},    START_RX,    1);
        expect_csr(ctl_a, {tag, ": A B_ROUNDS"},    B_ROUNDS,    21);
        expect_csr(ctl_a, {tag, ": A B_STALE"},     B_STALE,     0);
        expect_csr(ctl_a, {tag, ": A S_HDR_BAD"},   S_HDR_BAD,   0);
        expect_csr(ctl_b, {tag, ": B S_HDR_BAD"},   S_HDR_BAD,   0);
        expect_csr(ctl_a, {tag, ": A S_UNSCHED"},   S_UNSCHED,   0);
        expect_csr(ctl_b, {tag, ": B S_UNSCHED"},   S_UNSCHED,   0);
        expect_csr(ctl_a, {tag, ": A S_LATE"},      S_LATE,      0);
        expect_csr(ctl_b, {tag, ": B S_LATE"},      S_LATE,      0);
        expect_csr(ctl_a, {tag, ": A S_CAL_STALE"}, S_CAL_STALE, 0);
        expect_csr(ctl_b, {tag, ": B S_CAL_STALE"}, S_CAL_STALE, 0);
        expect_csr(ctl_a, {tag, ": A RX_MISMATCH"}, RX_MISMATCH, 0);
        expect_csr(ctl_a, {tag, ": A RX_CDC_DROP"}, RX_CDC_DROP, 0);
        expect_csr(ctl_b, {tag, ": B F_OLD"},       F_OLD,       0);
        expect_csr(ctl_b, {tag, ": B RESYNC"},      RESYNC,      0);
        expect_csr(ctl_b, {tag, ": B PHASE_LATE"},  PHASE_LATE,  0);
        expect_csr(ctl_a, {tag, ": A PHASE_LATE"},  PHASE_LATE,  0);
    endtask

    task automatic report_lock();
        logic [63:0] sl, sk, er, mn, mx, sm, cn;
        csr_rd(ctl_b, LOCK_SLIP, sl); csr_rd(ctl_b, LOCK_SKIP, sk); csr_rd(ctl_b, LOCK_ERR, er);
        csr_rd(ctl_b, LOOP_MIN, mn);  csr_rd(ctl_b, LOOP_MAX, mx);
        csr_rd(ctl_b, LOOP_SUM, sm);  csr_rd(ctl_b, LOOP_CNT, cn);
        $display("  B lock: slips=%0d skips=%0d last_err=%0d", sl[31:0], sk[31:0],
                 $signed(er[31:0]));
        $display("  B loop (SYN launch -> FRM committed): min=%0d max=%0d mean=%0d cycles",
                 mn[31:0], mx[31:0], cn[31:0] ? sm[31:0] / cn[31:0] : 0);
        // ~390 ppm over ~25 rounds of 391 cycles is ~4 cycles of drift: the
        // follower must have corrected at least once, and never the wrong way.
        check("e: B lock corrected the drift (skips >= 1)", sk[31:0] >= 1, 1'b1);
        check("e: B lock never slipped against the drift", sl[31:0] == 0, 1'b1);
    endtask

    // ------------------------------------------------------------- scenarios
    initial begin
        logic [63:0] v, f, s1, s2, s3, s4;
        logic [31:0] da, db;
        int t;

        $display("=== tb_qlink_top: two vFPGAs back to back ===");
        axil_init(ctl_a); axil_init(ctl_b);
        #100 aresetn = 1; rstn = 1;
        #1000 channel_up = 1;        // framers have locked by now (~32 ALIGN words)
        #500;

        // --------------------------------------------------------------- a)
        $display("\n--- a) reflector with ECHO|ARM only returns an FRM");
        csr_wr(ctl_b, CTRL, CLEAR); csr_wr(ctl_b, CTRL, 0);
        csr_wr(ctl_b, CTRL, ECHO | ARM);
        csr_wr(ctl_a, CTRL, CLEAR); csr_wr(ctl_a, CTRL, 0);
        csr_wr(ctl_a, N_ROUNDS, 1); csr_wr(ctl_a, INTERVAL, 0);
        csr_wr(ctl_a, CTRL, ARM | RUN);
        v = 0;
        for (t = 0; t < 400 && v == 0; t++) csr_rd(ctl_a, RTT_CYCLES, v);
        check("a: RTT_CYCLES became non-zero", v != 0, 1'b1);
        $display("  A RTT = %0d tx_clk cycles", v);
        settle();
        csr_rd(ctl_b, TX_FRAMES, v);
        check("a: B transmitted the echo (TX_FRAMES>=1)", v[31:0] >= 1, 1'b1);
        csr_rd(ctl_a, RX_FRM, v);
        check("a: A received an FRM", v[31:0] >= 1, 1'b1);
        expect_csr(ctl_a, "a: A RX_MISMATCH", RX_MISMATCH, 0);
        expect_csr(ctl_a, "a: A RX_ERRORS",   RX_ERRORS,   0);
        csr_wr(ctl_a, CTRL, 0);

        // --------------------------------------------------------------- b)
        $display("\n--- b) cal on A and on B: probe out, echo (with turnaround) back");
        csr_wr(ctl_a, CTRL, 0); csr_wr(ctl_b, CTRL, 0);   // a reflector does not probe
        cal(ctl_a, "A", da);
        cal(ctl_b, "B", db);

        // --------------------------------------------------------------- c)
        $display("\n--- c) 40 bench SYN rounds into B");
        csr_wr(ctl_b, CTRL, CLEAR); csr_wr(ctl_b, CTRL, 0); csr_wr(ctl_b, CTRL, ARM);
        csr_wr(ctl_a, CTRL, CLEAR); csr_wr(ctl_a, CTRL, 0);
        csr_wr(ctl_a, N_ROUNDS, 40); csr_wr(ctl_a, INTERVAL, 50);
        csr_wr(ctl_a, CTRL, RUN);
        v = 0;
        for (t = 0; t < 2000 && v[31:0] < 40; t++) csr_rd(ctl_b, RX_FRAMES, v);
        settle();
        expect_csr(ctl_b, "c: B RX_FRAMES",   RX_FRAMES,   40);
        expect_csr(ctl_b, "c: B RX_SYN",      RX_SYN,      40);
        expect_csr(ctl_b, "c: B RX_MISMATCH", RX_MISMATCH, 0);
        expect_csr(ctl_b, "c: B RX_ERRORS",   RX_ERRORS,   0);
        expect_csr(ctl_b, "c: B RX_CDC_DROP", RX_CDC_DROP, 0);
        csr_rd(ctl_b, RX_SYN, s1); csr_rd(ctl_b, RX_FRM, s2);
        csr_rd(ctl_b, RX_FUS, s3); csr_rd(ctl_b, RX_CTL, s4); csr_rd(ctl_b, RX_FRAMES, f);
        check_u32("c: B class sum == RX_FRAMES",
                  s1[31:0] + s2[31:0] + s3[31:0] + s4[31:0], f[31:0]);
        csr_wr(ctl_a, CTRL, 0);

        // --------------------------------------------------------------- d)
        $display("\n--- d) CLEAR zeroes B");
        csr_wr(ctl_b, CTRL, CLEAR); csr_wr(ctl_b, CTRL, 0); csr_wr(ctl_b, CTRL, ARM);
        settle();
        expect_csr(ctl_b, "d: B RX_FRAMES",   RX_FRAMES,   0);
        expect_csr(ctl_b, "d: B RX_SYN",      RX_SYN,      0);
        expect_csr(ctl_b, "d: B RX_MISMATCH", RX_MISMATCH, 0);
        csr_wr(ctl_b, CTRL, 0);

        // --------------------------------------------------------------- e)
        $display("\n--- e) scheduled: START, 3 phases (8 / 5 burst-2 / 8 rounds), stop");
        load_tables(da);
        run_program(0, 0);
        check_clean("e");
        expect_csr(ctl_a, "e: A B_ERASED",    B_ERASED,   0);
        expect_csr(ctl_a, "e: A B_COMPLETE",  B_COMPLETE, 21);
        expect_csr(ctl_a, "e: A S_LATCH",     S_LATCH,    8 + 10 + 8);
        expect_csr(ctl_a, "e: A S_LAUNCH",    S_LAUNCH,   21);
        expect_csr(ctl_a, "e: A S_ROW_MISS",  S_ROW_MISS, 0);
        expect_csr(ctl_b, "e: B S_LAUNCH",    S_LAUNCH,   26);
        expect_csr(ctl_b, "e: B F_COMMIT",    F_COMMIT,   21);
        expect_csr(ctl_b, "e: B F_TRUNC",     F_TRUNC,    0);
        expect_csr(ctl_b, "e: B FENCE_OK",    FENCE_OK,   21);
        expect_csr(ctl_b, "e: B FENCE_MISS",  FENCE_MISS, 0);
        expect_csr(ctl_b, "e: B LOOP_CNT",    LOOP_CNT,   21);
        expect_csr(ctl_b, "e: B S_ROW_MISS",  S_ROW_MISS, 0);
        report_lock();

        // --------------------------------------------------------------- f)
        $display("\n--- f) B drops every 4th SYN record");
        run_program(4, 0);
        check_clean("f");
        // Records 4,8 (r3,r7: line 0), 12,16 (r9,r11: burst seq 1, line 1),
        // 20,24 (r14,r18: line 0) never leave B.
        expect_csr(ctl_b, "f: B S_DROPPED",   S_DROPPED,  6);
        expect_csr(ctl_a, "f: A B_ERASED",    B_ERASED,   6);
        expect_csr(ctl_a, "f: A B_COMPLETE",  B_COMPLETE, 15);
        expect_csr(ctl_a, "f: A S_ROW_MISS",  S_ROW_MISS, 6);
        expect_csr(ctl_b, "f: B F_COMMIT",    F_COMMIT,   21);
        expect_csr(ctl_b, "f: B F_TRUNC",     F_TRUNC,    4);
        expect_csr(ctl_b, "f: B FENCE_MISS",  FENCE_MISS, 0);
        expect_csr(ctl_b, "f: B LOOP_CNT",    LOOP_CNT,   17);

        // --------------------------------------------------------------- g)
        $display("\n--- g) A drops every 5th FRM");
        run_program(0, 5);
        check_clean("g");
        expect_csr(ctl_a, "g: A S_DROPPED",   S_DROPPED,  4);
        expect_csr(ctl_a, "g: A B_ERASED",    B_ERASED,   0);
        expect_csr(ctl_b, "g: B F_COMMIT",    F_COMMIT,   17);
        expect_csr(ctl_b, "g: B S_ROW_MISS",  S_ROW_MISS, 4);
        expect_csr(ctl_b, "g: B FENCE_MISS",  FENCE_MISS, 4);
        expect_csr(ctl_b, "g: B FENCE_OK",    FENCE_OK,   17);

        tb_finish("two vFPGAs back to back");
    end

    initial begin
        #5_000_000;
        $display("TIMEOUT: tb_qlink_top watchdog");
        $finish;
    end

endmodule
