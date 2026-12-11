/**
 * Coyote Example 17: QLINK
 *
 * Coyote-side wrapper around the portable QLink cores. Everything
 * Coyote-specific lives HERE; the cores (qlink_link_tx/rx, qlink_port,
 * qlink_root, qlink_endpoint, qlink_tick_cal, qlink_pkg) stay free of Coyote
 * types so they copy verbatim into a bare RFSoC project.
 *
 * Record (QLink paper §5.5, 64 B): {FLAGS,TYPE} SRC DST PHASE ROUND, 52 B
 * payload, CRC-32. Types: SYN=1, FRM=2, CTL=4 (FUS=3 reserved).
 *
 * TWO WAYS TO RUN
 *
 *   Scheduled (CTRL.SCHED): the paper's time-triggered network on one lane.
 *     The node's timetable (host-loaded, two-cycle-read RAM) says what leaves
 *     and what lands at each tick of the round. CTRL.MASTER makes this node
 *     the root: it owns time, sends START, closes the barrier and sends one
 *     FRM per controller per round. A follower (controller) loads its time
 *     from START and stays locked to the root's FRM arrivals. See qlink_port.
 *
 *   Bench (CTRL.RUN / CTRL.ECHO): the unscheduled latency tools kept from
 *     before. RUN sends SYN at INTERVAL and measures RTT on the echo; ECHO
 *     reflects every SYN back as an FRM. Use these for the raw link one-way.
 *
 *   Both: TICK probes are always echoed. The echo carries the echoing side's
 *     measured turnaround, so one-way D = (RTT - turn) / 2 needs no constant.
 *
 * Every record is committed only after its CRC checks (link_rx rx_ok). Good
 * records cross from the recovered RX clock to the TX clock through two
 * handshakes used alternately, so back-to-back burst records both make it;
 * the TX clock is where the round runs, so arrival time is read there.
 *
 * =========================================================================
 * CLOCK DOMAINS
 *   aclk         400 MHz       AXI4-Lite CSRs, table RAM write port
 *   qlink_tx_clk 390.625 MHz   round/tick, timetable, arbiter, root,
 *                              endpoint, TICK, bench generator
 *   qlink_rx_clk 390.625 MHz   link_rx and the per-class counters
 *                              (RECOVERED from the peer)
 * Configuration registers are static while CTRL.SCHED is set; the table RAM
 * is written only while scheduling is off (the paper's rule: tables are
 * host-written while the node is quiescent).
 * =========================================================================
 *
 * Register map (host CSR index = byte offset / 8):
 *   0  CTRL        RW  bit0 run, bit1 arm, bit2 clear, bit3 echo,
 *                      bit4 sched, bit5 master
 *   1  STATUS      RO  bit0 channel_up, bits[4:1] PHY debug, bit5 link_up
 *   2  N_ROUNDS    RW  bench rounds (0 = free-run)
 *   3  INTERVAL    RW  bench tx_clk cycles between rounds
 *   4  TX_FRAMES   5 TX_DROPPED  6 RX_FRAMES  7 RX_ERRORS
 *   8  RX_MISMATCH     SYN payload (or bench FRM echo) != expected content
 *   9  LAST_ROUND  10 LAST_TYPE  11 RTT_CYCLES  12 LOOPBACK  13 SCRATCH
 *   14 CAL_CTRL    W bit0 trigger, bit1 retrain_clear; R bit0 valid,
 *                  bit1 retrain_sticky, bits[3:2] state, bit4 tick_req
 *   15 CAL_D       16 CAL_D_SHADOW  17 RETRAIN_CNT
 *   18 RX_SYN  19 RX_FRM  20 RX_FUS  21 RX_CTL   (CRC-good records)
 *   22 RX_CDC_DROP     good records lost crossing to the TX clock
 *   23 SCHED_CTRL  W bit0 START (master), bit1 clear table hash
 *   24 ROUND_CYCLES RW tx_clk cycles per round (391 = 1.001 us)
 *   25 WIN         RW latch window, +-cycles around the expected arrival
 *   26 PROG_CFG    RW [7:0] program length, [15:8] START lead (rounds),
 *                     [23:16] announcement lead (rounds)
 *   27 FENCE_CFG   RW [15:0] fence tick (0 = off), [31:16] allowed staleness
 *   28 FAULT       RW [15:0] drop every Nth SYN launch, [31:16] every Nth FRM
 *   29 TBL_HASH    RO XOR of rotl(data, addr%64) ^ {8{addr}} over RAM writes
 *   32 CUR_ROUND   33 PHASE_STATE [7:0] cur, [15:8] pending, [16] pending
 *                     valid, [17] running, [31:24] previous phase
 *   34 PEND_R0     35 PHASE_START
 *   36 S_LAUNCH    37 S_LATE      38 S_LATCH     39 S_UNSCHED
 *   40 S_HDR_BAD   41 S_ROW_MISS  42 S_CAL_STALE 43 S_DROPPED
 *   44 PHASE_SW    45 START_RX    46 LOCK_SLIP   47 LOCK_SKIP  48 LOCK_ERR
 *   49 B_ROUNDS    50 B_ERASED    51 B_STALE     52 B_COMPLETE 53 B_FLAGGED
 *   54 F_COMMIT    55 F_OLD       56 F_TRUNC     57 FENCE_OK   58 FENCE_MISS
 *   59 FENCE_LAST_MISS  60 HELD_ROUND
 *   61 LOOP_LAST   62 LOOP_MIN    63 LOOP_MAX    64 LOOP_SUM   65 LOOP_CNT
 *   66 RESYNC      67 PHASE_LATE  68 FRAME_LO
 *   256..511 table RAM, write-only (layout in qlink_pkg.sv)
 */

import qlink_pkg::*;
import qlink_round_pkg::*;

// =========================================================================
// Parameters
// =========================================================================
localparam int T_REC     = 17;   // cycles between back-to-back records on the wire
localparam int CTL_GUARD = 24;   // free wire a CTL record needs
localparam int NL        = 8;    // root slot lines

localparam integer N_REGS        = 32;               // writable flops
localparam integer ADDR_LSB      = $clog2(AXIL_DATA_BITS/8);
localparam integer ADDR_MSB      = 9;                // 512 CSR indices
localparam integer AXI_ADDR_BITS = ADDR_LSB + ADDR_MSB;

localparam integer REG_CTRL        = 0;
localparam integer REG_STATUS      = 1;
localparam integer REG_N_ROUNDS    = 2;
localparam integer REG_INTERVAL    = 3;
localparam integer REG_TX_FRAMES   = 4;
localparam integer REG_TX_DROPPED  = 5;
localparam integer REG_RX_FRAMES   = 6;
localparam integer REG_RX_ERRORS   = 7;
localparam integer REG_RX_MISMATCH = 8;
localparam integer REG_LAST_ROUND  = 9;
localparam integer REG_LAST_TYPE   = 10;
localparam integer REG_RTT_CYCLES  = 11;
localparam integer REG_LOOPBACK    = 12;
localparam integer REG_SCRATCH0    = 13;
localparam integer REG_CAL_CTRL    = 14;
localparam integer REG_CAL_D       = 15;
localparam integer REG_CAL_D_SHDW  = 16;
localparam integer REG_RETRAIN_CNT = 17;
localparam integer REG_RX_SYN      = 18;
localparam integer REG_RX_FRM      = 19;
localparam integer REG_RX_FUS      = 20;
localparam integer REG_RX_CTL      = 21;
localparam integer REG_RX_CDC_DROP = 22;
localparam integer REG_SCHED_CTRL  = 23;
localparam integer REG_ROUND_CYC   = 24;
localparam integer REG_WIN         = 25;
localparam integer REG_PROG_CFG    = 26;
localparam integer REG_FENCE_CFG   = 27;
localparam integer REG_FAULT       = 28;
localparam integer REG_TBL_HASH    = 29;
localparam integer REG_TS_BASE     = 32;   // CSR 32 + (k - TS_SCHED0) = tsnap field k

// tclk snapshot fields (32 bits each).
localparam int TS_TXF = 0, TS_TXD = 1, TS_CALD = 2, TS_CALS = 3, TS_CALB = 4,
               TS_MISM = 5, TS_LROUND = 6, TS_LTYPE = 7, TS_RTT = 8,
               TS_SCHED0 = 9,          // first field mapped at CSR 32
               TS_ROUND = 9, TS_PHST = 10, TS_PENDR0 = 11, TS_PHSTART = 12,
               TS_LAUNCH = 13, TS_LATE = 14, TS_LATCH = 15, TS_UNSCHED = 16,
               TS_HDRBAD = 17, TS_ROWMISS = 18, TS_CALSTALE = 19, TS_DROPPED = 20,
               TS_PHSW = 21, TS_STARTRX = 22, TS_SLIP = 23, TS_SKIP = 24,
               TS_LOCKERR = 25, TS_BROUNDS = 26, TS_BERASED = 27, TS_BSTALE = 28,
               TS_BCOMPL = 29, TS_BFLAG = 30, TS_FCOMMIT = 31, TS_FOLD = 32,
               TS_FTRUNC = 33, TS_FOK = 34, TS_FMISS = 35, TS_FLASTMISS = 36,
               TS_HELD = 37, TS_LLAST = 38, TS_LMIN = 39, TS_LMAX = 40,
               TS_LSUM = 41, TS_LCNT = 42, TS_RESYNC = 43, TS_PHLATE = 44,
               TS_FRAME = 45;
localparam int N_TS       = 46;
localparam int TSNAP_BITS = N_TS * 32;

// rclk snapshot fields.
localparam int RS_FRAMES = 0, RS_ERRORS = 1, RS_SYN = 2, RS_FRM = 3, RS_FUS = 4,
               RS_CTL = 5, RS_CDROP = 6;
localparam int N_RS       = 7;
localparam int RSNAP_BITS = N_RS * 32;

localparam int ARR_BITS = 32 + 32 + PAYLOAD_BITS;   // {hdr, round, payload}

// =========================================================================
// Declarations -- aclk domain
// =========================================================================
logic [AXI_ADDR_BITS-1:0]              axi_awaddr, axi_araddr;
logic                                  axi_awready, axi_arready, axi_wready;
logic                                  axi_bvalid, axi_rvalid, aw_en;
logic [1:0]                            axi_bresp, axi_rresp;
logic [AXIL_DATA_BITS-1:0]             axi_rdata;
logic [N_REGS-1:0][AXIL_DATA_BITS-1:0] ctrl_reg;
logic                                  ctrl_reg_wren, ctrl_reg_rden;

// Read views of the counter snapshots: just the handshake outputs, which hold
// steady between transfers. No registered re-copy -- the host reads one 32-bit
// field at a time, so a consistent full-width latch buys nothing.
wire [RSNAP_BITS-1:0] rsnap_a;
wire [TSNAP_BITS-1:0] tsnap_a;

logic        channel_up_q;
logic        retrain_sticky_a;
logic [31:0] retrain_count_a;
logic        trigger_cal_pulse_a, retrain_clear_pulse_a;
logic        start_pulse_a, hash_clr_pulse_a;

logic        tbl_we_a;
logic [7:0]  tbl_wa_a;
logic [63:0] tbl_wd_a;
logic [63:0] tbl_hash_a;

function automatic logic [31:0] rs(input int k);
    return rsnap_a[k*32 +: 32];
endfunction
function automatic logic [31:0] ts(input int k);
    return tsnap_a[k*32 +: 32];
endfunction
wire [31:0] calb_a = tsnap_a[TS_CALB*32 +: 32];

wire tclk  = qlink_tx_clk;
wire rclk  = qlink_rx_clk;
// Local TX reset: the shell's synchronised reset re-registered twice, so the
// high-fanout reset net is driven by plain flops the tools can replicate.
(* max_fanout = 128 *) logic [1:0] trst_q;
always_ff @(posedge qlink_tx_clk) trst_q <= {trst_q[0], qlink_tx_rstn};
wire trstn = trst_q[1];
wire rrstn = qlink_rx_rstn;

wire run       = ctrl_reg[REG_CTRL][0];
wire arm       = ctrl_reg[REG_CTRL][1];
wire clr       = ctrl_reg[REG_CTRL][2];
wire echo_mode = ctrl_reg[REG_CTRL][3];
wire sched     = ctrl_reg[REG_CTRL][4];
wire master    = ctrl_reg[REG_CTRL][5];

// Quasi-static; qlink_gty_wrapper synchronises it and resets the GT on change.
assign qlink_loopback_sel = ctrl_reg[REG_LOOPBACK][2:0];

wire [ADDR_MSB-1:0] wr_idx = axi_awaddr[ADDR_LSB+:ADDR_MSB];
wire [ADDR_MSB-1:0] rd_idx = axi_araddr[ADDR_LSB+:ADDR_MSB];
wire wr_tbl     = wr_idx[8];
wire wr_allowed = !wr_tbl && (
                  (wr_idx == REG_CTRL)      || (wr_idx == REG_N_ROUNDS) ||
                  (wr_idx == REG_INTERVAL)  || (wr_idx == REG_LOOPBACK) ||
                  (wr_idx == REG_SCRATCH0)  || (wr_idx == REG_CAL_CTRL) ||
                  (wr_idx == REG_SCHED_CTRL)|| (wr_idx == REG_ROUND_CYC) ||
                  (wr_idx == REG_WIN)       || (wr_idx == REG_PROG_CFG) ||
                  (wr_idx == REG_FENCE_CFG) || (wr_idx == REG_FAULT));

// channel_up is already synchronised into aclk by qlink_gty_wrapper.
wire link_up_a = aurora_channel_up;

// Static configuration, crossed as one vector.
localparam int CFG_BITS = 16 + 8 + 24 + 32 + 32;
wire [CFG_BITS-1:0] cfg_a = {ctrl_reg[REG_FAULT][31:0], ctrl_reg[REG_FENCE_CFG][31:0],
                             ctrl_reg[REG_PROG_CFG][23:0], ctrl_reg[REG_WIN][7:0],
                             ctrl_reg[REG_ROUND_CYC][15:0]};

// =========================================================================
// Declarations -- qlink_tx_clk domain
// =========================================================================
logic [31:0]             phy_tx_data;
logic                    phy_tx_valid, phy_tx_last, phy_tx_ready;
logic [31:0]             phy_tx_hdr, phy_tx_cks;
logic                    tx_idle_t;

logic [3:0]              tx_type_t, tx_flags_t;
logic [7:0]              tx_src_t, tx_dst_t, tx_phase_t;
logic [31:0]             tx_round_t;
logic [PAYLOAD_BITS-1:0] tx_payload_t;
logic                    tx_valid_t;
logic [31:0]             tx_frames, tx_dropped;

logic                    run_t, clr_t, echo_t, link_up_t, sched_t, master_t, arm_t, unused_t;
logic [31:0]             n_rounds_t, interval_t;
logic [CFG_BITS-1:0]     cfg_t;
wire  [15:0]             round_cycles_t = cfg_t[15:0];
wire  [7:0]              win_t          = cfg_t[23:16];
wire  [7:0]              prog_len_t     = cfg_t[31:24];
wire  [7:0]              start_lead_t   = cfg_t[39:32];
wire  [7:0]              ann_lead_t     = cfg_t[47:40];
wire  [15:0]             fence_tick_t   = cfg_t[63:48];
wire  [15:0]             fence_s_t      = cfg_t[79:64];
wire  [15:0]             fault_syn_t    = cfg_t[95:80];
wire  [15:0]             fault_frm_t    = cfg_t[111:96];

logic [31:0]             cyc_cnt;
logic [31:0]             gen_timer, gen_round;
logic [31:0]             t_start, rtt_cycles;
logic                    t_start_v;

// Arrivals (CRC-good records in tclk).
logic                    arr_v0, arr_v1;
logic [ARR_BITS-1:0]     arr_d0, arr_d1;
logic                    arr_valid;
logic [ARR_BITS-1:0]     arr_d;
wire  [31:0]             arr_hdr     = arr_d[ARR_BITS-1 -: 32];
wire  [31:0]             arr_round   = arr_d[PAYLOAD_BITS +: 32];
wire  [PAYLOAD_BITS-1:0] arr_payload = arr_d[PAYLOAD_BITS-1:0];
wire  [3:0]              arr_type    = arr_hdr[3:0];
wire  [3:0]              arr_flags   = arr_hdr[7:4];
wire  [7:0]              arr_src     = arr_hdr[15:8];
wire  [7:0]              arr_dst     = arr_hdr[23:16];
wire  [7:0]              arr_phase   = arr_hdr[31:24];
wire                     arr_probe   = arr_valid && arr_type == TYPE_CTL && arr_flags == CTL_TICK_PROBE;
wire                     arr_techo   = arr_valid && arr_type == TYPE_CTL && arr_flags == CTL_TICK_ECHO;
wire                     arr_data    = arr_valid && (arr_type == TYPE_SYN || arr_type == TYPE_FRM);

// Bench echo (reflector).
logic                    echo_pend;
logic [31:0]             echo_round;
logic [PAYLOAD_BITS-1:0] echo_payload;

// Checker.
logic [31:0]             rx_mismatch, last_round;
logic [3:0]              last_type;

// TICK.
logic                    trigger_cal_t, start_pulse_t;
logic                    retrain_sticky_t;
logic                    tx_tick_req_t, tx_tick_fire_t;
logic [31:0]             cal_d_active_t, cal_d_shadow_t;
logic                    cal_valid_t;
logic [1:0]              cal_state_dbg_t;
logic                    tick_echo_pending_t;
logic [31:0]             tick_echo_cycle_t, tick_echo_t0;

// Port.
logic [7:0]              tx_ra, rx_ra, cf_ra;
logic [63:0]             tx_rd, rx_rd, cf_rd;
logic [31:0]             p_round;
logic [15:0]             p_tick;
logic                    p_new_round, p_running, p_pend_v, p_phase_sw, p_barrier;
logic [7:0]              p_cur_phase, p_prev_phase, p_pend_phase;
logic [31:0]             p_phase_start, p_pend_r0, p_exp_mask;
logic                    launch_req, launch_ack, ctl_ok, start_tx_req, start_tx_ack;
logic                    ann_tx_req;
logic [7:0]              ann_phase;
logic [31:0]             ann_r0;
logic [1:0]              l_rtype;
logic [7:0]              l_src, l_dst;
logic [9:0]              l_line;
logic [3:0]              l_seq, l_count;
logic                    lat_valid;
logic [1:0]              lat_rtype;
logic [9:0]              lat_line;
logic [31:0]             c_launch, c_late, c_latch, c_unsched, c_hdr_bad, c_row_miss,
                         c_cal_stale, c_dropped, c_phase_sw, c_start_rx, c_slip, c_skip,
                         c_lock_err, c_resync, c_phase_late;

// Root.
logic [63:0]             frm_frame;
logic                    frm_trunc;
logic [31:0]             frm_round;
logic [31:0]             b_rounds, b_erased, b_complete, b_stale, b_flagged;

// Endpoint.
logic [63:0]             ep_frame, ep_outcome;
logic                    ep_held_v;
logic [31:0]             ep_held_round;
logic [31:0]             f_commit, f_old, f_trunc, f_ok, f_miss, f_last_miss;
logic [31:0]             l_last, l_min, l_max, l_sum, l_cnt;

// Arbiter selections.
logic                    sel_launch, sel_techo, sel_start, sel_ann, sel_probe, sel_becho, sel_gen;

// =========================================================================
// Declarations -- qlink_rx_clk domain
// =========================================================================
logic [31:0]             phy_rx_data;
logic                    phy_rx_valid, phy_rx_eof, phy_rx_err, phy_rx_sof;
logic [31:0]             phy_rx_hdr, phy_rx_cks;

logic                    rx_valid, rx_bad, rx_ok;
logic [3:0]              rx_type, rx_flags;
logic [7:0]              rx_src, rx_dst, rx_phase;
logic [31:0]             rx_round;
logic [PAYLOAD_BITS-1:0] rx_payload;
logic [31:0]             rx_frames, rx_errors;
logic [31:0]             rx_syn_r, rx_frm_r, rx_fus_r, rx_ctl_r, rx_cdrop_r;
logic                    arm_r, clr_r, link_up_r;
logic                    pp_r, cdc_busy0, cdc_busy1;

// =========================================================================
// AXI4-Lite slave (canonical Coyote structure).
// =========================================================================
assign ctrl_reg_wren = axi_wready && axi_ctrl.wvalid && axi_awready && axi_ctrl.awvalid;
assign ctrl_reg_rden = axi_arready && axi_ctrl.arvalid && !axi_rvalid;

always_ff @(posedge aclk) begin
    if (!aresetn) ctrl_reg <= '0;
    else if (ctrl_reg_wren && wr_allowed)
        for (int i = 0; i < (AXIL_DATA_BITS/8); i++)
            if (axi_ctrl.wstrb[i])
                ctrl_reg[wr_idx[4:0]][(i*8)+:8] <= axi_ctrl.wdata[(i*8)+:8];
end

always_ff @(posedge aclk) begin
    if (!aresetn) axi_rdata <= '0;
    else if (ctrl_reg_rden) begin
        if (rd_idx >= REG_TS_BASE && rd_idx < REG_TS_BASE + (N_TS - TS_SCHED0))
            axi_rdata <= {32'b0, ts(int'(rd_idx) - REG_TS_BASE + TS_SCHED0)};
        else case (rd_idx)
            REG_STATUS:      axi_rdata <= {58'b0, link_up_a, aurora_lane_up, aurora_channel_up};
            REG_TX_FRAMES:   axi_rdata <= {32'b0, ts(TS_TXF)};
            REG_TX_DROPPED:  axi_rdata <= {32'b0, ts(TS_TXD)};
            REG_RX_FRAMES:   axi_rdata <= {32'b0, rs(RS_FRAMES)};
            REG_RX_ERRORS:   axi_rdata <= {32'b0, rs(RS_ERRORS)};
            REG_RX_MISMATCH: axi_rdata <= {32'b0, ts(TS_MISM)};
            REG_LAST_ROUND:  axi_rdata <= {32'b0, ts(TS_LROUND)};
            REG_LAST_TYPE:   axi_rdata <= {32'b0, ts(TS_LTYPE)};
            REG_RTT_CYCLES:  axi_rdata <= {32'b0, ts(TS_RTT)};
            // Reads return status; the written pulse bits are not echoed.
            REG_CAL_CTRL:    axi_rdata <= {59'b0, calb_a[4:2], retrain_sticky_a, calb_a[0]};
            REG_CAL_D:       axi_rdata <= {32'b0, ts(TS_CALD)};
            REG_CAL_D_SHDW:  axi_rdata <= {32'b0, ts(TS_CALS)};
            REG_RETRAIN_CNT: axi_rdata <= {32'b0, retrain_count_a};
            REG_RX_SYN:      axi_rdata <= {32'b0, rs(RS_SYN)};
            REG_RX_FRM:      axi_rdata <= {32'b0, rs(RS_FRM)};
            REG_RX_FUS:      axi_rdata <= {32'b0, rs(RS_FUS)};
            REG_RX_CTL:      axi_rdata <= {32'b0, rs(RS_CTL)};
            REG_RX_CDC_DROP: axi_rdata <= {32'b0, rs(RS_CDROP)};
            REG_SCHED_CTRL:  axi_rdata <= '0;
            REG_TBL_HASH:    axi_rdata <= tbl_hash_a;
            default:         axi_rdata <= (rd_idx < N_REGS) ? ctrl_reg[rd_idx[4:0]] : '0;
        endcase
    end
end

assign axi_ctrl.awready = axi_awready;
assign axi_ctrl.arready = axi_arready;
assign axi_ctrl.wready  = axi_wready;
assign axi_ctrl.bvalid  = axi_bvalid;
assign axi_ctrl.bresp   = axi_bresp;
assign axi_ctrl.rdata   = axi_rdata;
assign axi_ctrl.rvalid  = axi_rvalid;
assign axi_ctrl.rresp   = axi_rresp;

always_ff @(posedge aclk) begin
    if (!aresetn) begin
        axi_awready <= 1'b0; axi_awaddr <= '0; aw_en <= 1'b1;
    end else if (!axi_awready && axi_ctrl.awvalid && axi_ctrl.wvalid && aw_en) begin
        axi_awready <= 1'b1; aw_en <= 1'b0;
        axi_awaddr  <= axi_ctrl.awaddr[AXI_ADDR_BITS-1:0];
    end else if (axi_ctrl.bready && axi_bvalid) begin
        aw_en <= 1'b1; axi_awready <= 1'b0;
    end else axi_awready <= 1'b0;
end

always_ff @(posedge aclk) begin
    if (!aresetn) axi_wready <= 1'b0;
    else axi_wready <= (!axi_wready && axi_ctrl.wvalid && axi_ctrl.awvalid && aw_en);
end

always_ff @(posedge aclk) begin
    if (!aresetn) begin
        axi_bvalid <= 1'b0; axi_bresp <= 2'b00;
    end else if (axi_awready && axi_ctrl.awvalid && !axi_bvalid && axi_wready && axi_ctrl.wvalid) begin
        axi_bvalid <= 1'b1; axi_bresp <= 2'b00;
    end else if (axi_ctrl.bready && axi_bvalid) axi_bvalid <= 1'b0;
end

always_ff @(posedge aclk) begin
    if (!aresetn) begin
        axi_arready <= 1'b0; axi_araddr <= '0;
    end else if (!axi_arready && axi_ctrl.arvalid) begin
        axi_arready <= 1'b1; axi_araddr <= axi_ctrl.araddr[AXI_ADDR_BITS-1:0];
    end else axi_arready <= 1'b0;
end

always_ff @(posedge aclk) begin
    if (!aresetn) begin
        axi_rvalid <= 1'b0; axi_rresp <= 2'b00;
    end else if (axi_arready && axi_ctrl.arvalid && !axi_rvalid) begin
        axi_rvalid <= 1'b1; axi_rresp <= 2'b00;
    end else if (axi_rvalid && axi_ctrl.rready) axi_rvalid <= 1'b0;
end

// =========================================================================
// Write pulses (aclk): CAL_CTRL bit0 trigger, bit1 retrain_clear;
// SCHED_CTRL bit0 START, bit1 hash clear.
// =========================================================================
wire wr_any       = ctrl_reg_wren && !wr_tbl && axi_ctrl.wstrb[0];
wire cal_ctrl_wr  = wr_any && (wr_idx == REG_CAL_CTRL);
wire sched_ctl_wr = wr_any && (wr_idx == REG_SCHED_CTRL);
always_ff @(posedge aclk) begin
    if (!aresetn) begin
        trigger_cal_pulse_a   <= 1'b0;
        retrain_clear_pulse_a <= 1'b0;
        start_pulse_a         <= 1'b0;
        hash_clr_pulse_a      <= 1'b0;
    end else begin
        trigger_cal_pulse_a   <= cal_ctrl_wr  && axi_ctrl.wdata[0];
        retrain_clear_pulse_a <= cal_ctrl_wr  && axi_ctrl.wdata[1];
        start_pulse_a         <= sched_ctl_wr && axi_ctrl.wdata[0];
        hash_clr_pulse_a      <= sched_ctl_wr && axi_ctrl.wdata[1];
    end
end

// =========================================================================
// Retrain detect (aclk). A falling edge on channel_up means the GT
// re-locked, possibly on a different latency; the sticky bit invalidates
// the calibration until the host clears it and TICK re-measures.
// =========================================================================
always_ff @(posedge aclk) begin
    if (!aresetn) begin
        channel_up_q     <= 1'b0;
        retrain_sticky_a <= 1'b0;
        retrain_count_a  <= '0;
    end else begin
        channel_up_q <= aurora_channel_up;
        if (channel_up_q && !aurora_channel_up) begin
            retrain_sticky_a <= 1'b1;
            retrain_count_a  <= retrain_count_a + 32'd1;
        end else if (retrain_clear_pulse_a) begin
            retrain_sticky_a <= 1'b0;
        end
    end
end

// =========================================================================
// Table RAM: written from aclk, three read copies in tclk (TX walker, RX
// walker, phase prefetch). Block RAM, so the two clocks never meet in
// fabric logic. Registered address and data: data two cycles after the
// address is presented.
// =========================================================================
always_ff @(posedge aclk) begin
    tbl_we_a <= ctrl_reg_wren && wr_tbl;
    tbl_wa_a <= wr_idx[7:0];
    tbl_wd_a <= axi_ctrl.wdata;
end

function automatic logic [63:0] rotl64(input logic [63:0] d, input logic [5:0] n);
    return (d << n) | (d >> (7'd64 - {1'b0, n}));
endfunction

always_ff @(posedge aclk) begin
    if (!aresetn || hash_clr_pulse_a) tbl_hash_a <= '0;
    else if (tbl_we_a)
        tbl_hash_a <= tbl_hash_a ^ rotl64(tbl_wd_a, tbl_wa_a[5:0]) ^ {8{tbl_wa_a}};
end

(* ram_style = "block" *) logic [63:0] tbl_tx [256];
(* ram_style = "block" *) logic [63:0] tbl_rx [256];
(* ram_style = "block" *) logic [63:0] tbl_cf [256];

always_ff @(posedge aclk) if (tbl_we_a) tbl_tx[tbl_wa_a] <= tbl_wd_a;
always_ff @(posedge aclk) if (tbl_we_a) tbl_rx[tbl_wa_a] <= tbl_wd_a;
always_ff @(posedge aclk) if (tbl_we_a) tbl_cf[tbl_wa_a] <= tbl_wd_a;
always_ff @(posedge tclk) tx_rd <= tbl_tx[tx_ra];
always_ff @(posedge tclk) rx_rd <= tbl_rx[rx_ra];
always_ff @(posedge tclk) cf_rd <= tbl_cf[cf_ra];

// =========================================================================
// Crossings: aclk -> GT domains
// =========================================================================
xpm_cdc_array_single #(.DEST_SYNC_FF(4), .SRC_INPUT_REG(1), .WIDTH(8))
    inst_ctrl_tx (.src_clk(aclk),
                  .src_in({arm, master, sched, link_up_a, echo_mode, clr, run, 1'b0}),
                  .dest_clk(tclk),
                  .dest_out({arm_t, master_t, sched_t, link_up_t, echo_t, clr_t, run_t, unused_t}));

xpm_cdc_array_single #(.DEST_SYNC_FF(4), .SRC_INPUT_REG(1), .WIDTH(32))
    inst_nrnd_tx (.src_clk(aclk), .src_in(ctrl_reg[REG_N_ROUNDS][31:0]),
                  .dest_clk(tclk), .dest_out(n_rounds_t));

xpm_cdc_array_single #(.DEST_SYNC_FF(4), .SRC_INPUT_REG(1), .WIDTH(32))
    inst_intv_tx (.src_clk(aclk), .src_in(ctrl_reg[REG_INTERVAL][31:0]),
                  .dest_clk(tclk), .dest_out(interval_t));

// Static configuration: synchronised, then re-registered locally (the sync
// flops are fixed in place; a plain register can be replicated near its users).
logic [CFG_BITS-1:0] cfg_s;
xpm_cdc_array_single #(.DEST_SYNC_FF(4), .SRC_INPUT_REG(1), .WIDTH(CFG_BITS))
    inst_cfg_tx (.src_clk(aclk), .src_in(cfg_a),
                 .dest_clk(tclk), .dest_out(cfg_s));
always_ff @(posedge tclk) cfg_t <= cfg_s;

xpm_cdc_array_single #(.DEST_SYNC_FF(4), .SRC_INPUT_REG(1), .WIDTH(3))
    inst_ctrl_rx (.src_clk(aclk), .src_in({link_up_a, clr, arm}),
                  .dest_clk(rclk), .dest_out({link_up_r, clr_r, arm_r}));

xpm_cdc_single #(.DEST_SYNC_FF(4), .SRC_INPUT_REG(1))
    inst_retr_tx (.src_clk(aclk), .src_in(retrain_sticky_a),
                  .dest_clk(tclk), .dest_out(retrain_sticky_t));

qlink_cdc_event #(.WIDTH(1)) inst_trig_cdc (
    .src_clk(aclk), .src_rstn(aresetn), .src_valid(trigger_cal_pulse_a),
    .src_data(1'b0), .src_busy(), .src_accept(),
    .dest_clk(tclk), .dest_valid(trigger_cal_t), .dest_data()
);

qlink_cdc_event #(.WIDTH(1)) inst_start_cdc (
    .src_clk(aclk), .src_rstn(aresetn), .src_valid(start_pulse_a),
    .src_data(1'b0), .src_busy(), .src_accept(),
    .dest_clk(tclk), .dest_valid(start_pulse_t), .dest_data()
);

// =========================================================================
// Crossings: GT domains -> aclk. Counters and status travel as free-running
// snapshots (src_valid held high): one handshake per domain, and the values
// in one snapshot are mutually consistent. While a GT domain is in reset its
// snapshot stops updating.
// =========================================================================
logic [RSNAP_BITS-1:0] rsnap_r, rsnap_x;
logic [TSNAP_BITS-1:0] tsnap_t, tsnap_x;
logic                  rsnap_v, tsnap_v;

always_comb begin
    rsnap_r = '0;
    rsnap_r[RS_FRAMES*32 +: 32] = rx_frames;
    rsnap_r[RS_ERRORS*32 +: 32] = rx_errors;
    rsnap_r[RS_SYN   *32 +: 32] = rx_syn_r;
    rsnap_r[RS_FRM   *32 +: 32] = rx_frm_r;
    rsnap_r[RS_FUS   *32 +: 32] = rx_fus_r;
    rsnap_r[RS_CTL   *32 +: 32] = rx_ctl_r;
    rsnap_r[RS_CDROP *32 +: 32] = rx_cdrop_r;
end

always_comb begin
    tsnap_t = '0;
    tsnap_t[TS_TXF      *32 +: 32] = tx_frames;
    tsnap_t[TS_TXD      *32 +: 32] = tx_dropped;
    tsnap_t[TS_CALD     *32 +: 32] = cal_d_active_t;
    tsnap_t[TS_CALS     *32 +: 32] = cal_d_shadow_t;
    tsnap_t[TS_CALB     *32 +: 32] = {27'd0, tx_tick_req_t, cal_state_dbg_t, 1'b0, cal_valid_t};
    tsnap_t[TS_MISM     *32 +: 32] = rx_mismatch;
    tsnap_t[TS_LROUND   *32 +: 32] = last_round;
    tsnap_t[TS_LTYPE    *32 +: 32] = {28'd0, last_type};
    tsnap_t[TS_RTT      *32 +: 32] = rtt_cycles;
    tsnap_t[TS_ROUND    *32 +: 32] = p_round;
    tsnap_t[TS_PHST     *32 +: 32] = {p_prev_phase, 6'd0, p_running, p_pend_v,
                                      p_pend_phase, p_cur_phase};
    tsnap_t[TS_PENDR0   *32 +: 32] = p_pend_r0;
    tsnap_t[TS_PHSTART  *32 +: 32] = p_phase_start;
    tsnap_t[TS_LAUNCH   *32 +: 32] = c_launch;
    tsnap_t[TS_LATE     *32 +: 32] = c_late;
    tsnap_t[TS_LATCH    *32 +: 32] = c_latch;
    tsnap_t[TS_UNSCHED  *32 +: 32] = c_unsched;
    tsnap_t[TS_HDRBAD   *32 +: 32] = c_hdr_bad;
    tsnap_t[TS_ROWMISS  *32 +: 32] = c_row_miss;
    tsnap_t[TS_CALSTALE *32 +: 32] = c_cal_stale;
    tsnap_t[TS_DROPPED  *32 +: 32] = c_dropped;
    tsnap_t[TS_PHSW     *32 +: 32] = c_phase_sw;
    tsnap_t[TS_STARTRX  *32 +: 32] = c_start_rx;
    tsnap_t[TS_SLIP     *32 +: 32] = c_slip;
    tsnap_t[TS_SKIP     *32 +: 32] = c_skip;
    tsnap_t[TS_LOCKERR  *32 +: 32] = c_lock_err;
    tsnap_t[TS_BROUNDS  *32 +: 32] = b_rounds;
    tsnap_t[TS_BERASED  *32 +: 32] = b_erased;
    tsnap_t[TS_BSTALE   *32 +: 32] = b_stale;
    tsnap_t[TS_BCOMPL   *32 +: 32] = b_complete;
    tsnap_t[TS_BFLAG    *32 +: 32] = b_flagged;
    tsnap_t[TS_FCOMMIT  *32 +: 32] = f_commit;
    tsnap_t[TS_FOLD     *32 +: 32] = f_old;
    tsnap_t[TS_FTRUNC   *32 +: 32] = f_trunc;
    tsnap_t[TS_FOK      *32 +: 32] = f_ok;
    tsnap_t[TS_FMISS    *32 +: 32] = f_miss;
    tsnap_t[TS_FLASTMISS*32 +: 32] = f_last_miss;
    tsnap_t[TS_HELD     *32 +: 32] = ep_held_round;
    tsnap_t[TS_LLAST    *32 +: 32] = l_last;
    tsnap_t[TS_LMIN     *32 +: 32] = l_min;
    tsnap_t[TS_LMAX     *32 +: 32] = l_max;
    tsnap_t[TS_LSUM     *32 +: 32] = l_sum;
    tsnap_t[TS_LCNT     *32 +: 32] = l_cnt;
    tsnap_t[TS_RESYNC   *32 +: 32] = c_resync;
    tsnap_t[TS_PHLATE   *32 +: 32] = c_phase_late;
    tsnap_t[TS_FRAME    *32 +: 32] = ep_frame[31:0];
end

qlink_cdc_event #(.WIDTH(RSNAP_BITS)) inst_rsnap (
    .src_clk(rclk), .src_rstn(rrstn), .src_valid(1'b1), .src_data(rsnap_r),
    .src_busy(), .src_accept(),
    .dest_clk(aclk), .dest_valid(rsnap_v), .dest_data(rsnap_x)
);

// xpm_cdc_handshake carries at most 1024 bits, so the tclk snapshot crosses
// in two halves. Each half is internally consistent.
localparam int TS_HALF = TSNAP_BITS / 2;
logic tsnap_v1;
logic [TS_HALF-1:0] tsnap_x1;
qlink_cdc_event #(.WIDTH(TS_HALF)) inst_tsnap0 (
    .src_clk(tclk), .src_rstn(trstn), .src_valid(1'b1), .src_data(tsnap_t[TS_HALF-1:0]),
    .src_busy(), .src_accept(),
    .dest_clk(aclk), .dest_valid(tsnap_v), .dest_data(tsnap_x[TS_HALF-1:0])
);
qlink_cdc_event #(.WIDTH(TS_HALF)) inst_tsnap1 (
    .src_clk(tclk), .src_rstn(trstn), .src_valid(1'b1), .src_data(tsnap_t[TSNAP_BITS-1:TS_HALF]),
    .src_busy(), .src_accept(),
    .dest_clk(aclk), .dest_valid(tsnap_v1), .dest_data(tsnap_x1)
);

assign rsnap_a = rsnap_x;
assign tsnap_a = {tsnap_x1, tsnap_x[TS_HALF-1:0]};

// =========================================================================
// RX side (rclk): per-class counters on CRC-good records, and the crossing
// of every good record to tclk. Two handshakes alternate so two records
// back to back (one burst) both cross; a record whose handshake is still
// busy is dropped and counted, never queued.
// =========================================================================
always_ff @(posedge rclk) begin
    if (!rrstn || !arm_r || clr_r) begin
        rx_syn_r <= '0;
        rx_frm_r <= '0;
        rx_fus_r <= '0;
        rx_ctl_r <= '0;
    end else if (rx_ok) begin
        case (rx_type)
            TYPE_SYN: rx_syn_r <= rx_syn_r + 32'd1;
            TYPE_FRM: rx_frm_r <= rx_frm_r + 32'd1;
            TYPE_FUS: rx_fus_r <= rx_fus_r + 32'd1;
            TYPE_CTL: rx_ctl_r <= rx_ctl_r + 32'd1;
            default:  ;
        endcase
    end
end

wire [ARR_BITS-1:0] rx_word = {rx_phase, rx_dst, rx_src, rx_flags, rx_type, rx_round, rx_payload};

always_ff @(posedge rclk) begin
    if (!rrstn || clr_r) begin
        pp_r       <= 1'b0;
        rx_cdrop_r <= '0;
    end else if (rx_ok) begin
        pp_r <= !pp_r;
        if (pp_r ? cdc_busy1 : cdc_busy0) rx_cdrop_r <= rx_cdrop_r + 32'd1;
    end
end

qlink_cdc_event #(.WIDTH(ARR_BITS)) inst_arr0 (
    .src_clk(rclk), .src_rstn(rrstn), .src_valid(rx_ok && !pp_r), .src_data(rx_word),
    .src_busy(cdc_busy0), .src_accept(),
    .dest_clk(tclk), .dest_valid(arr_v0), .dest_data(arr_d0)
);

qlink_cdc_event #(.WIDTH(ARR_BITS)) inst_arr1 (
    .src_clk(rclk), .src_rstn(rrstn), .src_valid(rx_ok && pp_r), .src_data(rx_word),
    .src_busy(cdc_busy1), .src_accept(),
    .dest_clk(tclk), .dest_valid(arr_v1), .dest_data(arr_d1)
);

assign arr_valid = arr_v0 || arr_v1;
assign arr_d     = arr_v1 ? arr_d1 : arr_d0;

// =========================================================================
// TX clock: free-running cycle counter
// =========================================================================
always_ff @(posedge tclk) begin
    if (!trstn) cyc_cnt <= '0;
    else        cyc_cnt <= cyc_cnt + 32'd1;
end

// =========================================================================
// TICK calibration (tclk). A probe owed back is echoed with the turnaround
// this side measured, from the probe's arrival to the echo's launch.
// =========================================================================
qlink_tick_cal #(.T_TIMEOUT(1024)) inst_tick_cal (
    .clk           (tclk),
    .rstn          (trstn),
    .cur_cycle     (cyc_cnt),
    .trigger_cal   (trigger_cal_t),
    // Not scheduling: commit now. Scheduling: commit at a phase switch, so
    // a re-measured delay never moves a window in the middle of a phase.
    .round_boundary(!p_running || p_phase_sw),
    .retrain_sticky(retrain_sticky_t),
    .tx_tick_req   (tx_tick_req_t),
    .tx_tick_fire  (tx_tick_fire_t),
    .tx_tick_cycle (),
    .rx_echo_valid (arr_techo),
    .rx_echo_cycle (arr_round),
    .rx_echo_turn  (arr_payload[31:0]),
    .cal_d_active  (cal_d_active_t),
    .cal_d_shadow  (cal_d_shadow_t),
    .cal_valid     (cal_valid_t),
    .cal_state_dbg (cal_state_dbg_t)
);

always_ff @(posedge tclk) begin
    if (!trstn) begin
        tick_echo_pending_t <= 1'b0;
        tick_echo_cycle_t   <= '0;
        tick_echo_t0        <= '0;
    end else begin
        if (sel_techo) tick_echo_pending_t <= 1'b0;
        if (arr_probe) begin
            tick_echo_pending_t <= 1'b1;
            tick_echo_cycle_t   <= arr_round;
            tick_echo_t0        <= cyc_cnt;
        end
    end
end

// =========================================================================
// Scheduled network: port (time, timetable), root, endpoint
// =========================================================================
qlink_port #(.T_REC(T_REC), .CTL_GUARD(CTL_GUARD)) inst_port (
    .clk(tclk), .rstn(trstn), .clr(clr_t),
    .sched_en(sched_t && link_up_t), .master(master_t),
    .round_cycles(round_cycles_t), .win(win_t), .prog_len(prog_len_t),
    .start_lead(start_lead_t), .ann_lead(ann_lead_t),
    .fault_syn_n(fault_syn_t), .fault_frm_n(fault_frm_t),
    .cal_valid(cal_valid_t), .cal_d(cal_d_active_t[15:0]),
    .start_req(start_pulse_t),
    .tx_ra(tx_ra), .tx_rd(tx_rd), .rx_ra(rx_ra), .rx_rd(rx_rd),
    .cf_ra(cf_ra), .cf_rd(cf_rd),
    .round(p_round), .tick(p_tick), .new_round(p_new_round), .running(p_running),
    .cur_phase(p_cur_phase), .prev_phase(p_prev_phase), .phase_start(p_phase_start),
    .pend_v(p_pend_v), .pend_phase(p_pend_phase), .pend_r0(p_pend_r0),
    .phase_sw(p_phase_sw), .barrier(p_barrier), .exp_mask(p_exp_mask),
    .launch_req(launch_req), .l_rtype(l_rtype), .l_src(l_src), .l_dst(l_dst),
    .l_line(l_line), .l_seq(l_seq), .l_count(l_count), .launch_ack(launch_ack),
    .ctl_ok(ctl_ok), .start_tx_req(start_tx_req), .start_tx_ack(start_tx_ack),
    .ann_tx_req(ann_tx_req), .ann_tx_ack(sel_ann), .ann_phase(ann_phase), .ann_r0(ann_r0),
    .arr_valid(arr_valid), .arr_type(arr_type), .arr_flags(arr_flags),
    .arr_src(arr_src), .arr_dst(arr_dst), .arr_phase(arr_phase),
    .arr_round(arr_round), .arr_payload(arr_payload),
    .lat_valid(lat_valid), .lat_rtype(lat_rtype), .lat_line(lat_line),
    .c_launch(c_launch), .c_late(c_late), .c_latch(c_latch), .c_unsched(c_unsched),
    .c_hdr_bad(c_hdr_bad), .c_row_miss(c_row_miss), .c_cal_stale(c_cal_stale),
    .c_dropped(c_dropped), .c_phase_sw(c_phase_sw), .c_start_rx(c_start_rx),
    .c_slip(c_slip), .c_skip(c_skip), .c_lock_err(c_lock_err), .c_resync(c_resync),
    .c_phase_late(c_phase_late)
);

qlink_root #(.NL(NL)) inst_root (
    .clk(tclk), .rstn(trstn), .clr(clr_t), .sched_en(sched_t),
    .round(p_round),
    .lat_syn(lat_valid && lat_rtype == RT_SYN), .lat_line(lat_line),
    .lat_round(arr_round), .lat_flags(arr_flags), .lat_events(arr_payload[63:0]),
    .barrier(p_barrier), .exp_mask(p_exp_mask),
    .frm_line(l_line), .frm_frame(frm_frame), .frm_trunc(frm_trunc), .frm_round(frm_round),
    .c_rounds(b_rounds), .c_erased(b_erased), .c_complete(b_complete),
    .c_stale(b_stale), .c_flagged(b_flagged)
);

qlink_endpoint inst_ep (
    .clk(tclk), .rstn(trstn), .clr(clr_t), .sched_en(sched_t),
    .running(p_running), .new_round(p_new_round), .round(p_round), .tick(p_tick),
    .cyc(cyc_cnt), .fence_tick(fence_tick_t), .fence_s(fence_s_t),
    .syn_launch(sel_launch && l_rtype == RT_SYN && l_seq == 0),
    .lat_frm(lat_valid && lat_rtype == RT_FRM), .frm_round(arr_round),
    .frm_trunc(|(arr_flags & FLAG_TRUNC)),
    .frm_frames(arr_payload[63:0]), .frm_outcomes(arr_payload[127:64]),
    .frame_reg(ep_frame), .outcome_reg(ep_outcome),
    .held_v(ep_held_v), .held_round(ep_held_round),
    .c_commit(f_commit), .c_old(f_old), .c_trunc(f_trunc),
    .c_fence_ok(f_ok), .c_fence_miss(f_miss), .c_last_miss(f_last_miss),
    .c_loop_last(l_last), .c_loop_min(l_min), .c_loop_max(l_max),
    .c_loop_sum(l_sum), .c_loop_cnt(l_cnt)
);

// Phase in force for a round: the current phase from its start, the
// previous one before it (the FRM of r0-1 still belongs to the old phase).
function automatic logic [7:0] phase_of(input logic [31:0] r);
    return round_geq(r, p_phase_start) ? p_cur_phase : p_prev_phase;
endfunction

// FRM payload: frames and outcomes (none without a decoder). The phase
// announcement travels in its own CTL_ANN record (below), not in the FRM.
wire [PAYLOAD_BITS-1:0] frm_payload = {288'd0, 64'd0, frm_frame};

// START payload: the first phase's r0 and this record's launch time.
wire [PAYLOAD_BITS-1:0] start_payload = start_pl(p_pend_r0, p_round, p_tick);

// =========================================================================
// Bench: SYN generator (RUN) and reflector (ECHO)
// =========================================================================
wire tick_probe_go = tx_tick_req_t && !echo_t;
wire gen_go        = run_t && !echo_t && link_up_t &&
                     (n_rounds_t == 0 || gen_round < n_rounds_t);
wire gen_due       = gen_go && (gen_timer >= interval_t);

always_ff @(posedge tclk) begin
    if (!trstn || !run_t) begin
        gen_timer <= '0;
        gen_round <= '0;
    end else if (sel_gen) begin
        gen_timer <= '0;
        gen_round <= gen_round + 32'd1;
    end else if (gen_go && !gen_due) begin
        gen_timer <= gen_timer + 32'd1;
    end
end

// Reflector: every bench SYN comes back as an FRM with the same round and
// payload. Not while scheduling: there the timetable owns the wire.
always_ff @(posedge tclk) begin
    if (!trstn || !echo_t) begin
        echo_pend    <= 1'b0;
        echo_round   <= '0;
        echo_payload <= '0;
    end else begin
        if (sel_becho) echo_pend <= 1'b0;
        if (arr_valid && arr_type == TYPE_SYN && !sched_t) begin
            echo_pend    <= 1'b1;
            echo_round   <= arr_round;
            echo_payload <= arr_payload;
        end
    end
end

// =========================================================================
// TX arbitration (tclk). One record per free cycle of link_tx, in order:
//   1. a scheduled launch (the deadline path)       -- never waits on CTL
//   2. TICK echo   \
//   3. START        \ CTL: gap-fill only (ctl_ok)
//   4. ANN (master) /  (once per round: next phase or current-phase report)
//   5. TICK probe  /
//   6. bench FRM echo
//   7. bench SYN
// =========================================================================
wire tx_free = tx_idle_t && !tx_valid_t;

always_comb begin
    sel_launch = 1'b0; sel_techo = 1'b0; sel_start = 1'b0; sel_ann = 1'b0;
    sel_probe  = 1'b0; sel_becho = 1'b0; sel_gen   = 1'b0;
    if (tx_free) begin
        if (launch_req)                               sel_launch = 1'b1;
        else if (tick_echo_pending_t && ctl_ok)       sel_techo  = 1'b1;
        else if (master_t && start_tx_req && ctl_ok)  sel_start  = 1'b1;
        else if (master_t && ann_tx_req && ctl_ok)    sel_ann    = 1'b1;
        else if (tick_probe_go && ctl_ok)             sel_probe  = 1'b1;
        else if (echo_t && echo_pend)                 sel_becho  = 1'b1;
        else if (gen_due && !sched_t)                 sel_gen    = 1'b1;
    end
end

assign launch_ack     = sel_launch;
assign start_tx_ack   = sel_start;
// Combinational so qlink_tick_cal latches the same cyc_cnt this edge
// writes into the probe's ROUND.
assign tx_tick_fire_t = sel_probe;

always_ff @(posedge tclk) begin
    if (!trstn) begin
        tx_valid_t   <= 1'b0;
        tx_type_t    <= TYPE_SYN;
        tx_flags_t   <= '0;
        tx_src_t     <= '0;
        tx_dst_t     <= '0;
        tx_phase_t   <= '0;
        tx_round_t   <= '0;
        tx_payload_t <= '0;
    end else begin
        tx_valid_t <= 1'b0;
        if (sel_launch) begin
            tx_valid_t <= 1'b1;
            tx_src_t   <= l_src;
            tx_dst_t   <= l_dst;
            if (l_rtype == RT_SYN) begin
                tx_type_t    <= TYPE_SYN;
                tx_flags_t   <= (l_seq == l_count - 4'd1) ? FLAG_LAST : 4'h0;
                tx_round_t   <= p_round;
                tx_phase_t   <= p_cur_phase;
                tx_payload_t <= syn_payload(p_round, l_seq, l_count);
            end else begin
                tx_type_t    <= TYPE_FRM;
                tx_flags_t   <= frm_trunc ? FLAG_TRUNC : 4'h0;
                tx_round_t   <= frm_round;
                tx_phase_t   <= phase_of(frm_round);
                tx_payload_t <= frm_payload;
            end
        end else if (sel_techo) begin
            tx_valid_t   <= 1'b1;
            tx_type_t    <= TYPE_CTL;
            tx_flags_t   <= CTL_TICK_ECHO;
            tx_src_t     <= '0; tx_dst_t <= '0; tx_phase_t <= '0;
            tx_round_t   <= tick_echo_cycle_t;
            tx_payload_t <= {384'd0, cyc_cnt - tick_echo_t0};
        end else if (sel_start) begin
            tx_valid_t   <= 1'b1;
            tx_type_t    <= TYPE_CTL;
            tx_flags_t   <= CTL_START;
            tx_src_t     <= '0; tx_dst_t <= '0; tx_phase_t <= '0;
            tx_round_t   <= p_round;
            tx_payload_t <= start_payload;
        end else if (sel_ann) begin
            tx_valid_t   <= 1'b1;
            tx_type_t    <= TYPE_CTL;
            tx_flags_t   <= CTL_ANN;
            tx_src_t     <= '0; tx_dst_t <= '0; tx_phase_t <= '0;
            tx_round_t   <= p_round;
            tx_payload_t <= ann_pl(ann_phase, ann_r0);
        end else if (sel_probe) begin
            tx_valid_t   <= 1'b1;
            tx_type_t    <= TYPE_CTL;
            tx_flags_t   <= CTL_TICK_PROBE;
            tx_src_t     <= '0; tx_dst_t <= '0; tx_phase_t <= '0;
            tx_round_t   <= cyc_cnt;
            tx_payload_t <= '0;
        end else if (sel_becho) begin
            tx_valid_t   <= 1'b1;
            tx_type_t    <= TYPE_FRM;
            tx_flags_t   <= '0;
            tx_src_t     <= '0; tx_dst_t <= '0; tx_phase_t <= '0;
            tx_round_t   <= echo_round;
            tx_payload_t <= echo_payload;
        end else if (sel_gen) begin
            tx_valid_t   <= 1'b1;
            tx_type_t    <= TYPE_SYN;
            tx_flags_t   <= FLAG_LAST;
            tx_src_t     <= '0; tx_dst_t <= '0; tx_phase_t <= '0;
            tx_round_t   <= gen_round;
            tx_payload_t <= syn_payload(gen_round, 4'd0, 4'd1);
        end
    end
end

// =========================================================================
// Bench latency (tclk): single outstanding SYN, start on send, stop on the
// FRM echo. Measured to the CRC-checked arrival.
// =========================================================================
always_ff @(posedge tclk) begin
    if (!trstn || clr_t) begin
        t_start    <= '0;
        t_start_v  <= 1'b0;
        rtt_cycles <= '0;
    end else begin
        if (sel_gen) begin
            t_start   <= cyc_cnt;
            t_start_v <= 1'b1;
        end
        if (arr_valid && arr_type == TYPE_FRM && !sched_t && t_start_v && !echo_t) begin
            rtt_cycles <= cyc_cnt - t_start;
            t_start_v  <= 1'b0;
        end
    end
end

// =========================================================================
// Content checker (tclk): every SYN against syn_payload(round, seq, count),
// and bench FRM echoes too (they carry a SYN payload back).
// =========================================================================
wire [3:0] chk_seq = arr_payload[367:364];
wire [3:0] chk_cnt = arr_payload[363:360];
wire       chk_on  = arr_valid && (arr_type == TYPE_SYN || (arr_type == TYPE_FRM && !sched_t));

always_ff @(posedge tclk) begin
    if (!trstn || !arm_t || clr_t) begin
        rx_mismatch <= '0;
        last_round  <= '0;
        last_type   <= '0;
    end else if (arr_data) begin
        last_round <= arr_round;
        last_type  <= arr_type;
        if (chk_on && arr_payload != syn_payload(arr_round, chk_seq, chk_cnt))
            rx_mismatch <= rx_mismatch + 32'd1;
    end
end

// =========================================================================
// QLINK protocol cores
// =========================================================================
qlink_link_tx inst_qlink_tx (
    .clk(tclk), .rstn(trstn), .link_up(link_up_t), .clr(clr_t),
    .tx_type(tx_type_t), .tx_flags(tx_flags_t),
    .tx_src(tx_src_t), .tx_dst(tx_dst_t), .tx_epoch(tx_phase_t),
    .tx_round(tx_round_t), .tx_payload(tx_payload_t),
    .tx_valid(tx_valid_t),
    .phy_tx_data(phy_tx_data), .phy_tx_valid(phy_tx_valid),
    .phy_tx_last(phy_tx_last), .phy_tx_ready(phy_tx_ready),
    .phy_tx_hdr(phy_tx_hdr), .phy_tx_cks(phy_tx_cks), .tx_idle(tx_idle_t),
    .tx_frames(tx_frames), .tx_dropped(tx_dropped)
);

qlink_link_rx inst_qlink_rx (
    .clk(rclk), .rstn(rrstn), .link_up(link_up_r), .clr(clr_r),
    .rx_valid(rx_valid), .rx_bad(rx_bad), .rx_ok(rx_ok),
    .rx_type(rx_type), .rx_flags(rx_flags),
    .rx_src(rx_src), .rx_dst(rx_dst), .rx_epoch(rx_phase),
    .rx_round(rx_round), .rx_payload(rx_payload),
    .phy_rx_data(phy_rx_data), .phy_rx_valid(phy_rx_valid),
    .phy_rx_eof(phy_rx_eof), .phy_rx_err(phy_rx_err),
    .phy_rx_sof(phy_rx_sof),
    .phy_rx_hdr(phy_rx_hdr), .phy_rx_cks(phy_rx_cks),
    .rx_frames(rx_frames), .rx_errors(rx_errors)
);

qlink_phy_shim inst_phy (
    .phy_tx_data(phy_tx_data), .phy_tx_valid(phy_tx_valid),
    .phy_tx_last(phy_tx_last), .phy_tx_ready(phy_tx_ready),
    .phy_tx_hdr(phy_tx_hdr), .phy_tx_cks(phy_tx_cks),
    .phy_rx_data(phy_rx_data), .phy_rx_valid(phy_rx_valid),
    .phy_rx_eof(phy_rx_eof), .phy_rx_err(phy_rx_err),
    .phy_rx_hdr(phy_rx_hdr), .phy_rx_sof(phy_rx_sof),
    .phy_rx_cks(phy_rx_cks),
    .shl_tx_tdata(axis_aurora_tx.tdata), .shl_tx_tvalid(axis_aurora_tx.tvalid),
    .shl_tx_tlast(axis_aurora_tx.tlast), .shl_tx_tready(axis_aurora_tx.tready),
    .shl_rx_tdata(axis_aurora_rx.tdata), .shl_rx_tvalid(axis_aurora_rx.tvalid),
    .shl_rx_tlast(axis_aurora_rx.tlast), .shl_rx_tready(axis_aurora_rx.tready)
);

assign axis_aurora_tx.tkeep = '1;

// =========================================================================
// Tie off unused Coyote interfaces
// =========================================================================
always_comb axis_host_recv[0].tie_off_s();
always_comb axis_host_send[0].tie_off_m();
always_comb notify.tie_off_m();
always_comb sq_rd.tie_off_m();
always_comb sq_wr.tie_off_m();
always_comb cq_rd.tie_off_s();
always_comb cq_wr.tie_off_s();
