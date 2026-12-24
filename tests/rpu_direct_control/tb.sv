// SPDX-License-Identifier: MIT
// Copyright (c) 2026, Systems Group, ETH Zurich
`timescale 1ns/1ps

import lynxTypes::*;

// Block-level check of the R5 direct window: r5_direct_route between a 32-bit R5
// master and a 64-bit accelerator port, shared with a mailbox master through axil_mux2.
//   - identity, version and scratch answer at the route;
//   - the accelerator page reaches the register model one-for-one (one R5 store
//     is one accelerator write, lanes and strobes preserved);
//   - everything else answers DECERR without reaching the accelerator;
//   - while decouple is high nothing is issued or answered, and the access
//     completes after decouple drops;
//   - the mailbox and direct masters both complete under contention.

// Single-outstanding AXI4-Lite master driven by request pulses.
module axil_bfm (
    input  logic        aclk,
    input  logic        aresetn,
    AXI4L.m             bus,
    input  logic        req,
    input  logic        wr,
    input  logic [63:0] addr,
    input  logic [63:0] wdata,
    input  logic [7:0]  wstrb,
    output logic        idle,
    output logic        done,
    output logic [63:0] rdata,
    output logic [1:0]  resp,
    output int          cycles
);
    typedef enum logic [1:0] {B_IDLE, B_ADDR, B_RESP} bst_t;
    bst_t st;
    logic        a_sent, w_sent, q_wr;
    logic [63:0] q_addr, q_wdata;
    logic [7:0]  q_strb;
    int          cnt;

    assign idle = st == B_IDLE;
    assign bus.awaddr = q_addr;
    assign bus.awprot = 3'b000;
    assign bus.awqos = '0;
    assign bus.awregion = '0;
    assign bus.awvalid = st == B_ADDR && q_wr && !a_sent;
    assign bus.wdata = q_wdata;
    assign bus.wstrb = q_strb;
    assign bus.wvalid = st == B_ADDR && q_wr && !w_sent;
    assign bus.bready = st == B_RESP && q_wr;
    assign bus.araddr = q_addr;
    assign bus.arprot = 3'b000;
    assign bus.arqos = '0;
    assign bus.arregion = '0;
    assign bus.arvalid = st == B_ADDR && !q_wr && !a_sent;
    assign bus.rready = st == B_RESP && !q_wr;

    always_ff @(posedge aclk) begin
        done <= 1'b0;
        if (!aresetn) begin
            st <= B_IDLE;
            a_sent <= 1'b0;
            w_sent <= 1'b0;
        end else begin
            case (st)
                B_IDLE: if (req) begin
                    q_addr <= addr;
                    q_wdata <= wdata;
                    q_strb <= wstrb;
                    q_wr <= wr;
                    a_sent <= 1'b0;
                    w_sent <= 1'b0;
                    cnt <= 1;
                    st <= B_ADDR;
                end
                B_ADDR: begin
                    cnt <= cnt + 1;
                    if (q_wr) begin
                        if (bus.awvalid && bus.awready) a_sent <= 1'b1;
                        if (bus.wvalid && bus.wready) w_sent <= 1'b1;
                        if ((a_sent || (bus.awvalid && bus.awready)) &&
                            (w_sent || (bus.wvalid && bus.wready)))
                            st <= B_RESP;
                    end else if (bus.arvalid && bus.arready) begin
                        st <= B_RESP;
                    end
                end
                B_RESP: begin
                    cnt <= cnt + 1;
                    if (q_wr ? bus.bvalid : bus.rvalid) begin
                        resp <= q_wr ? bus.bresp : bus.rresp;
                        rdata <= bus.rdata;
                        done <= 1'b1;
                        cycles <= cnt;
                        st <= B_IDLE;
                    end
                end
                default: st <= B_IDLE;
            endcase
        end
    end
endmodule

// Accelerator register model: 512 x 64-bit registers at 0x000-0xFFF, one outstanding access.
module vfpga_reg_model (
    input logic aclk,
    input logic aresetn,
    AXI4L.s     s_axi
);
    logic [63:0] regs [512];
    int          wcount [512];
    int          rcount [512];
    logic        bv, rv;
    logic [1:0]  bresp;
    logic [63:0] rd;
    logic [8:0]  idx;
    logic        aw_take, w_take;

    assign aw_take = s_axi.awvalid && s_axi.wvalid && !bv;
    assign s_axi.awready = aw_take;
    assign s_axi.wready = aw_take;
    assign s_axi.arready = !rv && !s_axi.awvalid && !s_axi.wvalid;
    assign s_axi.bvalid = bv;
    assign s_axi.bresp = bresp;
    assign s_axi.rvalid = rv;
    assign s_axi.rdata = rd;
    assign s_axi.rresp = 2'b00;

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            bv <= 1'b0;
            rv <= 1'b0;
            for (int i = 0; i < 512; i++) begin
                regs[i] <= '0;
                wcount[i] <= 0;
                rcount[i] <= 0;
            end
        end else begin
            if (bv && s_axi.bready) bv <= 1'b0;
            if (rv && s_axi.rready) rv <= 1'b0;
            if (aw_take) begin
                idx = s_axi.awaddr[11:3];
                for (int k = 0; k < 8; k++)
                    if (s_axi.wstrb[k]) regs[idx][8*k +: 8] <= s_axi.wdata[8*k +: 8];
                wcount[idx] <= wcount[idx] + 1;
                bv <= 1'b1;
                bresp <= 2'b00;
            end else if (s_axi.arvalid && s_axi.arready) begin
                idx = s_axi.araddr[11:3];
                rd <= regs[idx];
                rcount[idx] <= rcount[idx] + 1;
                rv <= 1'b1;
            end
        end
    end
endmodule

module tb;
    localparam logic [63:0] BASE = 64'h8002_0000;
    localparam logic [31:0] IDENT = 32'h5250_5543;
    localparam logic [63:0] ACC  = BASE + 64'h1000;

    logic aclk = 0, aresetn = 0, decouple = 0;
    always #2 aclk = ~aclk;

    AXI4L r5_if (aclk, aresetn);
    AXI4L mbx_if (aclk, aresetn);
    AXI4L dir_if (aclk, aresetn);
    AXI4L vf_if (aclk, aresetn);

    logic        r5_req = 0, r5_wr = 0, r5_idle, r5_done;
    logic [63:0] r5_addr = 0, r5_wdata = 0, r5_rdata;
    logic [7:0]  r5_strb = 0;
    logic [1:0]  r5_resp;
    int          r5_cyc;
    logic        mb_req = 0, mb_wr = 0, mb_idle, mb_done;
    logic [63:0] mb_addr = 0, mb_wdata = 0, mb_rdata;
    logic [7:0]  mb_strb = 0;
    logic [1:0]  mb_resp;
    int          mb_cyc;

    axil_bfm r5_bfm (.aclk, .aresetn, .bus(r5_if), .req(r5_req), .wr(r5_wr), .addr(r5_addr),
                     .wdata(r5_wdata), .wstrb(r5_strb), .idle(r5_idle), .done(r5_done),
                     .rdata(r5_rdata), .resp(r5_resp), .cycles(r5_cyc));
    axil_bfm mb_bfm (.aclk, .aresetn, .bus(mbx_if), .req(mb_req), .wr(mb_wr), .addr(mb_addr),
                     .wdata(mb_wdata), .wstrb(mb_strb), .idle(mb_idle), .done(mb_done),
                     .rdata(mb_rdata), .resp(mb_resp), .cycles(mb_cyc));

    r5_direct_route #(.BASE(32'h8002_0000), .IDENTITY(IDENT), .VERSION(1)) dut_route (
        .aclk, .aresetn, .decouple, .s_axi(r5_if), .m_axi(dir_if));
    axil_mux2 dut_mux (.aclk, .aresetn, .s_axi_0(mbx_if), .s_axi_1(dir_if), .m_axi(vf_if));

    vfpga_reg_model dut_vf (.aclk, .aresetn, .s_axi(vf_if));

    int errors = 0;
    int rt_cycles = 0;

    task automatic check(input logic ok, input string msg);
        if (!ok) begin
            errors++;
            $display("ERROR %0t: %s", $time, msg);
        end
    endtask

    task automatic r5_op(input logic wr, input logic [63:0] a, input logic [31:0] d,
                         input logic [3:0] s, output logic [31:0] rd, output logic [1:0] rs);
        @(posedge aclk);
        r5_wr <= wr; r5_addr <= a; r5_wdata <= {32'b0, d}; r5_strb <= {4'b0, s};
        r5_req <= 1;
        @(posedge aclk);
        r5_req <= 0;
        wait (r5_done);
        rd = r5_rdata[31:0];
        rs = r5_resp;
        @(posedge aclk);
    endtask

    task automatic mb_op(input logic wr, input logic [63:0] a, input logic [63:0] d,
                         input logic [7:0] s, output logic [63:0] rd, output logic [1:0] rs);
        @(posedge aclk);
        mb_wr <= wr; mb_addr <= a; mb_wdata <= d; mb_strb <= s;
        mb_req <= 1;
        @(posedge aclk);
        mb_req <= 0;
        wait (mb_done);
        rd = mb_rdata;
        rs = mb_resp;
        @(posedge aclk);
    endtask

    logic [31:0] v32;
    logic [63:0] v64;
    logic [1:0]  s2;
    int          w0, r0;

    initial begin
        repeat (4) @(posedge aclk);
        aresetn = 1;
        repeat (2) @(posedge aclk);

        // Identity and version at the route.
        r5_op(0, BASE + 0, 0, 4'hF, v32, s2);
        check(v32 == IDENT && s2 == 2'b00, "identity read");
        r5_op(0, BASE + 4, 0, 4'hF, v32, s2);
        check(v32 == 1 && s2 == 2'b00, "version read");
        rt_cycles = r5_cyc;
        $display("identity read round trip: %0d cycles", rt_cycles);

        // Scratch: full and partial strobes.
        r5_op(1, BASE + 8, 32'hA5A5_1234, 4'hF, v32, s2);
        check(s2 == 2'b00, "scratch write");
        r5_op(1, BASE + 8, 32'h0000_00FF, 4'h1, v32, s2);
        r5_op(0, BASE + 8, 0, 4'hF, v32, s2);
        check(v32 == 32'hA5A5_12FF, "scratch read after partial write");

        // DECERR outside the window and at unmapped offsets; no accelerator access.
        w0 = dut_vf.wcount[0]; r0 = dut_vf.rcount[0];
        r5_op(0, BASE - 4, 0, 4'hF, v32, s2);
        check(s2 == 2'b11, "DECERR below window");
        r5_op(0, BASE + 64'h2000, 0, 4'hF, v32, s2);
        check(s2 == 2'b11, "DECERR above window");
        r5_op(0, BASE + 64'hC, 0, 4'hF, v32, s2);
        check(s2 == 2'b11, "DECERR unmapped identity offset");
        r5_op(1, BASE, 32'h1, 4'hF, v32, s2);
        check(s2 == 2'b11, "DECERR write to identity");
        check(dut_vf.wcount[0] == w0 && dut_vf.rcount[0] == r0, "no accelerator access on DECERR");

        // One R5 store is one accelerator write; the low and high lanes map to bits 31:0 and 63:32.
        r5_op(1, ACC + 64'h10, 32'h0001_2345, 4'hF, v32, s2);
        check(s2 == 2'b00 && dut_vf.wcount[2] == 1, "accelerator low-lane write is one access");
        check(dut_vf.regs[2] == 64'h0000_0000_0001_2345, "accelerator low-lane data");
        r5_op(1, ACC + 64'h14, 32'hCAFE_0000, 4'hF, v32, s2);
        check(dut_vf.wcount[2] == 2, "accelerator high-lane write is one access");
        check(dut_vf.regs[2] == 64'hCAFE_0000_0001_2345, "accelerator high-lane data");
        r5_op(1, ACC + 64'h20, 32'h0000_FFFF, 4'h3, v32, s2);
        check(dut_vf.regs[4] == 64'h0000_0000_0000_FFFF, "16-bit strobe write");
        // Instruction-style store: a low-word store (one access, strobes 0x0F) leaves a nonzero high word unchanged.
        r5_op(1, ACC + 64'h34, 32'h5555_0000, 4'hF, v32, s2);
        r5_op(1, ACC + 64'h30, 32'h0000_0777, 4'hF, v32, s2);
        check(dut_vf.regs[6] == 64'h5555_0000_0000_0777 && dut_vf.wcount[6] == 2,
              "low-word store keeps the high word and is one access");
        r5_op(0, ACC + 64'h10, 0, 4'hF, v32, s2);
        check(v32 == 32'h0001_2345 && s2 == 2'b00, "accelerator low-lane read");
        r5_op(0, ACC + 64'h14, 0, 4'hF, v32, s2);
        check(v32 == 32'hCAFE_0000, "accelerator high-lane read");
        rt_cycles = r5_cyc;
        $display("accelerator read round trip: %0d cycles", rt_cycles);

        // Back-to-back ordering: each read observes the immediately preceding write.
        for (int i = 0; i < 8; i++) begin
            r5_op(1, ACC + 64'h40 + 8*i, 32'h1000 + i, 4'hF, v32, s2);
            r5_op(0, ACC + 64'h40 + 8*i, 0, 4'hF, v32, s2);
            check(v32 == 32'h1000 + i, "back-to-back write then read");
            r5_op(1, ACC + 64'h40 + 8*i, 32'h2000 + i, 4'hF, v32, s2);
        end
        r5_op(0, ACC + 64'h40 + 8*7, 0, 4'hF, v32, s2);
        check(v32 == 32'h2007, "final value after back-to-back sequence");

        // Decoupled: nothing reaches the accelerator and no response is returned.
        r5_req <= 0;
        decouple = 1;
        w0 = dut_vf.rcount[2]; r0 = dut_vf.wcount[2];
        @(posedge aclk);
        r5_wr <= 0; r5_addr <= ACC + 64'h10; r5_strb <= 4'hF; r5_req <= 1;
        @(posedge aclk);
        r5_req <= 0;
        repeat (20) @(posedge aclk);
        check(!r5_done && !r5_idle, "decoupled access stays pending");
        check(r5_if.arvalid && !r5_if.arready, "decoupled read is not accepted");
        check(dut_vf.rcount[2] == w0, "decoupled access does not reach accelerator");
        decouple = 0;
        wait (r5_done);
        check(r5_rdata[31:0] == 32'h0001_2345 && r5_resp == 2'b00, "access completes after decouple");
        @(posedge aclk);

        // Same for a write.
        decouple = 1;
        w0 = dut_vf.wcount[11];
        @(posedge aclk);
        r5_wr <= 1; r5_addr <= ACC + 64'h58; r5_wdata <= 64'h0BAD_0BAD; r5_strb <= 4'hF; r5_req <= 1;
        @(posedge aclk);
        r5_req <= 0;
        repeat (20) @(posedge aclk);
        check(r5_if.awvalid && !r5_if.awready && !r5_if.wready && dut_vf.wcount[11] == w0,
              "decoupled write is not accepted");
        decouple = 0;
        wait (r5_done);
        check(dut_vf.wcount[11] == w0 + 1 && dut_vf.regs[11] == 64'h0BAD_0BAD, "decoupled write is applied once");
        @(posedge aclk);

        // Contention: direct and mailbox masters to the same accelerator port.
        fork
            r5_op(1, ACC + 64'h80, 32'h7777_0001, 4'hF, v32, s2);
            mb_op(1, ACC + 64'h88, 64'h8888_0002, 8'hFF, v64, s2);
        join
        check(dut_vf.regs[2] == 64'hCAFE_0000_0001_2345, "contention leaves other registers intact");
        check(dut_vf.regs[16] == 64'h7777_0001 && dut_vf.regs[17] == 64'h8888_0002,
              "contention: both writes applied");
        fork
            r5_op(0, ACC + 64'h80, 0, 4'hF, v32, s2);
            mb_op(0, ACC + 64'h88, 0, 8'hFF, v64, s2);
        join
        check(v32 == 32'h7777_0001 && v64 == 64'h8888_0002, "contention: both reads returned");

        repeat (4) @(posedge aclk);
        if (errors == 0) $display("RESULT: PASS (r5 direct route)");
        else $display("RESULT: FAIL (%0d errors)", errors);
        $finish;
    end

    initial begin
        #200000;
        $display("ERROR: timeout");
        $finish;
    end
endmodule
