/**
 * QLink hub (aggregator) node, both directions (hw/hdl/qlink/tree/).
 *
 * One qlink_port timetable engine serves NCHILD child lanes + one uplink lane.
 * The port's RX walker exposes rx_lane (the lane of the latch row it waits
 * on); the hub muxes that lane's record -- child i, or the parent on the
 * uplink -- into the port's arr_* audit inputs, and when the port latches a
 * fwd row the full 64-B record is stored in qlink_merge at lat_line. Every
 * launch row reads the store at l_line and goes out tagged with its lane:
 *   up   = child SYNs latched, relaunched on UPLINK_LANE (64 B),
 *   down = root FRMs latched off the uplink, relaunched on child lane i with
 *          that child's configured FRM length (spec: forward the first
 *          frm_bytes; lengths are port config, not row fields).
 * A line that never arrived launches as idle in its own slot (never shifted).
 * A launch is acked only when its lane is free (ch_ready[i] / up_ready), so a
 * burst row's records go out one link occupancy apart; record k of a burst
 * reads line l_line + k. A CTL to the children waits until every child link
 * is free. T_REC = the children's burst spacing (LVDS latency + tail).
 * Time and phase: the hub's port follows the root's START and CTL_ANN and
 * relays its own copy to all children at once, in a gap (ctl_v): START once
 * after its time loads (the hub's own round/tick, a full 64-B record on LVDS),
 * CTL_ANN once per round (17 B on LVDS). The relay goes out in the hub's next
 * gap, so each hub level costs up to a round of announcement lead: the root's
 * ann_lead must be >= tree depth + 1.
 * The hub reads no header for routing; the decode below only feeds the port's
 * audit. Records arrive already deframed (the LVDS / 25G links are modelled and
 * proven separately); the integrator routes tx_* by tx_lane. The table RAM is
 * provided by the instantiator (data one cycle after the registered *_ra).
 * Portable: plain logic.
 */
`timescale 1ns/1ps
module qlink_hub import qlink_pkg::*; import qlink_tree_pkg::*; #(
    parameter int NCHILD      = 8,
    parameter int UPLINK_LANE = 8,
    parameter int NLINE       = 16,
    parameter int T_REC       = 17   // also the CTL_ANN deadline margin (qlink_port ann_fits)
)(
    input  logic clk, rstn, clr,

    // qlink_port configuration (static while sched_en)
    input  logic        sched_en, master, start_req, cal_valid,
    input  logic [15:0] round_cycles, cal_d, fault_syn_n, fault_frm_n,
    input  logic [7:0]  win, prog_len, start_lead, ann_lead,

    // table RAM (instantiator supplies memory; data one cycle after *_ra)
    output logic [7:0]  tx_ra, rx_ra, cf_ra,
    input  logic [63:0] tx_rd, rx_rd, cf_rd,

    // child records in, already deframed (one 64-B record per child)
    input  logic [NCHILD-1:0]        ch_valid,
    input  logic [NCHILD-1:0][511:0] ch_data,
    input  logic [NCHILD-1:0][15:0]  ch_bytes,
    input  logic [NCHILD-1:0][15:0]  ch_frm_bytes,   // per-port FRM length (config)

    // parent records in on the uplink (the root's FRMs), already deframed
    input  logic         pa_valid,
    input  logic [511:0] pa_data,

    // link readiness: a launch / CTL waits for its link to be free
    input  logic [NCHILD-1:0]        ch_ready,
    input  logic                     up_ready,

    // launch stream out, one record per cycle, routed by tx_lane
    output logic         tx_v,        // a stored record is driven this cycle
    output logic         tx_idle,     // a launch of an empty line
    output logic [1:0]   tx_rtype,
    output logic [9:0]   tx_line,
    output logic [4:0]   tx_lane,     // UPLINK_LANE = up, i = child i
    output logic [511:0] tx_data,
    output logic [15:0]  tx_bytes,
    output logic         ctl_v,       // a CTL to every child this cycle
    output logic [511:0] ctl_data,
    output logic [15:0]  ctl_bytes,

    // observability
    output logic [31:0]  round,
    output logic [15:0]  tick,
    output logic         new_round, running, barrier,
    output logic [7:0]   cur_phase,
    output logic [N_PC*32-1:0] pc      // port counters (order: qlink_tree_pkg)
);
    localparam logic [31:0] HUB_LANES =
        ((32'd1 << NCHILD) - 32'd1) | (32'd1 << UPLINK_LANE);

    logic [4:0]  rx_lane, lat_lane, l_lane;
    logic        lat_valid, lat_fwd, launch_req;
    logic [1:0]  lat_rtype, l_rtype;
    logic [9:0]  lat_line, l_line;
    logic [7:0]  l_src, l_dst;  logic [3:0] l_seq, l_count;
    logic        ctl_ok, start_tx_req, ann_tx_req, ctl_start, ctl_ann;
    wire         l_rdy = (l_lane < 5'(NCHILD)) ? ch_ready[l_lane[$clog2(NCHILD)-1:0]] :
                         (l_lane == 5'(UPLINK_LANE)) ? up_ready : 1'b1;
    wire         l_ack = launch_req && l_rdy;
    wire [9:0]   l_rec = l_line + {6'd0, l_seq};   // record k of a burst row
    logic [7:0]  ann_phase;  logic [31:0] ann_r0;
    logic [7:0]  prev_phase;  logic [31:0] phase_start;
    logic        pend_v;  logic [7:0] pend_phase;  logic [31:0] pend_r0;
    logic        phase_sw;  logic [31:0] exp_mask;

    // One arrival input, three sources. Scheduled records: the child the RX
    // walker waits on, or -- when it waits on the uplink -- the parent's
    // record. A CTL from the parent (START, TICK, announcements) is not
    // row-scheduled: it is presented whatever the walker waits on (a follower
    // hub must hear START before it runs), but never in a cycle in which any
    // child or parent record arrives -- then it waits in a one-entry hold. CTL
    // timing matters only for START, which arrives before any child transmits.
    // The CTL path depends on no walker state (rx_lane), only on the inputs.
    wire [4:0]   sel       = rx_lane;
    wire         sel_ch    = sel < NCHILD;
    wire         pa_ctl    = pa_valid && pa_data[3:0] == TYPE_CTL;
    wire         sched_ch  = sel_ch && ch_valid[sel];
    wire         sched_up  = sel == 5'(UPLINK_LANE) && pa_valid && !pa_ctl;
    wire         rec_in    = |ch_valid || (pa_valid && !pa_ctl);   // any record this cycle
    logic         ph_v;
    logic [511:0] ph_d;
    wire         ctl_now   = !rec_in && (ph_v || pa_ctl);
    always_ff @(posedge clk) begin
        if (!rstn)                       ph_v <= 1'b0;
        else if (pa_ctl && (rec_in || ph_v)) begin ph_v <= 1'b1; ph_d <= pa_data; end
        else if (ctl_now)                ph_v <= 1'b0;
    end
    wire         sel_valid = ctl_now || sched_ch || sched_up;
    wire [511:0] sel_data  = ctl_now ? (ph_v ? ph_d : pa_data) : sched_ch ? ch_data[sel] : pa_data;
    wire [15:0]  sel_bytes = sched_ch ? ch_bytes[sel] : 16'd64;

    // Decode the 64-B record header for the port's audit (it reads no payload
    // for routing; this only lets the port's SRC/DST/TYPE/phase check run).
    wire [3:0]               d_type    = sel_data[3:0];
    wire [3:0]               d_flags   = sel_data[7:4];
    wire [7:0]               d_src     = sel_data[15:8];
    wire [7:0]               d_dst     = sel_data[23:16];
    wire [7:0]               d_phase   = sel_data[31:24];
    wire [31:0]              d_round   = sel_data[63:32];
    wire [PAYLOAD_BITS-1:0]  d_payload = sel_data[64 +: PAYLOAD_BITS];

    qlink_port #(.LANE_EN(HUB_LANES), .T_REC(T_REC)) port (
        .clk, .rstn, .clr, .sched_en, .master, .round_cycles, .win, .prog_len,
        .start_lead, .ann_lead, .fault_syn_n, .fault_frm_n, .cal_valid, .cal_d,
        .start_req,
        .tx_ra, .tx_rd, .rx_ra, .rx_rd, .cf_ra, .cf_rd,
        .round, .tick, .new_round, .running, .cur_phase, .prev_phase,
        .phase_start, .pend_v, .pend_phase, .pend_r0, .phase_sw, .barrier,
        .exp_mask,
        .launch_req, .l_rtype, .l_src, .l_dst, .l_line, .l_lane, .l_seq, .l_count,
        .launch_ack(l_ack), .ctl_ok, .start_tx_req, .start_tx_ack(ctl_start),
        .ann_tx_req, .ann_tx_ack(ctl_ann), .ann_phase, .ann_r0,
        .arr_valid(sel_valid), .arr_type(d_type), .arr_flags(d_flags),
        .arr_src(d_src), .arr_dst(d_dst), .arr_phase(d_phase), .arr_round(d_round),
        .arr_payload(d_payload),
        .lat_valid, .lat_rtype, .lat_line, .lat_lane, .lat_fwd, .rx_lane,
.c_launch(pc[0*32 +: 32]), .c_late(pc[1*32 +: 32]), .c_latch(pc[2*32 +: 32]),
        .c_unsched(pc[3*32 +: 32]), .c_hdr_bad(pc[4*32 +: 32]), .c_row_miss(pc[5*32 +: 32]),
        .c_cal_stale(pc[6*32 +: 32]), .c_dropped(pc[7*32 +: 32]), .c_phase_sw(pc[8*32 +: 32]),
        .c_start_rx(pc[9*32 +: 32]), .c_slip(pc[10*32 +: 32]), .c_skip(pc[11*32 +: 32]),
        .c_lock_err(pc[12*32 +: 32]), .c_resync(pc[13*32 +: 32]), .c_phase_late(pc[14*32 +: 32]));

    qlink_merge #(.NLINE(NLINE)) mg (
        .clk, .rstn, .new_round,
        .lat_v(lat_valid && lat_fwd), .lat_line(lat_line),
        .lat_bytes(sel_bytes), .lat_data(sel_data),
        .l_v(l_ack), .l_line(l_rec),
        .o_v(tx_v), .o_data(tx_data), .o_bytes(), .o_idle(tx_idle));

    assign tx_rtype = l_rtype;
    assign tx_line  = l_rec;
    assign tx_lane  = l_lane;
    assign tx_bytes = (l_lane < NCHILD) ? ch_frm_bytes[l_lane] : 16'd64;
    // CTL down: child lanes are idle in a gap (ctl_ok), all at once.
    assign ctl_start = start_tx_req && ctl_ok && &ch_ready;
    assign ctl_ann   = !ctl_start && ann_tx_req && ctl_ok && &ch_ready;
    assign ctl_v     = ctl_start || ctl_ann;
    assign ctl_data  = ctl_start
        ? mk_rec(TYPE_CTL, CTL_START, 8'd0, 8'd0, 8'd0, round, start_pl(pend_r0, round, tick))
        : mk_rec(TYPE_CTL, CTL_ANN,   8'd0, 8'd0, 8'd0, round, ann_pl(ann_phase, ann_r0));
    assign ctl_bytes = ctl_start ? 16'd64 : 16'd17;
endmodule
