// SPDX-License-Identifier: MIT
// Copyright (c) 2026, Systems Group, ETH Zurich
`timescale 1ns/1ps

// Behavioural stand-ins for the AXI4-Stream register slice IPs used by
// meta_reg and axis_reg: one registered stage in each direction of transfer
// (output valid/data from flops; input ready from the output stage only).
module rs_model #(parameter int W = 8) (
    input  logic         aclk,
    input  logic         aresetn,
    input  logic         s_valid,
    output logic         s_ready,
    input  logic [W-1:0] s_data,
    output logic         m_valid,
    input  logic         m_ready,
    output logic [W-1:0] m_data
);
    logic         valid_q = 1'b0;
    logic [W-1:0] data_q;
    assign s_ready = !valid_q || m_ready;
    assign m_valid = valid_q;
    assign m_data = data_q;
    always_ff @(posedge aclk) begin
        if (!aresetn) valid_q <= 1'b0;
        else if (s_ready) begin
            valid_q <= s_valid;
            if (s_valid) data_q <= s_data;
        end
    end
endmodule

module axis_register_slice_meta_8 (
    input logic aclk, input logic aresetn,
    input logic s_axis_tvalid, output logic s_axis_tready, input logic [7:0] s_axis_tdata,
    output logic m_axis_tvalid, input logic m_axis_tready, output logic [7:0] m_axis_tdata
);
    rs_model #(.W(8)) inst (.aclk, .aresetn, .s_valid(s_axis_tvalid), .s_ready(s_axis_tready),
        .s_data(s_axis_tdata), .m_valid(m_axis_tvalid), .m_ready(m_axis_tready), .m_data(m_axis_tdata));
endmodule

module axis_register_slice_meta_16 (
    input logic aclk, input logic aresetn,
    input logic s_axis_tvalid, output logic s_axis_tready, input logic [15:0] s_axis_tdata,
    output logic m_axis_tvalid, input logic m_axis_tready, output logic [15:0] m_axis_tdata
);
    rs_model #(.W(16)) inst (.aclk, .aresetn, .s_valid(s_axis_tvalid), .s_ready(s_axis_tready),
        .s_data(s_axis_tdata), .m_valid(m_axis_tvalid), .m_ready(m_axis_tready), .m_data(m_axis_tdata));
endmodule

module axis_register_slice_meta_32 (
    input logic aclk, input logic aresetn,
    input logic s_axis_tvalid, output logic s_axis_tready, input logic [31:0] s_axis_tdata,
    output logic m_axis_tvalid, input logic m_axis_tready, output logic [31:0] m_axis_tdata
);
    rs_model #(.W(32)) inst (.aclk, .aresetn, .s_valid(s_axis_tvalid), .s_ready(s_axis_tready),
        .s_data(s_axis_tdata), .m_valid(m_axis_tvalid), .m_ready(m_axis_tready), .m_data(m_axis_tdata));
endmodule

module axis_register_slice_meta_56 (
    input logic aclk, input logic aresetn,
    input logic s_axis_tvalid, output logic s_axis_tready, input logic [55:0] s_axis_tdata,
    output logic m_axis_tvalid, input logic m_axis_tready, output logic [55:0] m_axis_tdata
);
    rs_model #(.W(56)) inst (.aclk, .aresetn, .s_valid(s_axis_tvalid), .s_ready(s_axis_tready),
        .s_data(s_axis_tdata), .m_valid(m_axis_tvalid), .m_ready(m_axis_tready), .m_data(m_axis_tdata));
endmodule

module axis_register_slice_meta_64 (
    input logic aclk, input logic aresetn,
    input logic s_axis_tvalid, output logic s_axis_tready, input logic [63:0] s_axis_tdata,
    output logic m_axis_tvalid, input logic m_axis_tready, output logic [63:0] m_axis_tdata
);
    rs_model #(.W(64)) inst (.aclk, .aresetn, .s_valid(s_axis_tvalid), .s_ready(s_axis_tready),
        .s_data(s_axis_tdata), .m_valid(m_axis_tvalid), .m_ready(m_axis_tready), .m_data(m_axis_tdata));
endmodule

module axis_register_slice_meta_72 (
    input logic aclk, input logic aresetn,
    input logic s_axis_tvalid, output logic s_axis_tready, input logic [71:0] s_axis_tdata,
    output logic m_axis_tvalid, input logic m_axis_tready, output logic [71:0] m_axis_tdata
);
    rs_model #(.W(72)) inst (.aclk, .aresetn, .s_valid(s_axis_tvalid), .s_ready(s_axis_tready),
        .s_data(s_axis_tdata), .m_valid(m_axis_tvalid), .m_ready(m_axis_tready), .m_data(m_axis_tdata));
endmodule

module axis_register_slice_meta_96 (
    input logic aclk, input logic aresetn,
    input logic s_axis_tvalid, output logic s_axis_tready, input logic [95:0] s_axis_tdata,
    output logic m_axis_tvalid, input logic m_axis_tready, output logic [95:0] m_axis_tdata
);
    rs_model #(.W(96)) inst (.aclk, .aresetn, .s_valid(s_axis_tvalid), .s_ready(s_axis_tready),
        .s_data(s_axis_tdata), .m_valid(m_axis_tvalid), .m_ready(m_axis_tready), .m_data(m_axis_tdata));
endmodule

module axis_register_slice_meta_128 (
    input logic aclk, input logic aresetn,
    input logic s_axis_tvalid, output logic s_axis_tready, input logic [127:0] s_axis_tdata,
    output logic m_axis_tvalid, input logic m_axis_tready, output logic [127:0] m_axis_tdata
);
    rs_model #(.W(128)) inst (.aclk, .aresetn, .s_valid(s_axis_tvalid), .s_ready(s_axis_tready),
        .s_data(s_axis_tdata), .m_valid(m_axis_tvalid), .m_ready(m_axis_tready), .m_data(m_axis_tdata));
endmodule

module axis_register_slice_meta_256 (
    input logic aclk, input logic aresetn,
    input logic s_axis_tvalid, output logic s_axis_tready, input logic [255:0] s_axis_tdata,
    output logic m_axis_tvalid, input logic m_axis_tready, output logic [255:0] m_axis_tdata
);
    rs_model #(.W(256)) inst (.aclk, .aresetn, .s_valid(s_axis_tvalid), .s_ready(s_axis_tready),
        .s_data(s_axis_tdata), .m_valid(m_axis_tvalid), .m_ready(m_axis_tready), .m_data(m_axis_tdata));
endmodule

module axis_register_slice_meta_512 (
    input logic aclk, input logic aresetn,
    input logic s_axis_tvalid, output logic s_axis_tready, input logic [511:0] s_axis_tdata,
    output logic m_axis_tvalid, input logic m_axis_tready, output logic [511:0] m_axis_tdata
);
    rs_model #(.W(512)) inst (.aclk, .aresetn, .s_valid(s_axis_tvalid), .s_ready(s_axis_tready),
        .s_data(s_axis_tdata), .m_valid(m_axis_tvalid), .m_ready(m_axis_tready), .m_data(m_axis_tdata));
endmodule

module axis_register_slice_512 (
    input logic aclk, input logic aresetn,
    input logic s_axis_tvalid, output logic s_axis_tready, input logic [511:0] s_axis_tdata,
    input logic [63:0] s_axis_tkeep, input logic s_axis_tlast,
    output logic m_axis_tvalid, input logic m_axis_tready, output logic [511:0] m_axis_tdata,
    output logic [63:0] m_axis_tkeep, output logic m_axis_tlast
);
    rs_model #(.W(577)) inst (.aclk, .aresetn, .s_valid(s_axis_tvalid), .s_ready(s_axis_tready),
        .s_data({s_axis_tlast, s_axis_tkeep, s_axis_tdata}), .m_valid(m_axis_tvalid),
        .m_ready(m_axis_tready), .m_data({m_axis_tlast, m_axis_tkeep, m_axis_tdata}));
endmodule
