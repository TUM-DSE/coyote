// SPDX-License-Identifier: MIT
// Copyright (c) 2026, Systems Group, ETH Zurich
`timescale 1ns/1ps

// Behavioural model of xpm_cdc_handshake (DEST_EXT_HSK = 1) for Verilator:
// the request flag crosses DEST_SYNC_FF flops, the acknowledge SRC_SYNC_FF
// flops; the payload is frozen while the request is up.
module xpm_cdc_handshake #(
    parameter int DEST_EXT_HSK = 1,
    parameter int DEST_SYNC_FF = 4,
    parameter int INIT_SYNC_FF = 0,
    parameter int SIM_ASSERT_CHK = 0,
    parameter int SRC_SYNC_FF = 4,
    parameter int WIDTH = 1
) (
    input  logic             src_clk,
    input  logic [WIDTH-1:0] src_in,
    input  logic             src_send,
    output logic             src_rcv,
    input  logic             dest_clk,
    output logic             dest_req,
    input  logic             dest_ack,
    output logic [WIDTH-1:0] dest_out
);
    logic             src_sendd = 0;
    logic [WIDTH-1:0] src_hsdata = '0;
    logic [DEST_SYNC_FF-1:0] req_sync = '0;
    logic [SRC_SYNC_FF-1:0]  ack_sync = '0;
    logic dest_req_ff = 0, dest_ackd = 0;

    initial begin
        if (DEST_EXT_HSK != 1) $fatal(1, "model supports DEST_EXT_HSK = 1 only");
    end

    always_ff @(posedge src_clk) begin
        src_sendd <= src_send;
        if (!src_sendd) src_hsdata <= src_in;
        ack_sync <= {ack_sync[SRC_SYNC_FF-2:0], dest_ackd};
    end
    assign src_rcv = ack_sync[SRC_SYNC_FF-1];

    always_ff @(posedge dest_clk) begin
        req_sync <= {req_sync[DEST_SYNC_FF-2:0], src_sendd};
        dest_req_ff <= req_sync[DEST_SYNC_FF-1];
        if (req_sync[DEST_SYNC_FF-1] && !dest_req_ff) dest_out <= src_hsdata;
        dest_ackd <= dest_ack;
    end
    assign dest_req = dest_req_ff;
endmodule
