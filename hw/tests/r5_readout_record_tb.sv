/**
 * This file is part of the Coyote <https://github.com/fpgasystems/Coyote>
 *
 * MIT Licence
 * Copyright (c) 2026, Systems Group, ETH Zurich
 * All rights reserved.
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
`timescale 1ns / 1ps

/**
 * Record writer of the R5 provider mover (READOUT_RECORD). ENABLED selects the parameter.
 * With ENABLED = 0 a held record must not be written or popped. With ENABLED = 1 each 32-byte
 * record is one burst at its address, the beats carry the record in order, the last beat is
 * flagged, every byte is strobed, and the record is popped once after the write response. A
 * SLVERR response is reported in the event and the record is still popped.
 */
module r5_readout_record_tb #(
    parameter integer DATA_BITS = 128,
    parameter integer ENABLED = 1
);
    localparam integer REC_BITS = 256;
    localparam integer BEATS = REC_BITS / DATA_BITS;
    localparam integer BYTES = DATA_BITS / 8;
    localparam integer MAX_LOG = 64;

    logic aclk = 1'b0;
    logic aresetn = 1'b0;
    always #5 aclk = ~aclk;

    logic        rec_valid = 1'b0;
    logic [31:0] rec_address = '0;
    logic [255:0] rec_data = '0;
    wire         rec_pop;
    wire         rec_event;
    wire [7:0]   rec_event_result;

    wire [31:0]          m_axi_awaddr;
    wire [7:0]           m_axi_awlen;
    wire [2:0]           m_axi_awsize;
    wire [1:0]           m_axi_awburst;
    wire [3:0]           m_axi_awcache;
    wire [2:0]           m_axi_awprot;
    wire                 m_axi_awvalid;
    logic                m_axi_awready = 1'b1;
    wire [DATA_BITS-1:0] m_axi_wdata;
    wire [DATA_BITS/8-1:0] m_axi_wstrb;
    wire                 m_axi_wlast;
    wire                 m_axi_wvalid;
    logic                m_axi_wready = 1'b1;
    logic [1:0]          m_axi_bresp = 2'b00;
    logic                m_axi_bvalid = 1'b0;
    wire                 m_axi_bready;
    wire [31:0]          m_axi_araddr;
    wire [7:0]           m_axi_arlen;
    wire [2:0]           m_axi_arsize;
    wire [1:0]           m_axi_arburst;
    wire [3:0]           m_axi_arcache;
    wire [2:0]           m_axi_arprot;
    wire                 m_axi_arvalid;
    logic                m_axi_arready = 1'b1;
    logic [DATA_BITS-1:0] m_axi_rdata = '0;
    logic [1:0]          m_axi_rresp = 2'b00;
    logic                m_axi_rlast = 1'b0;
    logic                m_axi_rvalid = 1'b0;
    wire                 m_axi_rready;

    logic [1:0] cfg_bresp = 2'b00;

    r5_provider_mover #(
        .DATA_BITS(DATA_BITS),
        .READOUT_RECORD(ENABLED)
    ) dut (
        .aclk(aclk), .aresetn(aresetn), .epoch(32'd0),
        .rx_arm(1'b0), .rx_arm_address(32'd0), .rx_arm_capacity(13'd0), .rx_arm_descriptor(32'd0),
        .rx_armed(), .rx_busy(), .rx_ready(1'b0), .rx_head_beats(7'd0), .rx_head_bytes(13'd0),
        .rx_head_token(32'd0), .rx_head_generation(32'd0), .rx_read_enable(), .rx_read_beat(),
        .rx_read_data('0), .rx_pop(), .rx_event(), .rx_event_result(),
        .tx_pull(1'b0), .tx_pull_address(32'd0), .tx_pull_completion(32'd0), .tx_pull_bytes(13'd0),
        .tx_pull_data_bytes(13'd0), .tx_pull_id('0), .tx_pending(), .tx_busy(), .tx_accept(),
        .tx_space(1'b0), .tx_token(32'd0), .tx_write_enable(), .tx_write_beat(), .tx_write_bytes(),
        .tx_write_data(), .tx_commit(), .tx_event(), .tx_event_result(),
        .rec_valid(rec_valid), .rec_address(rec_address), .rec_data(rec_data),
        .rec_pop(rec_pop), .rec_event(rec_event), .rec_event_result(rec_event_result),
        .m_axi_awaddr(m_axi_awaddr), .m_axi_awlen(m_axi_awlen), .m_axi_awsize(m_axi_awsize),
        .m_axi_awburst(m_axi_awburst), .m_axi_awcache(m_axi_awcache), .m_axi_awprot(m_axi_awprot),
        .m_axi_awvalid(m_axi_awvalid), .m_axi_awready(m_axi_awready),
        .m_axi_wdata(m_axi_wdata), .m_axi_wstrb(m_axi_wstrb), .m_axi_wlast(m_axi_wlast),
        .m_axi_wvalid(m_axi_wvalid), .m_axi_wready(m_axi_wready),
        .m_axi_bresp(m_axi_bresp), .m_axi_bvalid(m_axi_bvalid), .m_axi_bready(m_axi_bready),
        .m_axi_araddr(m_axi_araddr), .m_axi_arlen(m_axi_arlen), .m_axi_arsize(m_axi_arsize),
        .m_axi_arburst(m_axi_arburst), .m_axi_arcache(m_axi_arcache), .m_axi_arprot(m_axi_arprot),
        .m_axi_arvalid(m_axi_arvalid), .m_axi_arready(m_axi_arready),
        .m_axi_rdata(m_axi_rdata), .m_axi_rresp(m_axi_rresp), .m_axi_rlast(m_axi_rlast),
        .m_axi_rvalid(m_axi_rvalid), .m_axi_rready(m_axi_rready)
    );

    // Slave-side logs, one entry per accepted AW / W beat / pop / event.
    integer aw_count = 0;
    logic [31:0] aw_addr_log [0:MAX_LOG-1];
    logic [7:0]  aw_len_log [0:MAX_LOG-1];
    integer w_count = 0;
    logic [DATA_BITS-1:0] w_data_log [0:MAX_LOG*BEATS-1];
    logic [DATA_BITS/8-1:0] w_strb_log [0:MAX_LOG*BEATS-1];
    logic w_last_log [0:MAX_LOG*BEATS-1];
    integer pop_count = 0;
    integer event_count = 0;
    logic [7:0] event_log [0:MAX_LOG-1];
    integer fails = 0;

    always @(posedge aclk) begin
        if (aresetn) begin
            if (m_axi_awvalid && m_axi_awready) begin
                aw_addr_log[aw_count] <= m_axi_awaddr;
                aw_len_log[aw_count] <= m_axi_awlen;
                aw_count <= aw_count + 1;
            end
            if (m_axi_wvalid && m_axi_wready) begin
                w_data_log[w_count] <= m_axi_wdata;
                w_strb_log[w_count] <= m_axi_wstrb;
                w_last_log[w_count] <= m_axi_wlast;
                w_count <= w_count + 1;
            end
            if (rec_pop) pop_count <= pop_count + 1;
            if (rec_event) begin
                event_log[event_count] <= rec_event_result;
                event_count <= event_count + 1;
            end
        end
    end

    // Write response: one cycle after the last beat, with the configured response.
    always @(posedge aclk) begin
        m_axi_bvalid <= 1'b0;
        if (m_axi_wvalid && m_axi_wready && m_axi_wlast) begin
            m_axi_bvalid <= 1'b1;
            m_axi_bresp <= cfg_bresp;
        end
    end

    task automatic check(input bit ok, input string what);
        if (!ok) begin
            fails = fails + 1;
            $display("r5_readout_record_tb: FAIL %s", what);
        end
    endtask

    // Offers one record, waits for its pop, then drops the offer. The event is checked two cycles later.
    task automatic run_record(input logic [31:0] address, input logic [255:0] data,
                              input logic [1:0] resp);
        integer timeout;
        integer aw_base, w_base, pop_base, ev_base, k;
        begin
            aw_base = aw_count;
            w_base = w_count;
            pop_base = pop_count;
            ev_base = event_count;
            cfg_bresp = resp;
            rec_address = address;
            rec_data = data;
            rec_valid = 1'b1;
            timeout = 0;
            @(negedge aclk);
            while (!rec_pop && timeout < 200) begin
                @(negedge aclk);
                timeout = timeout + 1;
            end
            check(rec_pop, "pop never seen");
            rec_valid = 1'b0;
            @(negedge aclk);
            @(negedge aclk);
            check(aw_count == aw_base + 1, "one AW per record");
            check(pop_count == pop_base + 1, "one pop per record");
            check(event_count == ev_base + 1, "one event per record");
            if (aw_count == aw_base + 1) begin
                check(aw_addr_log[aw_base] == address, "AW address");
                check(aw_len_log[aw_base] == BEATS - 1, "AW length");
            end
            if (w_count == w_base + BEATS) begin
                for (k = 0; k < BEATS; k = k + 1) begin
                    check(w_data_log[w_base + k] == data[k*DATA_BITS +: DATA_BITS], "W data");
                    check(w_strb_log[w_base + k] == '1, "W strobe");
                    check(w_last_log[w_base + k] == (k == BEATS - 1), "W last");
                end
            end else begin
                check(0, "W beat count");
            end
            if (event_count == ev_base + 1) begin
                check(event_log[ev_base] == (resp == 2'b00 ? 8'd0 : 8'd14), "event result");
            end
        end
    endtask

    integer hold;
    initial begin
        repeat (4) @(negedge aclk);
        aresetn = 1'b1;
        repeat (3) @(negedge aclk);
        if (ENABLED) begin
            // Three records, each offered after the previous one popped; the last one's response is SLVERR.
            run_record(32'h0000_1000, 256'h0123_4567_89ab_cdef_1122_3344_5566_7788_99aa_bbcc_ddee_ff00_1020_3040_5060_7080, 2'b00);
            run_record(32'h0000_1020, 256'h1111_2222_3333_4444_5555_6666_7777_8888_9999_aaaa_bbbb_cccc_dddd_eeee_ffff_0001, 2'b00);
            run_record(32'h0000_1040, 256'h0f0e_0d0c_0b0a_0908_0706_0504_0302_0100_ffee_ddcc_bbaa_9988_7766_5544_3322_1100, 2'b10);
            check(pop_count == 3, "three pops in total");
        end else begin
            rec_address = 32'h0000_1000;
            rec_data = 256'h5a5a;
            rec_valid = 1'b1;
            repeat (60) @(negedge aclk);
            check(aw_count == 0, "no AW with the writer disabled");
            check(pop_count == 0, "no pop with the writer disabled");
            check(!m_axi_awvalid && !m_axi_wvalid, "channels idle with the writer disabled");
            rec_valid = 1'b0;
        end
        repeat (4) @(negedge aclk);
        if (fails == 0) $display("r5_readout_record_tb: PASS");
        else $display("r5_readout_record_tb: FAILED %0d checks", fails);
        $finish;
    end
endmodule
