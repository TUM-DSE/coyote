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

        // No request has been issued: both directions still pass data.
        for (int beat = 0; beat < 3; beat++) begin
            @(negedge aclk);
            rd_in.tdata = 512'(beat + 16'h100);
            rd_in.tkeep = beat == 2 ? 64'h0f : '1;
            rd_in.tlast = beat == 2;
            rd_in.tvalid = 1;
            wr_app[0].tdata = 512'(beat + 16'h200);
            wr_app[0].tkeep = '1;
            wr_app[0].tlast = beat == 2;
            wr_app[0].tid = 6'h2a;
            wr_app[0].tvalid = 1;
            #1;
            if (!rd_app[0].tvalid || rd_app[0].tdata != rd_in.tdata ||
                rd_app[0].tkeep != rd_in.tkeep || rd_app[0].tlast != rd_in.tlast ||
                rd_app[0].tid != '0 || !rd_in.tready)
                $fatal(1, "host input not forwarded at beat %0d", beat);
            if (!wr_app_out.tvalid || wr_app_out.tdata != wr_app[0].tdata ||
                wr_app_out.tlast != wr_app[0].tlast || !wr_app[0].tready)
                $fatal(1, "application output not forwarded at beat %0d", beat);
            @(posedge aclk);
        end
        @(negedge aclk);
        rd_in.tvalid = 0;
        wr_app[0].tvalid = 0;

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
