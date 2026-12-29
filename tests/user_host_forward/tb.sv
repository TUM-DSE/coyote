// SPDX-License-Identifier: MIT
// Copyright (c) 2026, Systems Group, ETH Zurich
`timescale 1ns/1ps

import lynxTypes::*;

// Uncredited application host streams: data passes in both directions without
// any request from this vFPGA, and requests are still split at PMTU_HOST.
module tb;
    logic aclk = 0, aresetn = 0;
    always #5 aclk = ~aclk;

    metaIntf #(.STYPE(req_t)) rd_req(aclk, aresetn), rd_out(aclk, aresetn);
    metaIntf #(.STYPE(req_t)) wr_req(aclk, aresetn), wr_out(aclk, aresetn);
    AXI4S rd_in(aclk, aresetn), wr_app_out(aclk, aresetn);
    AXI4SR rd_app[1](aclk, aresetn);
    AXI4SR wr_app[1](aclk, aresetn);

    local_forward_host_rd rd (.s_req(rd_req), .m_req(rd_out), .s_axis(rd_in),
                              .m_axis(rd_app), .aclk(aclk), .aresetn(aresetn));
    local_forward_host_wr wr (.s_req(wr_req), .m_req(wr_out), .s_axis(wr_app),
                              .m_axis(wr_app_out), .aclk(aclk), .aresetn(aresetn));

    localparam int BEATS = 7;

    task automatic check_requests(input bit write, input longint length,
                                  input longint vaddr);
        req_t request, got;
        longint remaining = length, address = vaddr;
        request = '0;
        request.vaddr = VADDR_BITS'(vaddr);
        request.len = LEN_BITS'(length);
        request.last = 1'b1;
        request.host = 1'b1;
        @(negedge aclk);
        if (write) begin wr_req.data = request; wr_req.valid = 1; end
        else begin rd_req.data = request; rd_req.valid = 1; end
        while (write ? !wr_req.ready : !rd_req.ready) @(negedge aclk);
        @(posedge aclk);
        @(negedge aclk);
        wr_req.valid = 0;
        rd_req.valid = 0;
        while (remaining > 0) begin
            wr_out.ready = 1;
            rd_out.ready = 1;
            while (write ? !wr_out.valid : !rd_out.valid) @(negedge aclk);
            got = write ? wr_out.data : rd_out.data;
            @(posedge aclk);
            @(negedge aclk);
            wr_out.ready = 0;
            rd_out.ready = 0;
            if (longint'(got.vaddr) != address ||
                longint'(got.len) != (remaining > PMTU_HOST ? PMTU_HOST : remaining) ||
                got.last != (remaining <= PMTU_HOST))
                $fatal(1, "parsed request mismatch at %h: len %0d last %b",
                       got.vaddr, got.len, got.last);
            address += PMTU_HOST;
            remaining -= PMTU_HOST;
        end
    endtask

    initial begin
        rd_req.valid = 0; wr_req.valid = 0; rd_out.ready = 0; wr_out.ready = 0;
        rd_in.tvalid = 0; rd_in.tdata = '0; rd_in.tkeep = '0; rd_in.tlast = 0;
        wr_app[0].tvalid = 0; wr_app[0].tdata = '0; wr_app[0].tkeep = '0;
        wr_app[0].tlast = 0; wr_app[0].tid = '0;
        rd_app[0].tready = 1; wr_app_out.tready = 1;
        repeat (3) @(negedge aclk);
        aresetn = 1;
        repeat (2) @(negedge aclk);

        // No request has been issued: both directions still pass data, with
        // back-pressure, in order, and only through a register (nothing
        // reaches an output in the cycle it is offered).
        @(negedge aclk);
        rd_in.tdata = 512'h100; rd_in.tkeep = '1; rd_in.tvalid = 1;
        wr_app[0].tdata = 512'h200; wr_app[0].tkeep = '1; wr_app[0].tid = 6'h2a;
        wr_app[0].tvalid = 1;
        #1;
        if (rd_app[0].tvalid || wr_app_out.tvalid)
            $fatal(1, "host stream passes the region boundary without a register");
        rd_in.tvalid = 0; wr_app[0].tvalid = 0;
        @(posedge aclk);
        fork
            begin : rd_producer
                for (int beat = 0; beat < BEATS; beat++) begin
                    @(negedge aclk);
                    rd_in.tdata = 512'(beat + 16'h100);
                    rd_in.tkeep = beat == BEATS - 1 ? 64'h0f : '1;
                    rd_in.tlast = beat == BEATS - 1;
                    rd_in.tvalid = 1;
                    @(posedge aclk);
                    while (!rd_in.tready) @(posedge aclk);
                end
                @(negedge aclk);
                rd_in.tvalid = 0;
            end
            begin : wr_producer
                for (int beat = 0; beat < BEATS; beat++) begin
                    @(negedge aclk);
                    wr_app[0].tdata = 512'(beat + 16'h200);
                    wr_app[0].tkeep = '1;
                    wr_app[0].tlast = beat == BEATS - 1;
                    wr_app[0].tid = 6'h2a;
                    wr_app[0].tvalid = 1;
                    @(posedge aclk);
                    while (!wr_app[0].tready) @(posedge aclk);
                end
                @(negedge aclk);
                wr_app[0].tvalid = 0;
            end
            begin : consumers
                int rd_got = 0, wr_got = 0, cycle = 0;
                while (rd_got < BEATS || wr_got < BEATS) begin
                    @(negedge aclk);
                    rd_app[0].tready = (cycle % 3) != 1;
                    wr_app_out.tready = (cycle % 4) != 2;
                    cycle++;
                    @(posedge aclk);
                    if (rd_app[0].tvalid && rd_app[0].tready) begin
                        if (rd_app[0].tdata != 512'(rd_got + 16'h100) ||
                            rd_app[0].tlast != (rd_got == BEATS - 1) ||
                            rd_app[0].tkeep != (rd_got == BEATS - 1 ? 64'h0f : '1) ||
                            rd_app[0].tid != '0)
                            $fatal(1, "host input beat %0d wrong", rd_got);
                        rd_got++;
                    end
                    if (wr_app_out.tvalid && wr_app_out.tready) begin
                        if (wr_app_out.tdata != 512'(wr_got + 16'h200) ||
                            wr_app_out.tlast != (wr_got == BEATS - 1))
                            $fatal(1, "application output beat %0d wrong", wr_got);
                        wr_got++;
                    end
                end
            end
        join
        @(negedge aclk);
        rd_app[0].tready = 1; wr_app_out.tready = 1;

        check_requests(1'b0, 9000, 48'h1000);
        check_requests(1'b1, 320, 48'h8000);
        check_requests(1'b1, 4096, 48'h20000);
        $display("local_forward_host_rd/wr: PASS");
        $finish;
    end

    initial begin
        #100000;
        $fatal(1, "timeout");
    end
endmodule
