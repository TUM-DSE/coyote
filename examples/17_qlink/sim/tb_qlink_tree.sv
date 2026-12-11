// tb_qlink_tree -- the whole tree, two hubs: root -> 2 hubs -> 16 controllers -> back.
//   Real qlink_ports everywhere, one clock (1 cycle = one 3.2 ns LVDS beat).
//   Links: qlink_phy_lvds per controller per direction; each 25G uplink is a
//   UP_D-cycle delay that takes one record per UP_B-cycle slot. Every node acks
//   a launch only when its link is free, so bursts go out one occupancy apart.
//   The root's START and CTL_ANN reach the controllers only through the hubs.
//   Per round: controllers launch staggered SYNs, each hub merges its 8 up its
//   own lane, the root rings all 17 lines, closes its barrier and sends one FRM
//   per controller; each hub relays its 8 down with that controller's length.
//   Covered on purpose:
//     - two hubs on two root lanes (hub 1's lines are 8..16);
//     - hub 1's FRMs leave the root BEFORE its barrier, so they carry the last
//       closed round (round 0 / truncated at first) -- at the phase switch that
//       FRM belongs to the previous phase (the root's prev_phase path);
//     - hub 1 controller 7 sends a burst of 2 SYNs (LVDS-paced, T_REC 51), hub 1
//       relaunches them as one uplink-paced burst row, the root latches a burst row;
//     - hub 0 controller 3 drops every 5th SYN: erasure -> truncated FRM there only;
//     - a phase switch at round 12, ann_lead 3 (tree depth + 1, the minimum);
//     - exact latch windows (WIN 0).
//   The burst controller sends full 64-B SYNs: the burst seq lives in payload
//   byte 53 (paper layout), so an 18-B LVDS SYN cannot carry it -- a spec gap.
`timescale 1ns/1ps
module tb_qlink_tree;
    import qlink_pkg::*;
    import qlink_tree_pkg::*;
    `include "tb_util.svh"

    localparam int NH = 2, NCH = 8, NC = NH * NCH, UPL = 8, NL = 17, NLINE = 17;
    localparam int RC = 520, WIN = 0, UP_D = 12, UP_B = 8, R = 4;
    localparam int SYN_B = 18, FRMB0 = 16;               // SYN / FRM lengths (frame = bytes 8..15)
    localparam int T_LV    = 5 + lvds_beats(64) + 3;     // LVDS occupancy of a 64-B SYN (+ tail)
    localparam int D_START = 5 + lvds_beats(64);         // hub -> ctrl START = ctrl cal_d
    localparam int R_START = 4, N_PH0 = 8, LAST = 26;    // phase 1 from round 12
    localparam int FAULT_G = 3, FAULT_N = 5;             // hub 0 ctrl 3 drops every 5th SYN
    localparam int BURST_G = 15;                         // hub 1 ctrl 7 sends 2 64-B SYNs
    function automatic int syn_b(int g); return g == BURST_G ? 64 : SYN_B; endfunction
    // (xsim evaluated rline()/d_syn()-style calls -- a function calling another,
    //  or a ternary on a loop variable -- wrongly inside trow()'s argument list;
    //  such fields go through a local first. Plain hu()/rf()/hd() calls are fine.)

    // ---- the "compiler"
    function automatic int cs (int i);        return 10  + 8*i;        endfunction // ctrl SYN launch
    function automatic int hu (int h, int k); return 120 + 8*h + 16*k; endfunction // hub up relaunch
    localparam int BAR = 270;                                                      // root barrier
    // hub 1's FRMs leave before the barrier, late enough for hub 1's RX walker.
    // FIT RULE for the compiler: a latch row occupies the RX walker from its first
    // window to its last close (a burst row: until its last record); no other
    // latch window may open in that span, plus ~3 cycles per row in between
    // (TX rows too -- both walkers read one list).
    function automatic int rf (int h, int i); return h ? 184 + 8*i : 280 + 8*i; endfunction // root FRM
    function automatic int hd (int i);        return 360 + 8*i;        endfunction // hub FRM relaunch
    function automatic int d_frm(int i);      return 5 + lvds_beats(FRMB0 + i); endfunction

    function automatic logic [63:0] trow(input int tk, input bit rx, input int rt,
            input int s, input int d, input int ln, input int lane, input bit fw, input int bu = 0);
        return 64'(tk) | (64'(lane)<<16) | (64'(rx)<<21) | (64'(rt)<<22)
             | (64'(s)<<24) | (64'(d)<<32) | (64'(bu)<<40) | (64'(ln)<<42) | (64'(fw)<<52);
    endfunction
    // syndrome events of (round, src, burst seq); the frame folds seq 0
    function automatic logic [63:0] evs(input int r, input int src, input int seq);
        logic [PAYLOAD_BITS-1:0] p = syn_payload(32'(r) ^ {8'(src), 24'd0}, 4'(seq), 4'd1);
        return p[63:0];
    endfunction
    // the ring line l holds (src, seq): hub 1's last two lines are the burst
    function automatic logic [63:0] ev_line(input int r, input int l);
        return l < 15 ? evs(r, l + 1, 0) : evs(r, 16, l - 15);
    endfunction

    // table rows sorted by tick (both walkers read the same list)
    typedef logic [63:0] rows_t [32];
    function automatic void sort_rows(ref rows_t t, input int n);
        for (int a = 1; a < n; a++)
            for (int b = a; b > 0 && t[b-1][15:0] > t[b][15:0]; b--) begin
                logic [63:0] x = t[b]; t[b] = t[b-1]; t[b-1] = x;
            end
    endfunction

    logic clk = 0, rstn = 0, sched_en = 0, start_req = 0;
    always #1.6 clk = ~clk;

    // ================= root =================
    logic [63:0]  rt_ram [256];
    logic [7:0]   r_txa, r_rxa, r_cfa;  logic [63:0] r_txd_ram, r_rxd_ram, r_cfd_ram;
    always_ff @(posedge clk) begin
        r_txd_ram <= rt_ram[r_txa]; r_rxd_ram <= rt_ram[r_rxa]; r_cfd_ram <= rt_ram[r_cfa];
    end
    logic [NH-1:0]        r_rxv, r_rdy;  logic [NH-1:0][511:0] r_rxd;
    logic                 r_txv, r_bc;   logic [4:0] r_lane;  logic [511:0] r_txd;
    logic [31:0]          r_round;  logic [15:0] r_tick;  logic r_run;  logic [7:0] r_ph;

    qlink_root_node #(.NLANE(NH), .NL(NL), .R(R), .T_REC(UP_B)) root (
        .clk, .rstn, .clr(1'b0), .sched_en, .start_req, .cal_valid(1'b1),
        .round_cycles(16'(RC)), .cal_d(16'(UP_D)), .win(8'(WIN)), .prog_len(8'd2),
        .start_lead(8'(R_START)), .ann_lead(8'd3),
        .tx_ra(r_txa), .rx_ra(r_rxa), .cf_ra(r_cfa),
        .tx_rd(r_txd_ram), .rx_rd(r_rxd_ram), .cf_rd(r_cfd_ram),
        .rx_valid(r_rxv), .rx_data(r_rxd), .tx_ready(r_rdy),
        .tx_v(r_txv), .tx_bcast(r_bc), .tx_lane(r_lane), .tx_data(r_txd),
        .round(r_round), .tick(r_tick), .running(r_run), .cur_phase(r_ph));

    // ================= per-controller results, flat (g = 8*hub + i) =================
    logic [31:0] c_round [NC];  logic [15:0] c_tick [NC];  logic [7:0] c_ph [NC];
    logic [63:0] c_frame [NC];  logic [31:0] c_frnd [NC];  logic c_ftr [NC];
    logic [31:0] c_audit [NC], c_miss [NC], c_drop [NC], c_latch [NC], c_coll [NC];
    int          len_bad [NC];
    // per hub
    logic [31:0] h_round [NH];  logic [15:0] h_tick [NH];  logic [7:0] h_ph [NH];
    logic [31:0] h_audit [NH], h_miss [NH], h_latch [NH], h_launch [NH];
    int          h_idle [NH], up_coll [NH], bc_busy;
    logic        hold20 = 1'b0;           // round 20: hold root lane 1 + hub 0 child 0 busy

    genvar gh, gi;
    generate for (gh = 0; gh < NH; gh++) begin : hb
        // ---- uplink: UP_D cycles each way, one record per UP_B-cycle slot
        logic         dn_v [UP_D], up_v [UP_D];
        logic [511:0] dn_d [UP_D], up_d [UP_D];
        logic [3:0]   dn_busy, up_busy;
        logic         txv, idle, run, nr, bar;  logic [1:0] rtype;  logic [9:0] line;
        logic [4:0]   lane;  logic [511:0] txd;  logic [15:0] bytes;
        wire dn_go = r_txv && (r_bc || r_lane == 5'(gh));
        wire up_go = txv && lane == 5'(UPL);
        assign r_rdy[gh] = dn_busy == 0 && !(gh == 1 && hold20);
        always_ff @(posedge clk) begin
            if (!rstn) begin dn_busy <= 0; up_busy <= 0; end
            else begin
                dn_busy <= dn_go ? 4'(UP_B - 1) : (dn_busy != 0 ? dn_busy - 1 : 0);
                up_busy <= up_go ? 4'(UP_B - 1) : (up_busy != 0 ? up_busy - 1 : 0);
                if ((dn_go && dn_busy != 0) || (up_go && up_busy != 0)) up_coll[gh]++;
            end
            dn_v[0] <= dn_go;  dn_d[0] <= r_txd;
            up_v[0] <= up_go;  up_d[0] <= txd;
            for (int k = 1; k < UP_D; k++) begin
                dn_v[k] <= dn_v[k-1]; dn_d[k] <= dn_d[k-1];
                up_v[k] <= up_v[k-1]; up_d[k] <= up_d[k-1];
            end
        end
        assign r_rxv[gh] = up_v[UP_D-1];
        assign r_rxd[gh] = up_d[UP_D-1];

        // ---- hub
        logic [63:0]  ram [256];
        logic [7:0]   txa, rxa, cfa;  logic [63:0] txr, rxr, cfr;
        always_ff @(posedge clk) begin txr <= ram[txa]; rxr <= ram[rxa]; cfr <= ram[cfa]; end
        logic [NCH-1:0]        ch_v, ch_rdy;
        logic [NCH-1:0][511:0] ch_d;
        logic [NCH-1:0][15:0]  ch_b, ch_fb;
        logic         ctlv;  logic [511:0] ctld;  logic [15:0] ctlb;

        qlink_hub #(.NCHILD(NCH), .UPLINK_LANE(UPL), .NLINE(NLINE), .T_REC(T_LV)) hub (
            .clk, .rstn, .clr(1'b0), .sched_en, .master(1'b0), .start_req(1'b0), .cal_valid(1'b1),
            .round_cycles(16'(RC)), .cal_d(16'(UP_D)), .fault_syn_n(16'd0), .fault_frm_n(16'd0),
            .win(8'(WIN)), .prog_len(8'd2), .start_lead(8'd0), .ann_lead(8'd0),
            .tx_ra(txa), .rx_ra(rxa), .cf_ra(cfa), .tx_rd(txr), .rx_rd(rxr), .cf_rd(cfr),
            .ch_valid(ch_v), .ch_data(ch_d), .ch_bytes(ch_b), .ch_frm_bytes(ch_fb),
            .pa_valid(dn_v[UP_D-1]), .pa_data(dn_d[UP_D-1]),
            .ch_ready(ch_rdy), .up_ready(up_busy == 0),
            .tx_v(txv), .tx_idle(idle), .tx_rtype(rtype), .tx_line(line),
            .tx_lane(lane), .tx_data(txd), .tx_bytes(bytes),
            .ctl_v(ctlv), .ctl_data(ctld), .ctl_bytes(ctlb),
            .round(h_round[gh]), .tick(h_tick[gh]), .new_round(nr), .running(run), .barrier(bar),
            .pc());

        assign h_ph[gh]     = hub.cur_phase;
        assign h_audit[gh]  = hub.port.c_hdr_bad + hub.port.c_unsched + hub.port.c_late +
                              hub.port.c_cal_stale + hub.port.c_resync + hub.port.c_phase_late +
                              hub.port.c_slip + hub.port.c_skip + hub.port.c_lock_err +
                              (hub.port.c_start_rx != 1);
        assign h_miss[gh]   = hub.port.c_row_miss;
        assign h_latch[gh]  = hub.port.c_latch;
        assign h_launch[gh] = hub.port.c_launch;
        initial begin h_idle[gh] = 0; up_coll[gh] = 0; end
        always @(posedge clk) if (r_run && idle) h_idle[gh]++;

        // ---- hub table: child latches, up relaunches, root FRMs in, FRMs down
        initial begin
            rows_t t;  int n = 0;
            for (int a = 0; a < 256; a++) ram[a] = '0;
            for (int i = 0; i < NCH; i++) begin  // child i -> line i (the burst: lines 7, 8)
                automatic int sb = syn_b(8*gh + i);
                automatic int tk = cs(i) + 5 + lvds_beats(sb) - UP_D;
                t[n++] = trow(tk, 1, RT_SYN, 8*gh + i + 1, 0, i, i, 1, (8*gh + i == BURST_G) ? 1 : 0);
            end
            for (int k = 0; k < NCH; k++)        // line k up (the burst row relaunches 7, 8)
                t[n++] = trow(hu(gh, k), 0, RT_SYN, 8*gh + k + 1, 0, k, UPL, 0,
                              (8*gh + k == BURST_G) ? 1 : 0);
            for (int i = 0; i < NCH; i++)        // root's FRM for child i -> line 9+i
                t[n++] = trow(rf(gh, i), 1, RT_FRM, 0, 8*gh + i + 1, 9 + i, UPL, 1);
            for (int i = 0; i < NCH; i++)        // ... down to child i
                t[n++] = trow(hd(i), 0, RT_FRM, 0, 8*gh + i + 1, 9 + i, i, 0);
            sort_rows(t, n);
            for (int a = 0; a < n; a++) ram[a] = t[a];
            ram[128] = 64'(n) << 16;
            ram[144] = 64'(N_PH0) << 32;
        end

        // ---- 8 controllers
        for (gi = 0; gi < NCH; gi++) begin : ch
            localparam int G = 8*gh + gi;
            logic [63:0]  ram [256];
            logic [7:0]   txa, rxa, cfa;  logic [63:0] txr, rxr, cfr;
            always_ff @(posedge clk) begin txr <= ram[txa]; rxr <= ram[rxa]; cfr <= ram[cfa]; end

            logic         dv;  logic [511:0] dd;  logic [15:0] db;   // hub -> ctrl (delivered)
            logic         sv, sbusy, dbusy;  logic [511:0] sd;      // ctrl SYN launch
            logic [31:0]  cd, cu;

            qlink_phy_lvds down (
                .clk, .rstn, .tx_start((txv && lane == 5'(gi)) || ctlv),
                .tx_bytes(ctlv ? ctlb : bytes), .tx_data(ctlv ? ctld : txd),
                .rx_win_open(1'b1), .rx_valid(dv), .rx_data(dd), .rx_bytes(db), .busy(dbusy),
                .c_dropped(), .c_collide(cd));
            qlink_phy_lvds up (
                .clk, .rstn, .tx_start(sv), .tx_bytes(16'(syn_b(G))), .tx_data(sd),
                .rx_win_open(1'b1), .rx_valid(ch_v[gi]), .rx_data(ch_d[gi]), .rx_bytes(ch_b[gi]),
                .busy(sbusy), .c_dropped(), .c_collide(cu));
            assign ch_fb[gi]  = 16'(FRMB0 + gi);
            assign ch_rdy[gi] = !dbusy && !(gh == 0 && gi == 0 && hold20);
            assign c_coll[G]  = cd + cu;

            qlink_ctrl_node node (
                .clk, .rstn, .clr(1'b0), .sched_en, .cal_valid(1'b1),
                .round_cycles(16'(RC)), .cal_d(16'(D_START)),
                .fault_syn_n(G == FAULT_G ? 16'(FAULT_N) : 16'd0),
                .win(8'(WIN)), .prog_len(8'd2),
                .tx_ra(txa), .rx_ra(rxa), .cf_ra(cfa), .tx_rd(txr), .rx_rd(rxr), .cf_rd(cfr),
                .rx_valid(dv), .rx_data(dd), .tx_ready(!sbusy), .tx_v(sv), .tx_data(sd),
                .round(c_round[G]), .tick(c_tick[G]), .running(), .cur_phase(c_ph[G]),
                .frame(c_frame[G]), .frame_round(c_frnd[G]), .frame_trunc(c_ftr[G]));

            assign c_audit[G] = node.port.c_hdr_bad + node.port.c_unsched + node.port.c_late +
                                node.port.c_cal_stale + node.port.c_resync + node.port.c_phase_late +
                                node.port.c_slip + node.port.c_skip + node.port.c_lock_err +
                                (node.port.c_start_rx != 1);
            assign c_miss[G]  = node.port.c_row_miss;
            assign c_drop[G]  = node.port.c_dropped;
            assign c_latch[G] = node.port.c_latch;

            // every record arrives at its type's length: START 64, ANN 17, FRM its own
            initial len_bad[G] = 0;
            always @(posedge clk) if (dv) begin
                if (dd[3:0] == TYPE_CTL ? db != (dd[7:4] == CTL_START ? 16'd64 : 16'd17)
                                        : db != 16'(FRMB0 + gi)) len_bad[G]++;
            end

            // its table: launch its SYN (the burst controller: 2), latch its FRM
            initial begin
                for (int a = 0; a < 256; a++) ram[a] = '0;
                ram[0]   = trow(cs(gi), 0, RT_SYN, G + 1, 0, 0, 0, 0, G == BURST_G ? 1 : 0);
                ram[1]   = trow(hd(gi) + d_frm(gi) - D_START, 1, RT_FRM, 0, G + 1, 0, 0, 0);
                ram[128] = 64'd2 << 16;
                ram[144] = 64'(N_PH0) << 32;
            end
        end
    end endgenerate

    // ================= monitors =================
    int n_time_bad = 0, n_phase_bad = 0, n_frm_bad = 0;
    int nfrm [NC], ntrunc [NC];  logic [31:0] last_fr [NC];  logic [63:0] acc [NC];
    always @(posedge clk) if (r_run) begin
        for (int h = 0; h < NH; h++) begin
            if (h_round[h] !== r_round || h_tick[h] !== r_tick) n_time_bad++;
            if (h_ph[h] !== r_ph) n_phase_bad++;
        end
        for (int g = 0; g < NC; g++) begin
            if (c_round[g] !== r_round || c_tick[g] !== r_tick) n_time_bad++;
            if (c_ph[g] !== r_ph) n_phase_bad++;
        end
    end
    // a broadcast never goes out while one of its links is busy. Round 20, ticks
    // 0..59: root lane 1 and hub 0's child 0 link are held busy across the
    // round's CTL_ANN (normally sent near tick 0) -- both must wait, not collide.
    int ann20_root = -1, ann20_hub0 = -1;
    initial bc_busy = 0;
    always @(posedge clk) begin
        if (r_txv && r_bc && !(&r_rdy)) bc_busy++;
        if (hb[0].ctlv && !(&hb[0].ch_rdy)) bc_busy++;
        if (r_round == 20 && r_txv && r_bc && ann20_root < 0)  ann20_root  = r_tick;
        if (r_round == 20 && hb[0].ctlv && ann20_hub0 < 0)     ann20_hub0  = r_tick;
    end
    initial begin
        wait (r_round == 20);
        hold20 = 1'b1;
        wait (r_round == 20 && r_tick == 60);
        hold20 = 1'b0;
    end

    // each new FRM at controller g: the expected round; frame == XOR so far, or,
    // if it arrived truncated, unchanged. Hub 1's FRMs leave before the barrier:
    // rounds 0 (nothing closed yet), R_START, R_START+1, ...
    always @(posedge clk) for (int g = 0; g < NC; g++)
        if (c_frnd[g] != last_fr[g] || (nfrm[g] == 0 && c_ftr[g])) begin
            automatic bit late = g >= NCH;
            automatic int want = nfrm[g] == 0 ? (late ? 0 : R_START)
                               : last_fr[g] == 0 ? R_START : last_fr[g] + 1;
            automatic logic [63:0] e = c_ftr[g] ? acc[g] : acc[g] ^ evs(c_frnd[g], g + 1, 0);
            if (c_ftr[g]) ntrunc[g]++;
            if (c_frame[g] !== e || c_frnd[g] != want) n_frm_bad++;
            acc[g] = e; last_fr[g] = c_frnd[g]; nfrm[g]++;
        end

    initial begin
        rows_t t;  int n = 0;
        for (int i = 0; i < 256; i++) rt_ram[i] = '0;
        for (int g = 0; g < NC; g++) begin nfrm[g] = 0; ntrunc[g] = 0; last_fr[g] = 0; acc[g] = '0; end

        // root line of hub h's record k = 8h + k (hub 1's burst row covers 15, 16).
        // (A function call as a trow() argument here came out wrong in xsim.)
        // root: hub h's 8 records off lane h (hub 1's burst as one burst row),
        // barrier, one FRM per controller on its hub's lane (line = its seq-0 line)
        for (int h = 0; h < NH; h++)
            for (int k = 0; k < NCH; k++)
                t[n++] = trow(hu(h, k), 1, RT_SYN, 8*h + k + 1, 0, 8*h + k, h, 0,
                              (8*h + k == BURST_G) ? 1 : 0);
        for (int h = 0; h < NH; h++)
            for (int i = 0; i < NCH; i++)
                t[n++] = trow(rf(h, i), 0, RT_FRM, 0, 8*h + i + 1, 8*h + i, h, 0);
        sort_rows(t, n);
        for (int a = 0; a < n; a++) rt_ram[a] = t[a];
        rt_ram[128] = 64'(BAR) | (64'(n) << 16) | (64'h1_FFFF << 32);
        rt_ram[144] = 64'(N_PH0) << 32;

        repeat (4) @(posedge clk); rstn = 1; sched_en = 1;
        repeat (4) @(posedge clk); start_req = 1; @(posedge clk); start_req = 0;

        wait (r_round == LAST);   // (xsim: a cast in a wait expression never re-evaluates)
        repeat (2) @(posedge clk);

        begin
            automatic int rounds = LAST - R_START, nd = c_drop[FAULT_G];
            automatic int audit = root.port.c_hdr_bad + root.port.c_unsched + root.port.c_late +
                                  root.port.c_cal_stale + root.port.c_phase_late + root.ring.c_late;
            automatic int other = 0, lb = 0, coll = 0, late_tr = 1;
            for (int h = 0; h < NH; h++) audit += h_audit[h];
            for (int g = 0; g < NC; g++) begin
                audit += c_audit[g];  lb += len_bad[g];  coll += c_coll[g];
                if (g != FAULT_G) other += c_drop[g] + c_miss[g] + (g >= NCH ? 0 : ntrunc[g]);
                if (g >= NCH && ntrunc[g] != 1) late_tr = 0;
            end

            check_u32("all 19 nodes share (round, tick) every running cycle", n_time_bad, 0);
            check_u32("all 19 nodes in the same phase every running cycle",  n_phase_bad, 0);
            check_u32("phase 1 in force at the end",   {24'd0, r_ph}, 32'd1);
            check_u32("every port's audit counters 0", audit, 0);
            check_u32("no LVDS collision",             coll, 0);
            check_u32("no uplink collision",           up_coll[0] + up_coll[1], 0);
            check_u32("no broadcast while a link is busy", bc_busy, 0);
            check    ("round 20: root ANN waited for lane 1", ann20_root >= 60, 1'b1);
            check    ("round 20: hub 0 ANN waited for child 0", ann20_hub0 >= 60, 1'b1);
            check_u32("every LVDS record at its type's length", lb, 0);

            check_u32("ctrl 3 dropped one SYN in 5",   nd, rounds / FAULT_N);
            check_u32("hub 0: one row miss per drop",  h_miss[0], nd);
            check_u32("hub 0: one idle up-slot per drop", h_idle[0], nd);
            check_u32("hub 1: no miss, no idle slot",  h_miss[1] + h_idle[1], 0);
            check_u32("root: one row miss per drop",   root.port.c_row_miss, nd);
            check_u32("root: one erasure per drop",    root.ring.c_erased, nd);
            check_u32("root: other rounds complete",   root.ring.c_complete, rounds - nd);
            check_u32("ctrl 3: one truncated FRM per drop", ntrunc[FAULT_G], nd);
            check_u32("hub 1 ctrls: only their first FRM (round 0) truncated", late_tr, 1);
            check_u32("others: no drop, miss or truncated FRM", other, 0);

            check_u32("hub 0: 16 latched per round, minus drops", h_latch[0], 16 * rounds - nd);
            check_u32("hub 0: 16 launched per round",  h_launch[0], 16 * rounds);
            check_u32("hub 1: 17 latched per round (burst of 2)", h_latch[1], 17 * rounds);
            check_u32("hub 1: 17 launched per round (burst of 2)", h_launch[1], 17 * rounds);
            check_u32("root: 17 latched per round, minus drops", root.port.c_latch, 17 * rounds - nd);
            check_u32("root: 16 FRMs launched per round", root.port.c_launch, 16 * rounds);
            check_u32("phase switches: root",          root.port.c_phase_sw, 2);
            check_u32("phase switches: ctrl 12",       hb[1].ch[4].node.port.c_phase_sw, 2);
        end
        begin automatic bit ok = 1;
            for (int g = 0; g < NC; g++) if (nfrm[g] != LAST - R_START) ok = 0;
            check("every controller got one FRM per round", ok, 1'b1);
        end
        check_u32("every FRM: expected round, frame == XOR of own events (kept if truncated)",
                  n_frm_bad, 0);
        begin automatic bit ok = 1;
            for (int r = LAST - R + 1; r < LAST; r++) begin
                for (int l = 0; l < NL; l++)
                    if (root.ring.valid[r % R][l] && root.ring.ev[r % R][l] !== ev_line(r, l)) ok = 0;
                if ((root.ring.valid[r % R] | 17'(1 << FAULT_G)) !== 17'h1_FFFF) ok = 0;
            end
            check("root ring == generator (17 lines, burst seq 1 at line 16), last R-1 rounds", ok, 1'b1);
        end
        tb_finish("tb_qlink_tree");
    end
    initial begin #400000 $display("  FAIL TIMEOUT tb_qlink_tree"); $finish; end
endmodule
