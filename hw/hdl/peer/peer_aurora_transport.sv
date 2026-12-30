`timescale 1ns / 1ps

import coyote_peer_pkg::*;

// Board-independent part of the Aurora 64B/66B peer transport.
//
// The board binding instantiates the generated Aurora core and its
// transceivers, converts the core's ascending vectors to the byte order
// below, and connects this module. This module implements the generic peer
// link contract of coyote_peer_pkg on top of a four-lane framing channel
// with immediate native flow control and a per-frame integrity verdict:
//
//   * 512-bit beats at aclk, 256-bit transfers at the core's user clock.
//     Byte b of a beat (bits 8b+7:8b, keep bit b) is byte b of the frame on
//     the wire; the low half is sent first. A frame is one Aurora frame.
//   * Receive: transfers are packed in the user clock, given the core's
//     integrity verdict, and crossed through an asynchronous buffer whose
//     occupancy drives flow control. In aclk a frame buffer releases only
//     complete frames with a good verdict.
//   * Every loss (channel loss, hard error, failed or missing verdict,
//     refused receive data, oversize frame, transceiver health, owner reset)
//     ends the epoch: the link leaves the operational state, undelivered
//     frames are removed, and the core is reinitialized. The link becomes
//     operational again, with a new epoch number, after the channel has been
//     up for OPERATIONAL_DELAY aclk cycles without a fault.
module peer_aurora_transport #(
    parameter bit INTEGRITY_CHECK = 1'b1,
    // Cycles (user clock) a packed final beat waits for its verdict.
    parameter int VERDICT_DELAY = 4,
    parameter int RX_FIFO_DEPTH = 1024,
    parameter int RX_PAUSE_THRESHOLD = 768,
    parameter int TX_FIFO_DEPTH = 512,
    parameter int COMMIT_DEPTH = 256,
    parameter int MAX_FRAME_BEATS = 128,
    // init_clk cycles from reset release to pma_init and reset_pb release.
    parameter int INIT_PMA_CYCLES = 5000,
    parameter int INIT_RESET_CYCLES = 10000,
    // aclk cycles the owner reset/retrain request is held.
    parameter int RETRAIN_HOLD_CYCLES = 2048,
    parameter int OPERATIONAL_DELAY = 1024,
    parameter int NFC_REFRESH_CYCLES = 64
) (
    // Initialization clock (free running, independent of the transceivers).
    input  logic         init_clk,
    input  logic         sys_reset,
    output logic         core_pma_init,
    output logic         core_reset_pb,

    // Transceiver health, asynchronous level (power good, PLL lock, reset done).
    input  logic         core_phy_ready,

    // Core user clock domain.
    input  logic         user_clk,
    output logic [255:0] core_tx_tdata,
    output logic [31:0]  core_tx_tkeep,
    output logic         core_tx_tlast,
    output logic         core_tx_tvalid,
    input  logic         core_tx_tready,
    input  logic [255:0] core_rx_tdata,
    input  logic [31:0]  core_rx_tkeep,
    input  logic         core_rx_tlast,
    input  logic         core_rx_tvalid,
    output logic [15:0]  core_nfc_tdata,
    output logic         core_nfc_tvalid,
    input  logic         core_nfc_tready,
    input  logic         core_channel_up,
    input  logic [3:0]   core_lane_up,
    input  logic         core_hard_err,
    input  logic         core_soft_err,
    input  logic         core_crc_valid,
    input  logic         core_crc_pass,

    // Owner side.
    input  logic         aclk,
    input  logic         aresetn,
    input  logic [511:0] s_send_tdata,
    input  logic [63:0]  s_send_tkeep,
    input  logic         s_send_tlast,
    input  logic         s_send_tvalid,
    output logic         s_send_tready,
    output logic [511:0] m_recv_tdata,
    output logic [63:0]  m_recv_tkeep,
    output logic         m_recv_tlast,
    output logic         m_recv_tvalid,
    input  logic         m_recv_tready,
    output peer_link_status_t status,
    input  peer_link_control_t control
);
    localparam int RX_COUNT_W = $clog2(RX_FIFO_DEPTH) + 1;
    localparam int TX_COUNT_W = $clog2(TX_FIFO_DEPTH) + 1;
    localparam int RX_WORD_W = 512 + 64 + 1 + 1;   // data, keep, last, bad
    localparam int TX_WORD_W = 512 + 64 + 1;

    // ------------------------------------------------------------------
    // Link state (aclk)
    // ------------------------------------------------------------------
    typedef enum logic [1:0] {
        LINK_DOWN    = 2'd0,   // waiting for a stable, fault-free channel
        LINK_UP      = 2'd1,   // operational
        LINK_RETRAIN = 2'd2    // core held in reset, receive buffers drained
    } link_state_t;

    link_state_t link_state;
    logic retrain_request;              // aclk level, held RETRAIN_HOLD_CYCLES
    logic [$clog2(RETRAIN_HOLD_CYCLES+1)-1:0] retrain_count;
    logic [$clog2(OPERATIONAL_DELAY+1)-1:0] stable_count;
    logic commit_flush;
    logic link_fault;
    logic recv_frame_open;
    logic aresetn_user;

    // ------------------------------------------------------------------
    // Initialization sequence (init_clk)
    // ------------------------------------------------------------------
    logic retrain_init;
    xpm_cdc_single #(.DEST_SYNC_FF(3), .INIT_SYNC_FF(0), .SIM_ASSERT_CHK(0), .SRC_INPUT_REG(1))
        u_retrain_init_sync (.src_clk(aclk), .src_in(retrain_request),
                             .dest_clk(init_clk), .dest_out(retrain_init));

    localparam int INIT_CNT_W = $clog2(INIT_RESET_CYCLES + 2);
    logic [INIT_CNT_W-1:0] init_cnt;
    always_ff @(posedge init_clk) begin
        if (sys_reset || retrain_init) begin
            init_cnt <= '0;
            core_pma_init <= 1'b1;
            core_reset_pb <= 1'b1;
        end else begin
            if (init_cnt != INIT_CNT_W'(INIT_RESET_CYCLES + 1))
                init_cnt <= init_cnt + 1'b1;
            if (init_cnt >= INIT_CNT_W'(INIT_PMA_CYCLES))
                core_pma_init <= 1'b0;
            if (init_cnt >= INIT_CNT_W'(INIT_RESET_CYCLES))
                core_reset_pb <= 1'b0;
        end
    end

    // ------------------------------------------------------------------
    // User clock domain
    // ------------------------------------------------------------------
    // Asynchronously asserted while the core is in reset or retraining. The
    // user clock may stop while the transceivers reset.
    logic user_reset;
    xpm_cdc_async_rst #(.DEST_SYNC_FF(4), .INIT_SYNC_FF(0), .RST_ACTIVE_HIGH(1))
        u_user_reset (.src_arst(core_reset_pb), .dest_clk(user_clk), .dest_arst(user_reset));

    logic user_active;   // channel up and out of reset
    assign user_active = !user_reset && core_channel_up;

    // Receive: pack, attach verdict, write the asynchronous buffer.
    logic [511:0] rx_packed_data;
    logic [63:0]  rx_packed_keep;
    logic         rx_packed_last;
    logic         rx_packed_valid;

    peer_aurora_rx_256_to_512 inst_rx_pack (
        .aclk(user_clk),
        .aresetn(user_active),
        .s_tdata(core_rx_tdata),
        .s_tkeep(core_rx_tkeep),
        .s_tlast(core_rx_tlast),
        .s_tvalid(core_rx_tvalid),
        .m_tdata(rx_packed_data),
        .m_tkeep(rx_packed_keep),
        .m_tlast(rx_packed_last),
        .m_tvalid(rx_packed_valid)
    );

    logic [511:0] rx_checked_data;
    logic [63:0]  rx_checked_keep;
    logic         rx_checked_last;
    logic         rx_checked_bad;
    logic         rx_checked_valid;
    logic         verdict_missing_u;
    logic         verdict_failed_u;

    peer_frame_verdict #(
        .ENABLE(INTEGRITY_CHECK),
        .DATA_W(512),
        .DELAY(VERDICT_DELAY)
    ) inst_rx_verdict (
        .aclk(user_clk),
        .aresetn(user_active),
        .s_tdata(rx_packed_data),
        .s_tkeep(rx_packed_keep),
        .s_tlast(rx_packed_last),
        .s_tvalid(rx_packed_valid),
        .verdict_valid(core_crc_valid),
        .verdict_pass(core_crc_pass),
        .m_tdata(rx_checked_data),
        .m_tkeep(rx_checked_keep),
        .m_tlast(rx_checked_last),
        .m_tbad(rx_checked_bad),
        .m_tvalid(rx_checked_valid),
        .verdict_missing(verdict_missing_u),
        .verdict_failed(verdict_failed_u)
    );

    logic rx_fifo_full;
    logic rx_fifo_prog_full;
    logic rx_fifo_empty;
    logic rx_fifo_rd_en;
    logic [RX_WORD_W-1:0] rx_fifo_dout;
    logic [RX_COUNT_W-1:0] rx_fifo_rd_count;
    logic rx_fifo_wr_en;
    logic rx_overflow_u;

    assign rx_fifo_wr_en = rx_checked_valid && user_active && !rx_fifo_full;
    assign rx_overflow_u = rx_checked_valid && user_active && rx_fifo_full;

    xpm_fifo_async #(
        .FIFO_MEMORY_TYPE("block"),
        .FIFO_WRITE_DEPTH(RX_FIFO_DEPTH),
        .WRITE_DATA_WIDTH(RX_WORD_W),
        .READ_DATA_WIDTH(RX_WORD_W),
        .READ_MODE("fwft"),
        .FIFO_READ_LATENCY(0),
        .CDC_SYNC_STAGES(3),
        .PROG_FULL_THRESH(RX_PAUSE_THRESHOLD),
        .RD_DATA_COUNT_WIDTH(RX_COUNT_W),
        .WR_DATA_COUNT_WIDTH(RX_COUNT_W),
        .USE_ADV_FEATURES("0406"),   // prog_full, rd_data_count, data_valid
        .ECC_MODE("no_ecc"),
        .RELATED_CLOCKS(0),
        .SIM_ASSERT_CHK(0),
        .WAKEUP_TIME(0),
        .FULL_RESET_VALUE(0)
    ) inst_rx_fifo (
        .rst(1'b0),
        .wr_clk(user_clk),
        .wr_en(rx_fifo_wr_en),
        .din({rx_checked_bad, rx_checked_last, rx_checked_keep, rx_checked_data}),
        .full(rx_fifo_full),
        .prog_full(rx_fifo_prog_full),
        .rd_clk(aclk),
        .rd_en(rx_fifo_rd_en),
        .dout(rx_fifo_dout),
        .empty(rx_fifo_empty),
        .rd_data_count(rx_fifo_rd_count),
        .sleep(1'b0),
        .injectsbiterr(1'b0),
        .injectdbiterr(1'b0),
        .overflow(), .wr_rst_busy(), .almost_full(), .wr_ack(), .wr_data_count(),
        .underflow(), .rd_rst_busy(), .prog_empty(), .almost_empty(), .data_valid(),
        .sbiterr(), .dbiterr()
    );

    logic pause_command_u;
    peer_aurora_nfc_controller #(.REFRESH_CYCLES(NFC_REFRESH_CYCLES)) inst_nfc (
        .aclk(user_clk),
        .aresetn(user_active),
        .fifo_almost_full(rx_fifo_prog_full),
        .command_data(core_nfc_tdata),
        .command_valid(core_nfc_tvalid),
        .command_ready(core_nfc_tready),
        .pause_command(pause_command_u)
    );

    // Transmit: drain the asynchronous buffer through the width adapter and
    // a registered queue in front of the core. While the channel is down the
    // buffer is drained and discarded.
    logic tx_fifo_empty;
    logic tx_fifo_full;
    logic [TX_WORD_W-1:0] tx_fifo_dout;
    logic tx_fifo_rd_en;
    logic tx_fifo_wr_en;
    logic tx_adapter_ready;
    logic [255:0] tx_narrow_data;
    logic [31:0]  tx_narrow_keep;
    logic         tx_narrow_last;
    logic         tx_narrow_valid;
    logic         tx_narrow_ready;

    assign tx_fifo_rd_en = !tx_fifo_empty && (!user_active || tx_adapter_ready);

    xpm_fifo_async #(
        .FIFO_MEMORY_TYPE("block"),
        .FIFO_WRITE_DEPTH(TX_FIFO_DEPTH),
        .WRITE_DATA_WIDTH(TX_WORD_W),
        .READ_DATA_WIDTH(TX_WORD_W),
        .READ_MODE("fwft"),
        .FIFO_READ_LATENCY(0),
        .CDC_SYNC_STAGES(3),
        .PROG_FULL_THRESH(TX_FIFO_DEPTH - 8),
        .RD_DATA_COUNT_WIDTH(TX_COUNT_W),
        .WR_DATA_COUNT_WIDTH(TX_COUNT_W),
        .USE_ADV_FEATURES("1000"),
        .ECC_MODE("no_ecc"),
        .RELATED_CLOCKS(0),
        .SIM_ASSERT_CHK(0),
        .WAKEUP_TIME(0),
        .FULL_RESET_VALUE(0)
    ) inst_tx_fifo (
        .rst(1'b0),
        .wr_clk(aclk),
        .wr_en(tx_fifo_wr_en),
        .din({s_send_tlast, s_send_tkeep, s_send_tdata}),
        .full(tx_fifo_full),
        .rd_clk(user_clk),
        .rd_en(tx_fifo_rd_en),
        .dout(tx_fifo_dout),
        .empty(tx_fifo_empty),
        .sleep(1'b0),
        .injectsbiterr(1'b0),
        .injectdbiterr(1'b0),
        .prog_full(), .rd_data_count(), .wr_data_count(),
        .overflow(), .wr_rst_busy(), .almost_full(), .wr_ack(),
        .underflow(), .rd_rst_busy(), .prog_empty(), .almost_empty(), .data_valid(),
        .sbiterr(), .dbiterr()
    );

    peer_aurora_tx_512_to_256 inst_tx_width (
        .aclk(user_clk),
        .aresetn(user_active),
        .s_tdata(tx_fifo_dout[511:0]),
        .s_tkeep(tx_fifo_dout[575:512]),
        .s_tlast(tx_fifo_dout[576]),
        .s_tvalid(!tx_fifo_empty && user_active),
        .s_tready(tx_adapter_ready),
        .m_tdata(tx_narrow_data),
        .m_tkeep(tx_narrow_keep),
        .m_tlast(tx_narrow_last),
        .m_tvalid(tx_narrow_valid),
        .m_tready(tx_narrow_ready)
    );

    peer_axis_skid_buffer #(.DATA_W(256), .KEEP_W(32)) inst_tx_core_queue (
        .aclk(user_clk),
        .aresetn(user_active),
        .s_tdata(tx_narrow_data),
        .s_tkeep(tx_narrow_keep),
        .s_tlast(tx_narrow_last),
        .s_tvalid(tx_narrow_valid),
        .s_tready(tx_narrow_ready),
        .m_tdata(core_tx_tdata),
        .m_tkeep(core_tx_tkeep),
        .m_tlast(core_tx_tlast),
        .m_tvalid(core_tx_tvalid),
        .m_tready(core_tx_tready)
    );

    // Fault levels in the user clock. Each is held until the core is reset,
    // which every fault causes.
    logic [3:0] user_fault;   // hard error, failed verdict, missing verdict, overflow
    always_ff @(posedge user_clk or posedge user_reset) begin
        if (user_reset) begin
            user_fault <= '0;
        end else begin
            if (core_channel_up && core_hard_err) user_fault[0] <= 1'b1;
            if (verdict_failed_u) user_fault[1] <= 1'b1;
            if (verdict_missing_u) user_fault[2] <= 1'b1;
            if (rx_overflow_u) user_fault[3] <= 1'b1;
        end
    end

    // Event counters in the user clock, crossed as Gray codes.
    logic [31:0] integrity_errors_u, soft_errors_u, hard_errors_u, pause_requests_u;
    logic hard_err_q, soft_err_q;
    always_ff @(posedge user_clk) begin
        if (!aresetn_user) begin
            integrity_errors_u <= '0;
            soft_errors_u <= '0;
            hard_errors_u <= '0;
            pause_requests_u <= '0;
            hard_err_q <= 1'b0;
            soft_err_q <= 1'b0;
        end else begin
            hard_err_q <= core_hard_err;
            soft_err_q <= core_soft_err;
            if (verdict_failed_u || verdict_missing_u) integrity_errors_u <= integrity_errors_u + 1'b1;
            if (core_soft_err && !soft_err_q && core_channel_up) soft_errors_u <= soft_errors_u + 1'b1;
            if (core_hard_err && !hard_err_q && core_channel_up) hard_errors_u <= hard_errors_u + 1'b1;
            if (pause_command_u) pause_requests_u <= pause_requests_u + 1'b1;
        end
    end

    // aclk reset seen in the user clock domain (counters only).
    xpm_cdc_async_rst #(.DEST_SYNC_FF(4), .INIT_SYNC_FF(0), .RST_ACTIVE_HIGH(0))
        u_aresetn_user (.src_arst(aresetn), .dest_clk(user_clk), .dest_arst(aresetn_user));

    logic [31:0] integrity_errors_a, soft_errors_a, hard_errors_a, pause_requests_a;
    xpm_cdc_gray #(.DEST_SYNC_FF(3), .INIT_SYNC_FF(0), .REG_OUTPUT(1), .SIM_ASSERT_CHK(0), .WIDTH(32))
        u_integrity_count (.src_clk(user_clk), .src_in_bin(integrity_errors_u),
                           .dest_clk(aclk), .dest_out_bin(integrity_errors_a));
    xpm_cdc_gray #(.DEST_SYNC_FF(3), .INIT_SYNC_FF(0), .REG_OUTPUT(1), .SIM_ASSERT_CHK(0), .WIDTH(32))
        u_soft_count (.src_clk(user_clk), .src_in_bin(soft_errors_u),
                      .dest_clk(aclk), .dest_out_bin(soft_errors_a));
    xpm_cdc_gray #(.DEST_SYNC_FF(3), .INIT_SYNC_FF(0), .REG_OUTPUT(1), .SIM_ASSERT_CHK(0), .WIDTH(32))
        u_hard_count (.src_clk(user_clk), .src_in_bin(hard_errors_u),
                      .dest_clk(aclk), .dest_out_bin(hard_errors_a));
    xpm_cdc_gray #(.DEST_SYNC_FF(3), .INIT_SYNC_FF(0), .REG_OUTPUT(1), .SIM_ASSERT_CHK(0), .WIDTH(32))
        u_pause_count (.src_clk(user_clk), .src_in_bin(pause_requests_u),
                       .dest_clk(aclk), .dest_out_bin(pause_requests_a));

    // ------------------------------------------------------------------
    // Status into aclk
    // ------------------------------------------------------------------
    logic channel_up_a;
    logic phy_ready_a;
    logic [3:0] lane_up_a;
    logic [3:0] user_fault_a;
    logic prog_full_a;
    xpm_cdc_array_single #(.DEST_SYNC_FF(3), .INIT_SYNC_FF(0), .SIM_ASSERT_CHK(0), .SRC_INPUT_REG(0), .WIDTH(11))
        u_status_sync (
            .src_clk(user_clk),
            .src_in({core_channel_up && !user_reset, core_phy_ready, core_lane_up,
                     user_fault, rx_fifo_prog_full}),
            .dest_clk(aclk),
            .dest_out({channel_up_a, phy_ready_a, lane_up_a, user_fault_a, prog_full_a}));

    // ------------------------------------------------------------------
    // aclk: receive delivery
    // ------------------------------------------------------------------
    logic commit_ready;
    logic commit_frame_committed, commit_frame_dropped, commit_frame_oversize;
    logic [15:0] commit_flushed_frames;
    logic commit_flush_done;
    logic [511:0] commit_data;
    logic [63:0] commit_keep;
    logic commit_last;
    logic commit_valid;
    logic rx_drain;
    logic rx_drained_last;

    // While retraining, receive data is removed; otherwise it enters the
    // frame buffer, including frames that arrive before the link is
    // declared operational.
    assign rx_drain = link_state == LINK_RETRAIN;
    assign rx_fifo_rd_en = !rx_fifo_empty && (rx_drain || commit_ready);
    assign rx_drained_last = rx_drain && !rx_fifo_empty && rx_fifo_dout[576];

    peer_frame_commit_buffer #(
        .DATA_W(512),
        .DEPTH(COMMIT_DEPTH),
        .MAX_FRAME_BEATS(MAX_FRAME_BEATS)
    ) inst_rx_commit (
        .aclk(aclk),
        .aresetn(aresetn),
        .flush(commit_flush),
        .s_tdata(rx_fifo_dout[511:0]),
        .s_tkeep(rx_fifo_dout[575:512]),
        .s_tlast(rx_fifo_dout[576]),
        .s_tbad(rx_fifo_dout[577]),
        .s_tvalid(!rx_fifo_empty && !rx_drain),
        .s_tready(commit_ready),
        .m_tdata(commit_data),
        .m_tkeep(commit_keep),
        .m_tlast(commit_last),
        .m_tvalid(commit_valid),
        .m_tready(m_recv_tready && (link_state == LINK_UP || recv_frame_open)),
        .frame_committed(commit_frame_committed),
        .frame_dropped(commit_frame_dropped),
        .frame_oversize(commit_frame_oversize),
        .flushed_frames(commit_flushed_frames),
        .flush_done(commit_flush_done),
        .occupancy()
    );

    // A frame whose first beat was delivered is delivered to its end even if
    // the epoch ends meanwhile (the frame was complete and intact).
    assign m_recv_tdata = commit_data;
    assign m_recv_tkeep = commit_keep;
    assign m_recv_tlast = commit_last;
    assign m_recv_tvalid = commit_valid && (link_state == LINK_UP || recv_frame_open);

    always_ff @(posedge aclk) begin
        if (!aresetn)
            recv_frame_open <= 1'b0;
        else if (m_recv_tvalid && m_recv_tready)
            recv_frame_open <= !m_recv_tlast;
    end

    // ------------------------------------------------------------------
    // aclk: transmit admission
    // ------------------------------------------------------------------
    logic tx_frame_open;      // a frame has been accepted but not its last beat
    logic tx_frame_tainted;   // the open frame is being discarded
    logic tx_pass;
    logic send_accept;

    assign tx_pass = link_state == LINK_UP && !tx_frame_tainted;
    assign s_send_tready = aresetn && (!tx_pass || !tx_fifo_full);
    assign send_accept = s_send_tvalid && s_send_tready;
    assign tx_fifo_wr_en = send_accept && tx_pass;

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            tx_frame_open <= 1'b0;
            tx_frame_tainted <= 1'b0;
        end else begin
            if (send_accept) begin
                tx_frame_open <= !s_send_tlast;
                if (s_send_tlast)
                    tx_frame_tainted <= 1'b0;
                else if (!tx_pass)
                    tx_frame_tainted <= 1'b1;
            end
            // A frame open when the epoch ends is not continued.
            if (link_state == LINK_UP && link_fault && (tx_frame_open || (send_accept && !s_send_tlast)))
                tx_frame_tainted <= 1'b1;
        end
    end

    // ------------------------------------------------------------------
    // aclk: link state machine and faults
    // ------------------------------------------------------------------
    logic [PEER_FAULT_BITS-1:0] fault_now;
    logic reset_request_q;
    logic oversize_seen;

    always_comb begin
        fault_now = '0;
        fault_now[PEER_FAULT_CHANNEL_DOWN]      = !channel_up_a;
        fault_now[PEER_FAULT_HARD_ERROR]        = user_fault_a[0];
        fault_now[PEER_FAULT_INTEGRITY]         = user_fault_a[1];
        fault_now[PEER_FAULT_INTEGRITY_MISSING] = user_fault_a[2];
        fault_now[PEER_FAULT_RX_OVERFLOW]       = user_fault_a[3];
        fault_now[PEER_FAULT_OVERSIZE_FRAME]    = commit_frame_oversize || oversize_seen;
        fault_now[PEER_FAULT_PHY_NOT_READY]     = !phy_ready_a;
        fault_now[PEER_FAULT_RESET_REQUEST]     = control.reset_request && !reset_request_q;
    end

    // A fault ends the epoch when the link is up; a fault (other than the
    // channel simply being down) while waiting also restarts the core so a
    // persistent condition is cleared.
    always_comb begin
        link_fault = 1'b0;
        if (link_state == LINK_UP)
            link_fault = |fault_now;
        else if (link_state == LINK_DOWN)
            link_fault = channel_up_a && |(fault_now & ~(PEER_FAULT_BITS'(1) << PEER_FAULT_CHANNEL_DOWN));
    end

    logic [31:0] epoch;
    logic [PEER_FAULT_BITS-1:0] fault_sticky;
    logic [PEER_FAULT_BITS-1:0] last_fault;
    logic [31:0] epochs_ended;

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            link_state <= LINK_RETRAIN;
            retrain_request <= 1'b1;
            retrain_count <= '0;
            stable_count <= '0;
            commit_flush <= 1'b0;
            epoch <= '0;
            epochs_ended <= '0;
            fault_sticky <= '0;
            last_fault <= '0;
            reset_request_q <= 1'b0;
            oversize_seen <= 1'b0;
        end else begin
            commit_flush <= 1'b0;
            reset_request_q <= control.reset_request;
            if (commit_frame_oversize)
                oversize_seen <= 1'b1;
            if (control.clear_faults)
                fault_sticky <= '0;
            if (link_state == LINK_UP)
                fault_sticky <= fault_sticky | fault_now;

            case (link_state)
                LINK_DOWN: begin
                    if (link_fault || control.reset_request) begin
                        link_state <= LINK_RETRAIN;
                        retrain_request <= 1'b1;
                        retrain_count <= '0;
                        commit_flush <= 1'b1;
                    end else if (channel_up_a && phy_ready_a && |fault_now == 1'b0) begin
                        if (stable_count == ($bits(stable_count))'(OPERATIONAL_DELAY)) begin
                            link_state <= LINK_UP;
                            epoch <= epoch + 1'b1;
                            fault_sticky <= '0;
                        end else begin
                            stable_count <= stable_count + 1'b1;
                        end
                    end else begin
                        stable_count <= '0;
                    end
                end
                LINK_UP: begin
                    if (link_fault) begin
                        link_state <= LINK_RETRAIN;
                        retrain_request <= 1'b1;
                        retrain_count <= '0;
                        commit_flush <= 1'b1;
                        last_fault <= fault_now;
                        fault_sticky <= fault_sticky | fault_now;
                        epochs_ended <= epochs_ended + 1'b1;
                    end
                end
                default: begin   // LINK_RETRAIN
                    stable_count <= '0;
                    oversize_seen <= 1'b0;
                    if (retrain_count == ($bits(retrain_count))'(RETRAIN_HOLD_CYCLES)) begin
                        if (!control.reset_request) begin
                            retrain_request <= 1'b0;
                            link_state <= LINK_DOWN;
                        end
                    end else begin
                        retrain_count <= retrain_count + 1'b1;
                    end
                end
            endcase
        end
    end

    // ------------------------------------------------------------------
    // aclk counters
    // ------------------------------------------------------------------
    logic [63:0] rx_frames, rx_beats, tx_frames, tx_beats, pause_cycles;
    logic [31:0] rx_dropped_frames, tx_discarded_beats;
    logic [15:0] rx_high_water;

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            rx_frames <= '0;
            rx_beats <= '0;
            tx_frames <= '0;
            tx_beats <= '0;
            pause_cycles <= '0;
            rx_dropped_frames <= '0;
            tx_discarded_beats <= '0;
            rx_high_water <= '0;
        end else begin
            if (m_recv_tvalid && m_recv_tready) begin
                rx_beats <= rx_beats + 1'b1;
                if (m_recv_tlast)
                    rx_frames <= rx_frames + 1'b1;
            end
            if (tx_fifo_wr_en) begin
                tx_beats <= tx_beats + 1'b1;
                if (s_send_tlast)
                    tx_frames <= tx_frames + 1'b1;
            end
            if (send_accept && !tx_pass)
                tx_discarded_beats <= tx_discarded_beats + 1'b1;
            if (prog_full_a)
                pause_cycles <= pause_cycles + 1'b1;
            rx_dropped_frames <= rx_dropped_frames +
                32'(commit_frame_dropped) +
                32'(commit_flush_done ? commit_flushed_frames : 16'd0) +
                32'(rx_drained_last);
            if (control.clear_faults)
                rx_high_water <= '0;
            else if (16'(rx_fifo_rd_count) > rx_high_water)
                rx_high_water <= 16'(rx_fifo_rd_count);
        end
    end

    always_comb begin
        status = '0;
        status.link_up = link_state == LINK_UP;
        status.lane_up = lane_up_a;
        status.channel_up = channel_up_a;
        status.epoch = epoch;
        status.fault = fault_sticky;
        status.last_fault = last_fault;
        status.epochs_ended = epochs_ended;
        status.rx_frames = rx_frames;
        status.rx_beats = rx_beats;
        status.rx_dropped_frames = rx_dropped_frames;
        status.tx_frames = tx_frames;
        status.tx_beats = tx_beats;
        status.tx_discarded_beats = tx_discarded_beats;
        status.integrity_errors = integrity_errors_a;
        status.soft_errors = soft_errors_a;
        status.hard_errors = hard_errors_a;
        status.pause_requests = pause_requests_a;
        status.pause_cycles = pause_cycles;
        status.rx_buffer_high_water = rx_high_water;
        status.rx_buffer_capacity = 16'(RX_FIFO_DEPTH);
    end

    initial begin
        if (RX_PAUSE_THRESHOLD >= RX_FIFO_DEPTH)
            $fatal(1, "peer_aurora_transport pause threshold must be below the receive depth");
    end

    wire _unused = ^control.loopback;
endmodule
