/**
 * Coyote Example 19: QLink tree on two boards
 *
 * One bitstream, two roles (CTRL.HUB), joined by ex17's QSFP1 GTY lane:
 *   ROOT (0)  qlink_root_node: the master -- START, the phase program, the
 *             barrier, the ring, one FRM per controller per round.
 *   HUB  (1)  qlink_hub + 8 qlink_ctrl_node. The controllers are emulated in
 *             this fabric behind qlink_phy_lvds timing models (one per
 *             direction); the hub's uplink is the GTY lane.
 * The tree cores live in hw/hdl/qlink/ (shared with ex17). Everything here is
 * the Coyote wrapper: CSRs, table RAMs, the link layer (ex17's link_tx/rx,
 * phy shim, CRC-good RX->TX crossing, TICK calibration) and a counter window.
 *
 * Everything runs on the GT TX clock (390.625 MHz), so an emulated LVDS beat
 * is one 2.56 ns cycle: a scaled model of the 3.2 ns link. TICK runs only
 * while this board's node is not running (calibrate before START).
 *
 * Register map (CSR index = byte offset / 8):
 *   0  CTRL        RW bit0 sched, bit1 hub (role), bit2 clear
 *   1  STATUS      RO bit0 channel_up, bit1 link_up
 *   2  SCHED_CTRL  W  bit0 START (root)
 *   3  CAL_CTRL    W  bit0 trigger TICK, bit1 retrain clear;
 *                  R  bit0 valid, bit1 retrain sticky
 *   4  CAL_D       RO measured one-way link delay, tx cycles
 *   5  ROUND_CYC   RW cycles per round
 *   6  WIN         RW latch window, +-cycles
 *   7  PROG_CFG    RW [7:0] program length, [15:8] START lead, [23:16] ANN lead
 *   8  CTRL_CAL_D  RW the controllers' cal_d (emulated LVDS START latency)
 *   9  FAULT       RW [15:0] drop every Nth SYN (0 = off) at controller [19:16]
 *   10 NODE_SEL    RW [3:0] 0..7 controller, 8 hub, 9 root: table writes, counters
 *   11 SYN_LEN     RW byte i = controller i's SYN length on its LVDS
 *   12 FRM_LEN     RW byte i = controller i's FRM length on its LVDS
 *   13 RX_FRAMES   14 RX_ERRORS   15 RX_CDC_DROP   (link: CRC-good, bad, lost)
 *   32..61 counters of NODE_SEL (one snapshot):
 *      32+k k=0..14  port counters, qlink_tree_pkg order (launch, late, latch, ...)
 *      47 round      48 {running, phase}
 *      49.. ctrl: frame[31:0], frame[63:32], frame round, truncated FRMs,
 *                 LVDS collisions (both directions)
 *           hub:  idle launch slots, LVDS collisions (all 16)
 *           root: ring counters, qlink_tree_pkg order (rounds, erased, ...)
 *   62 CAL_FLAGS (mirror of CAL_CTRL read)   63 CAL_D (mirror)
 *   256..511 table RAM of NODE_SEL, write-only (layout in qlink_pkg.sv)
 */

import qlink_pkg::*;
import qlink_round_pkg::*;
import qlink_tree_pkg::*;

// =========================================================================
// Parameters
// =========================================================================
localparam int T_LINK = 17;     // GTY link: cycles per 64-B record (link_tx)
localparam int T_LV   = 20;     // LVDS occupancy of an 18-B SYN + tail: hub burst spacing
localparam int NCH    = 8;      // controllers per hub
localparam int UPL    = 8;      // the hub's uplink lane number
localparam int NLINE  = 17;     // hub store: up lines 0..8, down lines 9..16
localparam int NL     = 8;      // root ring lines (one hub)
localparam int R      = 4;      // root ring depth
localparam int N_NODE = NCH + 2;  // 0..7 controllers, 8 hub, 9 root
localparam int HUB_N  = NCH, ROOT_N = NCH + 1;

localparam integer N_REGS        = 16;
localparam integer ADDR_LSB      = $clog2(AXIL_DATA_BITS/8);
localparam integer ADDR_MSB      = 9;
localparam integer AXI_ADDR_BITS = ADDR_LSB + ADDR_MSB;

localparam integer REG_CTRL = 0, REG_STATUS = 1, REG_SCHED_CTRL = 2, REG_CAL_CTRL = 3,
                   REG_CAL_D = 4, REG_ROUND_CYC = 5, REG_WIN = 6, REG_PROG_CFG = 7,
                   REG_CTRL_CAL_D = 8, REG_FAULT = 9, REG_NODE_SEL = 10, REG_SYN_LEN = 11,
                   REG_FRM_LEN = 12, REG_RX_FRAMES = 13, REG_RX_ERRORS = 14,
                   REG_RX_CDC_DROP = 15, REG_CNT_BASE = 32;
localparam int N_CNT    = 32;                 // counter words (32 x 32 = 1024 bits)
localparam int CW_ROUND = 15, CW_PHASE = 16, CW_X = 17, CW_CALF = 30, CW_CALD = 31;
localparam int ARR_BITS = 32 + 32 + PAYLOAD_BITS;   // {hdr, round, payload}

// =========================================================================
// AXI4-Lite slave (canonical Coyote structure), aclk
// =========================================================================
logic [AXI_ADDR_BITS-1:0]              axi_awaddr, axi_araddr;
logic                                  axi_awready, axi_arready, axi_wready;
logic                                  axi_bvalid, axi_rvalid, aw_en;
logic [1:0]                            axi_bresp, axi_rresp;
logic [AXIL_DATA_BITS-1:0]             axi_rdata;
logic [N_REGS-1:0][AXIL_DATA_BITS-1:0] ctrl_reg;
logic                                  ctrl_reg_wren, ctrl_reg_rden;

wire tclk  = qlink_tx_clk;
wire rclk  = qlink_rx_clk;
// Local TX reset: the shell's synchronised reset re-registered twice, so the
// high-fanout reset net is driven by plain flops the tools can replicate.
(* max_fanout = 128 *) logic [1:0] trst_q;
always_ff @(posedge qlink_tx_clk) trst_q <= {trst_q[0], qlink_tx_rstn};
wire trstn = trst_q[1];
wire rrstn = qlink_rx_rstn;

wire [ADDR_MSB-1:0] wr_idx = axi_awaddr[ADDR_LSB+:ADDR_MSB];
wire [ADDR_MSB-1:0] rd_idx = axi_araddr[ADDR_LSB+:ADDR_MSB];
wire wr_tbl     = wr_idx[8];
wire wr_allowed = !wr_tbl && (wr_idx inside {REG_CTRL, REG_ROUND_CYC, REG_WIN, REG_PROG_CFG,
                                             REG_CTRL_CAL_D, REG_FAULT, REG_NODE_SEL,
                                             REG_SYN_LEN, REG_FRM_LEN});
wire link_up_a  = aurora_channel_up;   // already synchronised into aclk by the wrapper

logic [N_CNT*32-1:0] tsnap_a;          // counter window (from tclk)
logic [3*32-1:0]     rsnap_a;          // link RX counters (from rclk)
logic                retrain_sticky_a, channel_up_q;
logic                trigger_cal_pulse_a, retrain_clear_pulse_a, start_pulse_a;

assign ctrl_reg_wren = axi_wready && axi_ctrl.wvalid && axi_awready && axi_ctrl.awvalid;
assign ctrl_reg_rden = axi_arready && axi_ctrl.arvalid && !axi_rvalid;

always_ff @(posedge aclk) begin
    if (!aresetn) ctrl_reg <= '0;
    else if (ctrl_reg_wren && wr_allowed)
        for (int i = 0; i < (AXIL_DATA_BITS/8); i++)
            if (axi_ctrl.wstrb[i])
                ctrl_reg[wr_idx[3:0]][(i*8)+:8] <= axi_ctrl.wdata[(i*8)+:8];
end

function automatic logic [31:0] tw(input int k);  return tsnap_a[k*32 +: 32]; endfunction

always_ff @(posedge aclk) begin
    if (!aresetn) axi_rdata <= '0;
    else if (ctrl_reg_rden) begin
        if (rd_idx >= REG_CNT_BASE && rd_idx < REG_CNT_BASE + N_CNT)
            axi_rdata <= {32'b0, tw(int'(rd_idx) - REG_CNT_BASE)};
        else case (rd_idx)
            REG_STATUS:      axi_rdata <= {62'b0, link_up_a, aurora_channel_up};
            REG_SCHED_CTRL:  axi_rdata <= '0;
            REG_CAL_CTRL:    axi_rdata <= {62'b0, retrain_sticky_a, tsnap_a[CW_CALF*32]};
            REG_CAL_D:       axi_rdata <= {32'b0, tw(CW_CALD)};
            REG_RX_FRAMES:   axi_rdata <= {32'b0, rsnap_a[0*32 +: 32]};
            REG_RX_ERRORS:   axi_rdata <= {32'b0, rsnap_a[1*32 +: 32]};
            REG_RX_CDC_DROP: axi_rdata <= {32'b0, rsnap_a[2*32 +: 32]};
            default:         axi_rdata <= (rd_idx < N_REGS) ? ctrl_reg[rd_idx[3:0]] : '0;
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

// Write pulses: CAL_CTRL bit0 trigger, bit1 retrain clear; SCHED_CTRL bit0 START.
wire wr_any = ctrl_reg_wren && !wr_tbl && axi_ctrl.wstrb[0];
always_ff @(posedge aclk) begin
    if (!aresetn) begin
        trigger_cal_pulse_a <= 1'b0; retrain_clear_pulse_a <= 1'b0; start_pulse_a <= 1'b0;
    end else begin
        trigger_cal_pulse_a   <= wr_any && wr_idx == REG_CAL_CTRL   && axi_ctrl.wdata[0];
        retrain_clear_pulse_a <= wr_any && wr_idx == REG_CAL_CTRL   && axi_ctrl.wdata[1];
        start_pulse_a         <= wr_any && wr_idx == REG_SCHED_CTRL && axi_ctrl.wdata[0];
    end
end

// Retrain detect: a falling channel_up invalidates the calibration (sticky).
always_ff @(posedge aclk) begin
    if (!aresetn) begin
        channel_up_q <= 1'b0; retrain_sticky_a <= 1'b0;
    end else begin
        channel_up_q <= aurora_channel_up;
        if (channel_up_q && !aurora_channel_up) retrain_sticky_a <= 1'b1;
        else if (retrain_clear_pulse_a)         retrain_sticky_a <= 1'b0;
    end
end

// =========================================================================
// Crossings aclk -> tclk / rclk. Configuration is static while CTRL.sched.
// =========================================================================
localparam int CFG_BITS = 16 + 8 + 24 + 16 + 20 + 4 + 64 + 64;
wire [CFG_BITS-1:0] cfg_a = {ctrl_reg[REG_FRM_LEN], ctrl_reg[REG_SYN_LEN],
                             ctrl_reg[REG_NODE_SEL][3:0], ctrl_reg[REG_FAULT][19:0],
                             ctrl_reg[REG_CTRL_CAL_D][15:0], ctrl_reg[REG_PROG_CFG][23:0],
                             ctrl_reg[REG_WIN][7:0], ctrl_reg[REG_ROUND_CYC][15:0]};
logic [CFG_BITS-1:0] cfg_t;
wire  [15:0] round_cycles_t = cfg_t[15:0];
wire  [7:0]  win_t          = cfg_t[23:16];
wire  [7:0]  prog_len_t     = cfg_t[31:24];
wire  [7:0]  start_lead_t   = cfg_t[39:32];
wire  [7:0]  ann_lead_t     = cfg_t[47:40];
wire  [15:0] ctrl_cal_d_t   = cfg_t[63:48];
wire  [15:0] fault_n_t      = cfg_t[79:64];
wire  [3:0]  fault_ch_t     = cfg_t[83:80];
wire  [3:0]  node_sel_t     = cfg_t[87:84];
wire  [63:0] syn_len_t      = cfg_t[151:88];
wire  [63:0] frm_len_t      = cfg_t[215:152];

logic sched_t, hub_t, clr_t, link_up_t, retrain_sticky_t, clr_r, link_up_r;
logic trigger_cal_t, start_pulse_t;

xpm_cdc_array_single #(.DEST_SYNC_FF(4), .SRC_INPUT_REG(1), .WIDTH(4))
    inst_ctrl_tx (.src_clk(aclk),
                  .src_in({ctrl_reg[REG_CTRL][0], ctrl_reg[REG_CTRL][1], ctrl_reg[REG_CTRL][2], link_up_a}),
                  .dest_clk(tclk), .dest_out({sched_t, hub_t, clr_t, link_up_t}));
// Static configuration: synchronised, then re-registered locally (the sync
// flops are fixed in place; a plain register can be replicated near its users).
logic [CFG_BITS-1:0] cfg_s;
xpm_cdc_array_single #(.DEST_SYNC_FF(4), .SRC_INPUT_REG(1), .WIDTH(CFG_BITS))
    inst_cfg_tx (.src_clk(aclk), .src_in(cfg_a), .dest_clk(tclk), .dest_out(cfg_s));
always_ff @(posedge tclk) cfg_t <= cfg_s;
xpm_cdc_array_single #(.DEST_SYNC_FF(4), .SRC_INPUT_REG(1), .WIDTH(2))
    inst_ctrl_rx (.src_clk(aclk), .src_in({ctrl_reg[REG_CTRL][2], link_up_a}),
                  .dest_clk(rclk), .dest_out({clr_r, link_up_r}));
xpm_cdc_single #(.DEST_SYNC_FF(4), .SRC_INPUT_REG(1))
    inst_retr_tx (.src_clk(aclk), .src_in(retrain_sticky_a), .dest_clk(tclk), .dest_out(retrain_sticky_t));

qlink_cdc_event #(.WIDTH(1)) inst_trig_cdc (
    .src_clk(aclk), .src_rstn(aresetn), .src_valid(trigger_cal_pulse_a), .src_data(1'b0),
    .src_busy(), .src_accept(), .dest_clk(tclk), .dest_valid(trigger_cal_t), .dest_data());
qlink_cdc_event #(.WIDTH(1)) inst_start_cdc (
    .src_clk(aclk), .src_rstn(aresetn), .src_valid(start_pulse_a), .src_data(1'b0),
    .src_busy(), .src_accept(), .dest_clk(tclk), .dest_valid(start_pulse_t), .dest_data());

// =========================================================================
// Table RAMs: one per node, written from aclk at NODE_SEL, three read copies
// in tclk (TX walker, RX walker, phase prefetch); data two cycles after the
// node presents its address.
// =========================================================================
logic        tbl_we_a;
logic [3:0]  tbl_node_a;
logic [7:0]  tbl_wa_a;
logic [63:0] tbl_wd_a;
always_ff @(posedge aclk) begin
    tbl_we_a   <= ctrl_reg_wren && wr_tbl;
    tbl_node_a <= ctrl_reg[REG_NODE_SEL][3:0];
    tbl_wa_a   <= wr_idx[7:0];
    tbl_wd_a   <= axi_ctrl.wdata;
end

logic [7:0]  tx_ra [N_NODE], rx_ra [N_NODE], cf_ra [N_NODE];
logic [63:0] tx_rd [N_NODE], rx_rd [N_NODE], cf_rd [N_NODE];

for (genvar n = 0; n < N_NODE; n++) begin : tbl
    (* ram_style = "block" *) logic [63:0] m_tx [256];
    (* ram_style = "block" *) logic [63:0] m_rx [256];
    (* ram_style = "block" *) logic [63:0] m_cf [256];
    wire we = tbl_we_a && tbl_node_a == 4'(n);
    always_ff @(posedge aclk) if (we) m_tx[tbl_wa_a] <= tbl_wd_a;
    always_ff @(posedge aclk) if (we) m_rx[tbl_wa_a] <= tbl_wd_a;
    always_ff @(posedge aclk) if (we) m_cf[tbl_wa_a] <= tbl_wd_a;
    always_ff @(posedge tclk) tx_rd[n] <= m_tx[tx_ra[n]];
    always_ff @(posedge tclk) rx_rd[n] <= m_rx[rx_ra[n]];
    always_ff @(posedge tclk) cf_rd[n] <= m_cf[cf_ra[n]];
end

// =========================================================================
// Link RX (rclk): CRC-good records cross to tclk through two handshakes used
// alternately (a burst's two records both make it); a busy one drops + counts.
// =========================================================================
logic [31:0]             phy_rx_data, phy_rx_hdr, phy_rx_cks;
logic                    phy_rx_valid, phy_rx_eof, phy_rx_err, phy_rx_sof;
logic                    rx_valid, rx_bad, rx_ok;
logic [3:0]              rx_type, rx_flags;
logic [7:0]              rx_src, rx_dst, rx_phase;
logic [31:0]             rx_round, rx_frames, rx_errors, rx_cdrop_r;
logic [PAYLOAD_BITS-1:0] rx_payload;
logic                    pp_r, cdc_busy0, cdc_busy1;

wire [ARR_BITS-1:0] rx_word = {rx_phase, rx_dst, rx_src, rx_flags, rx_type, rx_round, rx_payload};

always_ff @(posedge rclk) begin
    if (!rrstn || clr_r) begin
        pp_r <= 1'b0; rx_cdrop_r <= '0;
    end else if (rx_ok) begin
        pp_r <= !pp_r;
        if (pp_r ? cdc_busy1 : cdc_busy0) rx_cdrop_r <= rx_cdrop_r + 32'd1;
    end
end

logic                arr_v0, arr_v1, arr_valid;
logic [ARR_BITS-1:0] arr_d0, arr_d1, arr_d;
qlink_cdc_event #(.WIDTH(ARR_BITS)) inst_arr0 (
    .src_clk(rclk), .src_rstn(rrstn), .src_valid(rx_ok && !pp_r), .src_data(rx_word),
    .src_busy(cdc_busy0), .src_accept(), .dest_clk(tclk), .dest_valid(arr_v0), .dest_data(arr_d0));
qlink_cdc_event #(.WIDTH(ARR_BITS)) inst_arr1 (
    .src_clk(rclk), .src_rstn(rrstn), .src_valid(rx_ok && pp_r), .src_data(rx_word),
    .src_busy(cdc_busy1), .src_accept(), .dest_clk(tclk), .dest_valid(arr_v1), .dest_data(arr_d1));
assign arr_valid = arr_v0 || arr_v1;
assign arr_d     = arr_v1 ? arr_d1 : arr_d0;

// An arrival as a 64-B record (CRC already checked; left 0 here).
wire [31:0]              arr_hdr     = arr_d[ARR_BITS-1 -: 32];
wire [31:0]              arr_round   = arr_d[PAYLOAD_BITS +: 32];
wire [PAYLOAD_BITS-1:0]  arr_payload = arr_d[PAYLOAD_BITS-1:0];
wire [511:0]             arr_rec     = {32'd0, arr_payload, arr_round, arr_hdr};
wire                     arr_probe   = arr_valid && arr_hdr[3:0] == TYPE_CTL && arr_hdr[7:4] == CTL_TICK_PROBE;
wire                     arr_techo   = arr_valid && arr_hdr[3:0] == TYPE_CTL && arr_hdr[7:4] == CTL_TICK_ECHO;

// =========================================================================
// TICK calibration (tclk), as in ex17: probes out, echoes back with the
// echoing side's turnaround. Only while this board's node is not running.
// =========================================================================
logic [31:0] cyc_cnt;
always_ff @(posedge tclk) cyc_cnt <= !trstn ? '0 : cyc_cnt + 32'd1;

logic        tx_tick_req_t, cal_valid_t, tick_echo_pending_t;
logic [31:0] cal_d_active_t, tick_echo_cycle_t, tick_echo_t0;
logic [1:0]  cal_state_t;
logic        sel_node, sel_techo, sel_probe, node_run;

qlink_tick_cal #(.T_TIMEOUT(1024)) inst_tick_cal (
    .clk(tclk), .rstn(trstn), .cur_cycle(cyc_cnt), .trigger_cal(trigger_cal_t),
    .round_boundary(!node_run), .retrain_sticky(retrain_sticky_t),
    .tx_tick_req(tx_tick_req_t), .tx_tick_fire(sel_probe), .tx_tick_cycle(),
    .rx_echo_valid(arr_techo), .rx_echo_cycle(arr_round), .rx_echo_turn(arr_payload[31:0]),
    .cal_d_active(cal_d_active_t), .cal_d_shadow(), .cal_valid(cal_valid_t),
    .cal_state_dbg(cal_state_t));

always_ff @(posedge tclk) begin
    if (!trstn) begin
        tick_echo_pending_t <= 1'b0; tick_echo_cycle_t <= '0; tick_echo_t0 <= '0;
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
// The tree (tclk). Both roles are built; only the selected one is enabled.
// =========================================================================
logic        tx_valid_t, tx_idle_t;
wire         tx_free = tx_idle_t && !tx_valid_t;   // link_tx takes a record now
wire         root_en = sched_t && link_up_t && !hub_t;
wire         hub_en  = sched_t && link_up_t &&  hub_t;

logic [N_PC*32-1:0] pc_n  [N_NODE];
logic [31:0]        rnd_n [N_NODE];
logic               run_n [N_NODE];
logic [7:0]         ph_n  [N_NODE];
logic [5*32-1:0]    x_n   [N_NODE];   // node extras for the counter window

// ---- root
logic               r_txv, r_bc;
logic [4:0]         r_lane;
logic [511:0]       r_txd;
logic [N_RC*32-1:0] r_rc;

qlink_root_node #(.NLANE(1), .NL(NL), .R(R), .T_REC(T_LINK)) inst_root (
    .clk(tclk), .rstn(trstn), .clr(clr_t),
    .sched_en(root_en), .start_req(start_pulse_t && !hub_t), .cal_valid(cal_valid_t),
    .round_cycles(round_cycles_t), .cal_d(cal_d_active_t[15:0]), .win(win_t),
    .prog_len(prog_len_t), .start_lead(start_lead_t), .ann_lead(ann_lead_t),
    .tx_ra(tx_ra[ROOT_N]), .rx_ra(rx_ra[ROOT_N]), .cf_ra(cf_ra[ROOT_N]),
    .tx_rd(tx_rd[ROOT_N]), .rx_rd(rx_rd[ROOT_N]), .cf_rd(cf_rd[ROOT_N]),
    .rx_valid(arr_valid && !hub_t), .rx_data(arr_rec), .tx_ready(tx_free && !hub_t),
    .tx_v(r_txv), .tx_bcast(r_bc), .tx_lane(r_lane), .tx_data(r_txd),
    .round(rnd_n[ROOT_N]), .tick(), .running(run_n[ROOT_N]), .cur_phase(ph_n[ROOT_N]),
    .pc(pc_n[ROOT_N]), .rc(r_rc));
assign x_n[ROOT_N] = r_rc[5*32-1:0];   // rounds, erased, complete, stale, flagged

// ---- hub
logic [NCH-1:0]        ch_v, ch_rdy;
logic [NCH-1:0][511:0] ch_d;
logic [NCH-1:0][15:0]  ch_b, ch_fb;
logic                  h_txv, h_idle, h_ctlv;
logic [4:0]            h_lane;
logic [511:0]          h_txd, h_ctld;
logic [15:0]           h_bytes, h_ctlb;
logic [31:0]           h_idle_n;
logic [31:0]           coll [NCH+1];   // running sum of the controllers' LVDS collisions
assign coll[0] = '0;

qlink_hub #(.NCHILD(NCH), .UPLINK_LANE(UPL), .NLINE(NLINE), .T_REC(T_LV)) inst_hub (
    .clk(tclk), .rstn(trstn), .clr(clr_t),
    .sched_en(hub_en), .master(1'b0), .start_req(1'b0), .cal_valid(cal_valid_t),
    .round_cycles(round_cycles_t), .cal_d(cal_d_active_t[15:0]),
    .fault_syn_n(16'd0), .fault_frm_n(16'd0),
    .win(win_t), .prog_len(prog_len_t), .start_lead(8'd0), .ann_lead(8'd0),
    .tx_ra(tx_ra[HUB_N]), .rx_ra(rx_ra[HUB_N]), .cf_ra(cf_ra[HUB_N]),
    .tx_rd(tx_rd[HUB_N]), .rx_rd(rx_rd[HUB_N]), .cf_rd(cf_rd[HUB_N]),
    .ch_valid(ch_v), .ch_data(ch_d), .ch_bytes(ch_b), .ch_frm_bytes(ch_fb),
    .pa_valid(arr_valid && hub_t), .pa_data(arr_rec),
    .ch_ready(ch_rdy), .up_ready(tx_free && hub_t),
    .tx_v(h_txv), .tx_idle(h_idle), .tx_rtype(), .tx_line(), .tx_lane(h_lane),
    .tx_data(h_txd), .tx_bytes(h_bytes),
    .ctl_v(h_ctlv), .ctl_data(h_ctld), .ctl_bytes(h_ctlb),
    .round(rnd_n[HUB_N]), .tick(), .new_round(), .running(run_n[HUB_N]), .barrier(),
    .cur_phase(ph_n[HUB_N]), .pc(pc_n[HUB_N]));

always_ff @(posedge tclk) begin
    if (!trstn || clr_t) h_idle_n <= '0;
    else if (h_idle)     h_idle_n <= h_idle_n + 32'd1;
end
assign x_n[HUB_N] = {96'd0, coll[NCH], h_idle_n};

// ---- 8 emulated controllers, each behind an LVDS model per direction
for (genvar gi = 0; gi < NCH; gi++) begin : ch
    logic         dv, sv, sbusy, dbusy, fv;
    logic [511:0] dd, sd;
    logic [31:0]  cd, cu, trunc_n, frnd;
    logic [63:0]  frame;
    logic         ftr;

    qlink_phy_lvds down (
        .clk(tclk), .rstn(trstn), .tx_start((h_txv && h_lane == 5'(gi)) || h_ctlv),
        .tx_bytes(h_ctlv ? h_ctlb : h_bytes), .tx_data(h_ctlv ? h_ctld : h_txd),
        .rx_win_open(1'b1), .rx_valid(dv), .rx_data(dd), .rx_bytes(), .busy(dbusy),
        .c_dropped(), .c_collide(cd));
    qlink_phy_lvds up (
        .clk(tclk), .rstn(trstn), .tx_start(sv), .tx_bytes({8'd0, syn_len_t[gi*8 +: 8]}),
        .tx_data(sd), .rx_win_open(1'b1), .rx_valid(ch_v[gi]), .rx_data(ch_d[gi]),
        .rx_bytes(ch_b[gi]), .busy(sbusy), .c_dropped(), .c_collide(cu));
    assign ch_fb[gi]  = {8'd0, frm_len_t[gi*8 +: 8]};
    assign ch_rdy[gi] = !dbusy;
    assign coll[gi+1] = coll[gi] + cd + cu;

    qlink_ctrl_node node (
        .clk(tclk), .rstn(trstn), .clr(clr_t), .sched_en(hub_en), .cal_valid(1'b1),
        .round_cycles(round_cycles_t), .cal_d(ctrl_cal_d_t),
        .fault_syn_n(fault_ch_t == 4'(gi) ? fault_n_t : 16'd0),
        .win(win_t), .prog_len(prog_len_t),
        .tx_ra(tx_ra[gi]), .rx_ra(rx_ra[gi]), .cf_ra(cf_ra[gi]),
        .tx_rd(tx_rd[gi]), .rx_rd(rx_rd[gi]), .cf_rd(cf_rd[gi]),
        .rx_valid(dv), .rx_data(dd), .tx_ready(!sbusy), .tx_v(sv), .tx_data(sd),
        .round(rnd_n[gi]), .tick(), .running(run_n[gi]), .cur_phase(ph_n[gi]),
        .frame(frame), .frame_round(frnd), .frame_trunc(ftr), .frame_v(fv),
        .pc(pc_n[gi]));

    always_ff @(posedge tclk) begin
        if (!trstn || clr_t)  trunc_n <= '0;
        else if (fv && ftr)   trunc_n <= trunc_n + 32'd1;
    end
    assign x_n[gi] = {cd + cu, trunc_n, frnd, frame[63:32], frame[31:0]};
end

// =========================================================================
// TX arbitration (tclk): the node's launch / CTL first (it is offered only
// when link_tx is free), then TICK echo and probe, only while not running.
// =========================================================================
wire         node_v = hub_t ? (h_txv && h_lane == 5'(UPL)) : r_txv;
wire [511:0] node_d = hub_t ? h_txd : r_txd;
assign       node_run = hub_t ? run_n[HUB_N] : run_n[ROOT_N];

always_comb begin
    sel_node  = tx_free && node_v;
    sel_techo = tx_free && !node_v && !node_run && tick_echo_pending_t;
    sel_probe = tx_free && !node_v && !node_run && !tick_echo_pending_t && tx_tick_req_t;
end

logic [3:0]              tx_type_t, tx_flags_t;
logic [7:0]              tx_src_t, tx_dst_t, tx_phase_t;
logic [31:0]             tx_round_t, tx_frames, tx_dropped;
logic [PAYLOAD_BITS-1:0] tx_payload_t;

always_ff @(posedge tclk) begin
    if (!trstn) begin
        tx_valid_t <= 1'b0; tx_type_t <= '0; tx_flags_t <= '0; tx_src_t <= '0;
        tx_dst_t <= '0; tx_phase_t <= '0; tx_round_t <= '0; tx_payload_t <= '0;
    end else begin
        tx_valid_t <= 1'b0;
        if (sel_node) begin
            tx_valid_t <= 1'b1;
            {tx_payload_t, tx_round_t, tx_phase_t, tx_dst_t, tx_src_t, tx_flags_t, tx_type_t}
                <= node_d[479:0];
        end else if (sel_techo) begin
            tx_valid_t <= 1'b1;
            tx_type_t <= TYPE_CTL; tx_flags_t <= CTL_TICK_ECHO;
            tx_src_t <= '0; tx_dst_t <= '0; tx_phase_t <= '0;
            tx_round_t   <= tick_echo_cycle_t;
            tx_payload_t <= {384'd0, cyc_cnt - tick_echo_t0};
        end else if (sel_probe) begin
            tx_valid_t <= 1'b1;
            tx_type_t <= TYPE_CTL; tx_flags_t <= CTL_TICK_PROBE;
            tx_src_t <= '0; tx_dst_t <= '0; tx_phase_t <= '0;
            tx_round_t   <= cyc_cnt;
            tx_payload_t <= '0;
        end
    end
end

// =========================================================================
// Counter window (tclk -> aclk): the NODE_SEL node's counters, one snapshot.
// =========================================================================
logic [N_CNT*32-1:0] tsnap_t, tsnap_x;
wire [3:0] k = (node_sel_t < 4'(N_NODE)) ? node_sel_t : 4'd0;
always_ff @(posedge tclk) begin
    tsnap_t <= '0;
    tsnap_t[0 +: N_PC*32]          <= pc_n[k];
    tsnap_t[CW_ROUND*32 +: 32]     <= rnd_n[k];
    tsnap_t[CW_PHASE*32 +: 32]     <= {23'd0, run_n[k], ph_n[k]};
    tsnap_t[CW_X*32 +: 5*32]       <= x_n[k];
    tsnap_t[CW_CALF*32 +: 32]      <= {29'd0, cal_state_t, cal_valid_t};
    tsnap_t[CW_CALD*32 +: 32]      <= cal_d_active_t;
end
qlink_cdc_event #(.WIDTH(N_CNT*32)) inst_tsnap (
    .src_clk(tclk), .src_rstn(trstn), .src_valid(1'b1), .src_data(tsnap_t),
    .src_busy(), .src_accept(), .dest_clk(aclk), .dest_valid(), .dest_data(tsnap_x));
assign tsnap_a = tsnap_x;

logic [3*32-1:0] rsnap_x;
qlink_cdc_event #(.WIDTH(3*32)) inst_rsnap (
    .src_clk(rclk), .src_rstn(rrstn), .src_valid(1'b1),
    .src_data({rx_cdrop_r, rx_errors, rx_frames}),
    .src_busy(), .src_accept(), .dest_clk(aclk), .dest_valid(), .dest_data(rsnap_x));
assign rsnap_a = rsnap_x;

// =========================================================================
// QLink link cores (ex17's)
// =========================================================================
logic [31:0] phy_tx_data, phy_tx_hdr, phy_tx_cks;
logic        phy_tx_valid, phy_tx_last, phy_tx_ready;

qlink_link_tx inst_qlink_tx (
    .clk(tclk), .rstn(trstn), .link_up(link_up_t), .clr(clr_t),
    .tx_type(tx_type_t), .tx_flags(tx_flags_t), .tx_src(tx_src_t), .tx_dst(tx_dst_t),
    .tx_epoch(tx_phase_t), .tx_round(tx_round_t), .tx_payload(tx_payload_t),
    .tx_valid(tx_valid_t),
    .phy_tx_data(phy_tx_data), .phy_tx_valid(phy_tx_valid),
    .phy_tx_last(phy_tx_last), .phy_tx_ready(phy_tx_ready),
    .phy_tx_hdr(phy_tx_hdr), .phy_tx_cks(phy_tx_cks), .tx_idle(tx_idle_t),
    .tx_frames(tx_frames), .tx_dropped(tx_dropped));

qlink_link_rx inst_qlink_rx (
    .clk(rclk), .rstn(rrstn), .link_up(link_up_r), .clr(clr_r),
    .rx_valid(rx_valid), .rx_bad(rx_bad), .rx_ok(rx_ok),
    .rx_type(rx_type), .rx_flags(rx_flags), .rx_src(rx_src), .rx_dst(rx_dst),
    .rx_epoch(rx_phase), .rx_round(rx_round), .rx_payload(rx_payload),
    .phy_rx_data(phy_rx_data), .phy_rx_valid(phy_rx_valid),
    .phy_rx_eof(phy_rx_eof), .phy_rx_err(phy_rx_err), .phy_rx_sof(phy_rx_sof),
    .phy_rx_hdr(phy_rx_hdr), .phy_rx_cks(phy_rx_cks),
    .rx_frames(rx_frames), .rx_errors(rx_errors));

qlink_phy_shim inst_phy (
    .phy_tx_data(phy_tx_data), .phy_tx_valid(phy_tx_valid),
    .phy_tx_last(phy_tx_last), .phy_tx_ready(phy_tx_ready),
    .phy_tx_hdr(phy_tx_hdr), .phy_tx_cks(phy_tx_cks),
    .phy_rx_data(phy_rx_data), .phy_rx_valid(phy_rx_valid),
    .phy_rx_eof(phy_rx_eof), .phy_rx_err(phy_rx_err),
    .phy_rx_hdr(phy_rx_hdr), .phy_rx_sof(phy_rx_sof), .phy_rx_cks(phy_rx_cks),
    .shl_tx_tdata(axis_aurora_tx.tdata), .shl_tx_tvalid(axis_aurora_tx.tvalid),
    .shl_tx_tlast(axis_aurora_tx.tlast), .shl_tx_tready(axis_aurora_tx.tready),
    .shl_rx_tdata(axis_aurora_rx.tdata), .shl_rx_tvalid(axis_aurora_rx.tvalid),
    .shl_rx_tlast(axis_aurora_rx.tlast), .shl_rx_tready(axis_aurora_rx.tready));

assign axis_aurora_tx.tkeep = '1;
assign qlink_loopback_sel   = 3'd0;   // normal operation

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
