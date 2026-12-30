`timescale 1ns / 1ps

import lynxTypes::*;
import coyote_peer_pkg::*;

// Coyote peer backend: Aurora 64B/66B on a Versal GTM QSFP cage (V80).
//
// The block design peer_aurora_gtm (hw/bd/versal/cr_peer_aurora_gtm.tcl)
// holds the Aurora core, the GTM transceiver wizard, the reference-clock
// buffer and the 100 MHz initialization clock derived from the shell clock.
// This module maps the core's ascending vectors to the transport byte order
// and instantiates the board-independent transport.
//
// Link: four bonded lanes at 25.78125 Gb/s from a 322.265625 MHz reference,
// framing with Immediate NFC and CRC. Wire contract:
// aurora64b66b-4x25g78-nfc-crc-bytelane, version 1.
module peer_backend_aurora_gtm #(
    parameter int RX_FIFO_DEPTH = 1024,
    parameter int RX_PAUSE_THRESHOLD = 768,
    parameter int COMMIT_DEPTH = 256,
    parameter int MAX_FRAME_BEATS = 128
) (
    input  logic                sys_clk,      // free-running shell clock, clock-wizard input
    input  logic                aclk,
    input  logic                aresetn,

    input  logic                gt_refclk_p,
    input  logic                gt_refclk_n,
    input  logic [3:0]          gt_rxp_in,
    input  logic [3:0]          gt_rxn_in,
    output logic [3:0]          gt_txp_out,
    output logic [3:0]          gt_txn_out,

    AXI4S.m                     m_axis_peer_recv,
    AXI4S.s                     s_axis_peer_send,
    output peer_link_status_t   peer_status,
    input  peer_link_control_t  peer_control
);
    logic init_clk;
    logic init_clk_locked;
    logic user_clk;
    logic pma_init;
    logic reset_pb;
    logic channel_up;
    logic hard_err;
    logic soft_err;
    logic crc_valid;
    logic crc_pass_fail_n;
    logic gt_powergood;
    logic tx_reset_done;
    logic rx_reset_done;
    logic [0:3] ip_lane_up;
    logic [3:0] lane_up;

    logic [0:255] ip_tx_tdata;
    logic [0:31]  ip_tx_tkeep;
    logic         ip_tx_tlast;
    logic         ip_tx_tvalid;
    logic         ip_tx_tready;
    logic [0:255] ip_rx_tdata;
    logic [0:31]  ip_rx_tkeep;
    logic         ip_rx_tlast;
    logic         ip_rx_tvalid;
    logic [0:15]  ip_nfc_tdata;
    logic         ip_nfc_tvalid;
    logic         ip_nfc_tready;

    logic [255:0] tx_tdata;
    logic [31:0]  tx_tkeep;
    logic [255:0] rx_tdata;
    logic [31:0]  rx_tkeep;
    logic [15:0]  nfc_tdata;

    // The initialization clock comes from a clock wizard; hold the
    // initialization sequence until it is locked.
    logic sys_reset_init;
    xpm_cdc_async_rst #(.DEST_SYNC_FF(4), .INIT_SYNC_FF(0), .RST_ACTIVE_HIGH(1))
        u_init_reset (.src_arst(!aresetn || !init_clk_locked), .dest_clk(init_clk),
                      .dest_arst(sys_reset_init));

    peer_aurora_gtm inst_core (
        .gt_refclk_clk_p      (gt_refclk_p),
        .gt_refclk_clk_n      (gt_refclk_n),
        .gt_serial_grx_p      (gt_rxp_in),
        .gt_serial_grx_n      (gt_rxn_in),
        .gt_serial_gtx_p      (gt_txp_out),
        .gt_serial_gtx_n      (gt_txn_out),
        .sys_clk              (sys_clk),
        .init_clk_out         (init_clk),
        .init_clk_locked      (init_clk_locked),
        .user_clk_out         (user_clk),
        .pma_init             (pma_init),
        .reset_pb             (reset_pb),
        .power_down           (1'b0),
        .rx_datapath_reset    (1'b0),
        .tx_datapath_reset    (1'b0),
        .s_axi_tx_tdata       (ip_tx_tdata),
        .s_axi_tx_tkeep       (ip_tx_tkeep),
        .s_axi_tx_tlast       (ip_tx_tlast),
        .s_axi_tx_tvalid      (ip_tx_tvalid),
        .s_axi_tx_tready      (ip_tx_tready),
        .m_axi_rx_tdata       (ip_rx_tdata),
        .m_axi_rx_tkeep       (ip_rx_tkeep),
        .m_axi_rx_tlast       (ip_rx_tlast),
        .m_axi_rx_tvalid      (ip_rx_tvalid),
        .s_axi_nfc_tdata      (ip_nfc_tdata),
        .s_axi_nfc_tvalid     (ip_nfc_tvalid),
        .s_axi_nfc_tready     (ip_nfc_tready),
        .crc_valid            (crc_valid),
        .crc_pass_fail_n      (crc_pass_fail_n),
        .channel_up           (channel_up),
        .lane_up              (ip_lane_up),
        .hard_err             (hard_err),
        .soft_err             (soft_err),
        .gt_powergood         (gt_powergood),
        .tx_reset_done        (tx_reset_done),
        .rx_reset_done        (rx_reset_done),
        .sys_reset_out        (),
        .link_reset_out       ()
    );

    peer_aurora_byte_lanes inst_byte_lanes (
        .tx_tdata(tx_tdata), .tx_tkeep(tx_tkeep),
        .ip_tx_tdata(ip_tx_tdata), .ip_tx_tkeep(ip_tx_tkeep),
        .ip_rx_tdata(ip_rx_tdata), .ip_rx_tkeep(ip_rx_tkeep),
        .rx_tdata(rx_tdata), .rx_tkeep(rx_tkeep),
        .ip_lane_up(ip_lane_up), .lane_up(lane_up)
    );

    // The NFC command is a 16-bit pause value; both of its byte orders are
    // the same for the values the controller uses (0 and all ones).
    for (genvar i = 0; i < 16; i++) begin : g_nfc
        assign ip_nfc_tdata[i] = nfc_tdata[15 - i];
    end

    peer_aurora_transport #(
        .INTEGRITY_CHECK(1'b1),
        .RX_FIFO_DEPTH(RX_FIFO_DEPTH),
        .RX_PAUSE_THRESHOLD(RX_PAUSE_THRESHOLD),
        .COMMIT_DEPTH(COMMIT_DEPTH),
        .MAX_FRAME_BEATS(MAX_FRAME_BEATS)
    ) inst_transport (
        .init_clk(init_clk),
        .sys_reset(sys_reset_init),
        .core_pma_init(pma_init),
        .core_reset_pb(reset_pb),
        .core_phy_ready(gt_powergood && tx_reset_done && rx_reset_done),
        .user_clk(user_clk),
        .core_tx_tdata(tx_tdata),
        .core_tx_tkeep(tx_tkeep),
        .core_tx_tlast(ip_tx_tlast),
        .core_tx_tvalid(ip_tx_tvalid),
        .core_tx_tready(ip_tx_tready),
        .core_rx_tdata(rx_tdata),
        .core_rx_tkeep(rx_tkeep),
        .core_rx_tlast(ip_rx_tlast),
        .core_rx_tvalid(ip_rx_tvalid),
        .core_nfc_tdata(nfc_tdata),
        .core_nfc_tvalid(ip_nfc_tvalid),
        .core_nfc_tready(ip_nfc_tready),
        .core_channel_up(channel_up),
        .core_lane_up(lane_up),
        .core_hard_err(hard_err),
        .core_soft_err(soft_err),
        .core_crc_valid(crc_valid),
        .core_crc_pass(crc_pass_fail_n),
        .aclk(aclk),
        .aresetn(aresetn),
        .s_send_tdata(s_axis_peer_send.tdata),
        .s_send_tkeep(s_axis_peer_send.tkeep),
        .s_send_tlast(s_axis_peer_send.tlast),
        .s_send_tvalid(s_axis_peer_send.tvalid),
        .s_send_tready(s_axis_peer_send.tready),
        .m_recv_tdata(m_axis_peer_recv.tdata),
        .m_recv_tkeep(m_axis_peer_recv.tkeep),
        .m_recv_tlast(m_axis_peer_recv.tlast),
        .m_recv_tvalid(m_axis_peer_recv.tvalid),
        .m_recv_tready(m_axis_peer_recv.tready),
        .status(peer_status),
        .control(peer_control)
    );
endmodule
