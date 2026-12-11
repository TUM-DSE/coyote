/**
 * tb_qlink_tree_top -- example 19 on two cards, driven only through CSRs.
 *
 * Card A = root, card B = hub + 8 emulated controllers, each the real
 * design_user_logic_c0_0 + examples/19_qlink_tree/hw/src/vfpga_top.svh (via
 * ex17's lint_elab.sv), joined by two qlink_framer_raw in place of the GTs.
 * The TX clocks differ by ~100 ppm (see the clock note below), so the hub's lock really works; the
 * controllers follow the hub on its clock (WIN 3 absorbs the hub's corrections).
 *
 *   a) TICK on both cards -> one-way link delay; timetables computed from it
 *   b) 10 tables written through NODE_SEL; START on the root
 *   c) program: phase 0 x 6 rounds, phase 1 x 6, stop; controller 3 drops
 *      every 5th SYN
 *   d) every node's counters read back: exact per-round launch/latch counts,
 *      the drops seen once at hub and root (erasure) and as truncated FRMs at
 *      controller 3 only, no audit failures, no collisions, each controller's
 *      frame == XOR of its own syndrome events (dropped rounds excluded)
 *
 * CSR indices mirror vfpga_top.svh / sw/src/main.cpp.
 */
`timescale 1ns/1ps
module tb_qlink_tree_top;
    import qlink_pkg::*;
    import qlink_tree_pkg::*;
    `include "tb_util.svh"

    localparam int CTRL = 0, SCHED_CTRL = 2, CAL_CTRL = 3, CAL_D = 4, ROUND_CYC = 5,
                   WIN = 6, PROG_CFG = 7, CTRL_CAL_D = 8, FAULT = 9, NODE_SEL = 10,
                   SYN_LEN = 11, FRM_LEN = 12, RX_FRAMES = 13, RX_ERRORS = 14,
                   RX_CDC_DROP = 15, CNT = 32, TBL_BASE = 256;
    localparam int PC_LAUNCH = 0, PC_LATE = 1, PC_LATCH = 2, PC_UNSCHED = 3, PC_HDR_BAD = 4,
                   PC_ROW_MISS = 5, PC_CAL_STALE = 6, PC_DROPPED = 7, PC_PHASE_SW = 8,
                   PC_START_RX = 9, PC_RESYNC = 13, PC_PHASE_LATE = 14,
                   CW_ROUND = 15, CW_PHASE = 16, CW_X = 17;
    localparam logic [63:0] SCHED = 1, HUB = 2;
    localparam int ROOT = 9, HUBN = 8, NCH = 8, W = 3;
    localparam int SYN_B = 18, FRMB0 = 16, D_SYN = 5 + lvds_beats(SYN_B), D_START = 5 + lvds_beats(64);
    localparam int N0 = 6, N1 = 6, ROUNDS = N0 + N1, FAULT_CH = 3, FAULT_N = 5;

    // ------------------------------------------------------------ clocks
    logic aclk = 0, clk_a = 0, clk_b = 0;
    always #1.25   aclk  = ~aclk;    // 400 MHz
    always #1.28   clk_a = ~clk_a;   // 390.625 MHz, card A TX = card B RX
    // Card B ~98 ppm slow (1 ps added every 8 half-cycles; #1.2805 would round to
    // 1.281 ns = 780 ppm at 1 ps resolution). Two real +-50 ppm boards differ by
    // <= 100 ppm. Bound for the tree: the hub corrects ppm * ROUND_CYC cycles per
    // round and a controller, hearing one FRM per round and averaging LOCK_N = 4,
    // follows at most 1/4 cycle per round -- so ppm * ROUND_CYC < 1/4.
    int nb = 0;
    always begin #1.28 clk_b = ~clk_b; if (++nb % 8 == 0) #0.001; end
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
        .cq_rd(cq_rd_a), .cq_wr(cq_wr_a), .axis_host_recv(hr_a), .axis_host_send(hs_a),
        .axis_aurora_rx(arx_a), .axis_aurora_tx(atx_a),
        .aurora_channel_up(channel_up), .aurora_lane_up(4'b0),
        .qlink_tx_clk(clk_a), .qlink_rx_clk(clk_b), .qlink_tx_rstn(rstn), .qlink_rx_rstn(rstn),
        .qlink_loopback_sel(lb_a), .aclk(aclk), .aresetn(aresetn));
    design_user_logic_c0_0 card_b (
        .axi_ctrl(ctl_b), .notify(notify_b), .sq_rd(sq_rd_b), .sq_wr(sq_wr_b),
        .cq_rd(cq_rd_b), .cq_wr(cq_wr_b), .axis_host_recv(hr_b), .axis_host_send(hs_b),
        .axis_aurora_rx(arx_b), .axis_aurora_tx(atx_b),
        .aurora_channel_up(channel_up), .aurora_lane_up(4'b0),
        .qlink_tx_clk(clk_b), .qlink_rx_clk(clk_a), .qlink_tx_rstn(rstn), .qlink_rx_rstn(rstn),
        .qlink_loopback_sel(lb_b), .aclk(aclk), .aresetn(aresetn));

    // ------------------------------------------- framers standing in for GTs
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
    task automatic settle(); #500; endtask

    // a node's counter word k (selects the node first; snapshots need to land)
    task automatic cnt(virtual AXI4L c, input int node, input int k, output logic [31:0] v);
        logic [63:0] x;
        csr_wr(c, NODE_SEL, node); settle(); settle();
        csr_rd(c, CNT + k, x); v = x[31:0];
    endtask

    // node 9 (root) lives on card A, nodes 0..8 on card B
    task automatic cntn(input int node, input int k, output logic [31:0] v);
        if (node == ROOT) cnt(ctl_a, node, k, v); else cnt(ctl_b, node, k, v);
    endtask

    task automatic cal(virtual AXI4L c, input string who, output int d);
        logic [63:0] v;
        csr_wr(c, CAL_CTRL, 3); csr_wr(c, CAL_CTRL, 0);
        v = 0;
        for (int t = 0; t < 400 && !v[0]; t++) csr_rd(c, CAL_CTRL, v);
        check({who, " cal_valid rose"}, v[0], 1'b1);
        settle();
        csr_rd(c, CAL_D, v); d = int'(v[31:0]);
        $display("  %s CAL_D = %0d tx cycles", who, d);
        check({who, " CAL_D in (0, 100)"}, d > 0 && d < 100, 1'b1);
    endtask

    // ------------------------------------------------- the "compiler"
    function automatic logic [63:0] row(input int tk, input bit rx, input int rt, input int s,
            input int d, input int ln, input int lane, input bit fw);
        return 64'(tk) | (64'(lane)<<16) | (64'(rx)<<21) | (64'(rt)<<22)
             | (64'(s)<<24) | (64'(d)<<32) | (64'(ln)<<42) | (64'(fw)<<52);
    endfunction
    function automatic logic [63:0] ev(input int r, input int src);
        logic [PAYLOAD_BITS-1:0] p = syn_payload(32'(r) ^ {8'(src), 24'd0}, 4'd0, 4'd1);
        return p[63:0];
    endfunction

    task automatic wr_tbl(virtual AXI4L c, input int node, input logic [63:0] t [256], input int n);
        csr_wr(c, NODE_SEL, node);
        for (int a = 0; a < n; a++) csr_wr(c, TBL_BASE + a, t[a]);
        csr_wr(c, TBL_BASE + 128, t[128]);
        csr_wr(c, TBL_BASE + 144, t[144]);
        csr_wr(c, TBL_BASE + 145, t[145]);
    endtask

    int rc_cycles;
    task automatic load_tables(input int dr, input int dh);
        logic [63:0] t [256];
        int cs [NCH], hu [NCH], rf [NCH], hd [NCH], bar, n;
        for (int i = 0; i < NCH; i++) cs[i] = dh + 10 + 8*i;               // ctrl SYN launches
        for (int k = 0; k < NCH; k++) hu[k] = cs[NCH-1] + D_SYN + 10 + 20*k; // hub up, one link slot apart
        bar = hu[NCH-1] + dr + W + 10;
        for (int i = 0; i < NCH; i++) rf[i] = bar + 10 + 20*i;              // root FRMs
        for (int i = 0; i < NCH; i++) hd[i] = rf[NCH-1] + dh + 10 + 8*i;   // hub FRMs down
        rc_cycles = hd[NCH-1] + 5 + lvds_beats(FRMB0 + NCH - 1) + 160;

        // root: latch hub's record k at its launch tick (cal_d covers the link), FRM i
        for (int a = 0; a < 256; a++) t[a] = '0;
        n = 0;
        for (int k = 0; k < NCH; k++) t[n++] = row(hu[k], 1, RT_SYN, k+1, 0, k, 0, 0);
        for (int i = 0; i < NCH; i++) t[n++] = row(rf[i], 0, RT_FRM, 0, i+1, i, 0, 0);
        t[128] = 64'(bar) | (64'(n) << 16) | (64'hFF << 32);
        t[144] = 64'(N0) << 32;  t[145] = 64'(N1) << 32;
        wr_tbl(ctl_a, ROOT, t, n);

        // hub: child latches (its cal_d is the link's, hence - dh), up, FRMs in, FRMs down
        for (int a = 0; a < 256; a++) t[a] = '0;
        n = 0;
        for (int i = 0; i < NCH; i++) t[n++] = row(cs[i] + D_SYN - dh, 1, RT_SYN, i+1, 0, i, i, 1);
        for (int k = 0; k < NCH; k++) t[n++] = row(hu[k], 0, RT_SYN, k+1, 0, k, 8, 0);
        for (int i = 0; i < NCH; i++) t[n++] = row(rf[i], 1, RT_FRM, 0, i+1, 9+i, 8, 1);
        for (int i = 0; i < NCH; i++) t[n++] = row(hd[i], 0, RT_FRM, 0, i+1, 9+i, i, 0);
        t[128] = 64'(n) << 16;
        t[144] = 64'(N0) << 32;  t[145] = 64'(N1) << 32;
        wr_tbl(ctl_b, HUBN, t, n);

        // controllers: SYN out, FRM in (cal_d = the LVDS START latency)
        for (int i = 0; i < NCH; i++) begin
            for (int a = 0; a < 256; a++) t[a] = '0;
            t[0]   = row(cs[i], 0, RT_SYN, i+1, 0, 0, 0, 0);
            t[1]   = row(hd[i] + 5 + lvds_beats(FRMB0 + i) - D_START, 1, RT_FRM, 0, i+1, 0, 0, 0);
            t[128] = 64'd2 << 16;
            t[144] = 64'(N0) << 32;  t[145] = 64'(N1) << 32;
            wr_tbl(ctl_b, i, t, 2);
        end
    endtask

    // ------------------------------------------------------------ the run
    initial begin
        int dr, dh, rstart, drops;
        logic [63:0] v, lens, frml;
        logic [31:0] w, w2;
        axil_init(ctl_a); axil_init(ctl_b);
        repeat (20) @(posedge aclk); aresetn = 1; rstn = 1;
        repeat (200) @(posedge aclk); channel_up = 1;
        #4000;   // framers align

        // a) roles, calibration
        csr_wr(ctl_a, CTRL, 0); csr_wr(ctl_b, CTRL, HUB);
        cal(ctl_a, "a: root", dr);
        cal(ctl_b, "a: hub ", dh);

        // b) tables + configuration
        load_tables(dr, dh);
        lens = '0; frml = '0;
        for (int i = 0; i < NCH; i++) begin lens[i*8 +: 8] = 8'(SYN_B); frml[i*8 +: 8] = 8'(FRMB0 + i); end
        csr_wr(ctl_a, ROUND_CYC, rc_cycles); csr_wr(ctl_b, ROUND_CYC, rc_cycles);
        csr_wr(ctl_a, WIN, W);               csr_wr(ctl_b, WIN, W);
        csr_wr(ctl_a, PROG_CFG, 2 | (4 << 8) | (3 << 16));
        csr_wr(ctl_b, PROG_CFG, 2 | (4 << 8) | (3 << 16));
        csr_wr(ctl_b, CTRL_CAL_D, D_START);
        $display("  ROUND_CYC = %0d", rc_cycles);
        csr_wr(ctl_b, SYN_LEN, lens);  csr_wr(ctl_b, FRM_LEN, frml);
        csr_wr(ctl_b, FAULT, FAULT_N | (FAULT_CH << 16));
        csr_wr(ctl_b, CTRL, SCHED | HUB);
        csr_wr(ctl_a, CTRL, SCHED);
        #2000;
        csr_wr(ctl_a, SCHED_CTRL, 1);           // START

        // c) wait for the program to end (root stops running)
        csr_wr(ctl_a, NODE_SEL, ROOT);
        begin automatic bit ran = 0, done = 0;
            for (int t = 0; t < 4000 && !done; t++) begin
                #1000; csr_rd(ctl_a, CNT + CW_PHASE, v);
                if (v[8]) ran = 1; else if (ran) done = 1;
            end
            check("c: root ran its program and stopped", done, 1'b1);
        end
        #5000;

        // d) read back
        drops = ROUNDS / FAULT_N;
        cnt(ctl_a, ROOT, PC_LATCH, w);      check_u32("d: root latched 8/round minus drops", w, 8*ROUNDS - drops);
        cnt(ctl_a, ROOT, PC_LAUNCH, w);     check_u32("d: root launched 8 FRMs/round", w, 8*ROUNDS);
        cnt(ctl_a, ROOT, PC_ROW_MISS, w);   check_u32("d: root row misses == drops", w, drops);
        cnt(ctl_a, ROOT, CW_X + 1, w);      check_u32("d: root erasures == drops", w, drops);
        cnt(ctl_a, ROOT, CW_X + 2, w);      check_u32("d: root complete rounds", w, ROUNDS - drops);
        cnt(ctl_b, HUBN, PC_LATCH, w);      check_u32("d: hub latched 16/round minus drops", w, 16*ROUNDS - drops);
        cnt(ctl_b, HUBN, PC_LAUNCH, w);     check_u32("d: hub launched 16/round", w, 16*ROUNDS);
        cnt(ctl_b, HUBN, PC_ROW_MISS, w);   check_u32("d: hub row misses == drops", w, drops);
        cnt(ctl_b, HUBN, CW_X, w);          check_u32("d: hub idle slots == drops", w, drops);
        cnt(ctl_b, HUBN, CW_X + 1, w);      check_u32("d: no LVDS collision", w, 0);
        cnt(ctl_b, HUBN, PC_START_RX, w);   check_u32("d: hub heard START once", w, 1);
        for (int node = 0; node < 10; node++) begin
            automatic int bad = 0;
            cntn(node, PC_HDR_BAD, w);    bad += w;
            cntn(node, PC_UNSCHED, w);    bad += w;
            cntn(node, PC_CAL_STALE, w);  bad += w;
            cntn(node, PC_PHASE_LATE, w); bad += w;
            cntn(node, PC_LATE, w);       bad += w;
            if (node != ROOT) begin cntn(node, PC_RESYNC, w); bad += w; end
            check_u32($sformatf("d: node %0d audit counters 0", node), bad, 0);
        end
        // controllers: FRM every round, frame == XOR of own events, drops only at 3
        cnt(ctl_b, 0, CW_X + 2, w); rstart = int'(w) - (ROUNDS - 1);
        $display("  program ran rounds %0d..%0d", rstart, rstart + ROUNDS - 1);
        for (int i = 0; i < NCH; i++) begin
            automatic logic [63:0] e = '0;
            automatic int nl = 0;
            for (int r = 0; r < ROUNDS; r++)
                if (!(i == FAULT_CH && (r + 1) % FAULT_N == 0)) e ^= ev(rstart + r, i + 1);
            cnt(ctl_b, i, PC_LATCH, w);   check_u32($sformatf("d: ctrl %0d one FRM per round", i), w, ROUNDS);
            cnt(ctl_b, i, CW_X + 3, w);   check_u32($sformatf("d: ctrl %0d truncated FRMs", i), w, i == FAULT_CH ? drops : 0);
            cnt(ctl_b, i, PC_DROPPED, w); check_u32($sformatf("d: ctrl %0d dropped SYNs", i), w, i == FAULT_CH ? drops : 0);
            cnt(ctl_b, i, CW_X, w); cnt(ctl_b, i, CW_X + 1, w2);
            check($sformatf("d: ctrl %0d frame == XOR of its own events", i), {w2, w} === e, 1'b1);
        end
        csr_rd(ctl_a, RX_ERRORS, v);   check_u32("d: root link CRC errors", v[31:0], 0);
        csr_rd(ctl_b, RX_ERRORS, v);   check_u32("d: hub link CRC errors", v[31:0], 0);
        csr_rd(ctl_a, RX_CDC_DROP, v); check_u32("d: root CDC drops", v[31:0], 0);
        csr_rd(ctl_b, RX_CDC_DROP, v); check_u32("d: hub CDC drops", v[31:0], 0);
        if (errors != 0) begin   // dump every node's counter window
            $display("  node: launch late latch unsch hdrbad rowmiss calst drop phsw startrx slip skip lockerr resync phlate | round phase | x0 x1 x2 x3 x4");
            for (int node = 0; node < 10; node++) begin
                automatic string ln = $sformatf("  %4d:", node);
                for (int k = 0; k < 22; k++) begin cntn(node, k, w); ln = {ln, $sformatf(" %0d", $signed(w))}; end
                $display("%s", ln);
            end
        end
        tb_finish("tb_qlink_tree_top");
    end
    initial begin #20ms $display("  FAIL TIMEOUT tb_qlink_tree_top"); $finish; end
endmodule
