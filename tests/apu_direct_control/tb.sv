// SPDX-License-Identifier: MIT
// Copyright (c) 2026, Systems Group, ETH Zurich
`timescale 1ns/1ps

import lynxTypes::*;

// A72 direct control path: the CIPS-side port splits M_AXI_FPD between the
// shell window and the direct window, the direct window crosses into the vFPGA
// clock, is routed to a vFPGA user port and shares that port with the shell
// path. Checked at the CIPS master and at the vFPGA ports:
//   - every read returns the addressed data, every response keeps request
//     order and ID, also with two transactions outstanding across windows;
//   - bursts to the direct window are split into single beats;
//   - the port registers (identity, scratch) answer at the port;
//   - only vFPGA user windows are reachable (DECERR elsewhere);
//   - the shell window passes unchanged; the vFPGA port serves both masters.
module tb;
    localparam logic [43:0] DIRECT = 44'h4_1000_0000;
    localparam logic [43:0] USER0  = DIRECT + 44'h12_0000;   // vFPGA 0 user window
    localparam logic [43:0] USER1  = DIRECT + 44'h16_0000;   // vFPGA 1 user window
    localparam logic [43:0] SHELL  = 44'h4_0012_0000;        // shell window, same vFPGA offset

    logic xclk = 0, dclk = 0, xresetn = 0, dresetn = 0;
    always #1.5 xclk = ~xclk;
    always #2.0 dclk = ~dclk;

    // ------------------------------------------------------------ CIPS master
    logic [15:0] awid, arid, bid, rid;
    logic [43:0] awaddr, araddr;
    logic [7:0]  awlen, arlen;
    logic [2:0]  awsize, arsize;
    logic [1:0]  awburst, arburst, bresp, rresp;
    logic        awvalid = 0, awready, wvalid = 0, wready, wlast, bvalid, bready = 1;
    logic        arvalid = 0, arready, rvalid, rready = 1, rlast;
    logic [63:0] wdata, rdata;
    logic [7:0]  wstrb;

    // ------------------------------------------------------------ shell window slave
    logic [15:0] sh_awid, sh_arid, sh_bid, sh_rid;
    logic [43:0] sh_awaddr, sh_araddr;
    logic [7:0]  sh_awlen, sh_arlen;
    logic [2:0]  sh_awsize, sh_arsize;
    logic [1:0]  sh_awburst, sh_arburst, sh_bresp, sh_rresp;
    logic        sh_awvalid, sh_awready, sh_wvalid, sh_wready, sh_wlast, sh_bvalid, sh_bready;
    logic        sh_arvalid, sh_arready, sh_rvalid, sh_rready, sh_rlast;
    logic [63:0] sh_wdata, sh_rdata;
    logic [7:0]  sh_wstrb;

    AXI4L direct_x (xclk, xresetn);
    AXI4L direct_d (dclk, dresetn);
    AXI4L user_direct [2] (dclk, dresetn);
    AXI4L legacy (dclk, dresetn);
    AXI4L vport (dclk, dresetn);

    apu_ctrl_port dut_port (
        .aclk(xclk), .aresetn(xresetn),
        .s_awid(awid), .s_awaddr(awaddr), .s_awlen(awlen), .s_awsize(awsize), .s_awburst(awburst),
        .s_awlock(1'b0), .s_awcache(4'b0), .s_awprot(3'b010), .s_awqos(4'b0), .s_awuser(16'h0),
        .s_awvalid(awvalid), .s_awready(awready),
        .s_wdata(wdata), .s_wstrb(wstrb), .s_wlast(wlast), .s_wvalid(wvalid), .s_wready(wready),
        .s_bid(bid), .s_bresp(bresp), .s_bvalid(bvalid), .s_bready(bready),
        .s_arid(arid), .s_araddr(araddr), .s_arlen(arlen), .s_arsize(arsize), .s_arburst(arburst),
        .s_arlock(1'b0), .s_arcache(4'b0), .s_arprot(3'b010), .s_arqos(4'b0), .s_aruser(16'h0),
        .s_arvalid(arvalid), .s_arready(arready),
        .s_rid(rid), .s_rdata(rdata), .s_rresp(rresp), .s_rlast(rlast), .s_rvalid(rvalid), .s_rready(rready),
        .m_shell_awid(sh_awid), .m_shell_awaddr(sh_awaddr), .m_shell_awlen(sh_awlen), .m_shell_awsize(sh_awsize),
        .m_shell_awburst(sh_awburst), .m_shell_awlock(), .m_shell_awcache(), .m_shell_awprot(), .m_shell_awqos(),
        .m_shell_awuser(), .m_shell_awvalid(sh_awvalid), .m_shell_awready(sh_awready),
        .m_shell_wdata(sh_wdata), .m_shell_wstrb(sh_wstrb), .m_shell_wlast(sh_wlast), .m_shell_wvalid(sh_wvalid),
        .m_shell_wready(sh_wready), .m_shell_bid(sh_bid), .m_shell_bresp(sh_bresp), .m_shell_bvalid(sh_bvalid),
        .m_shell_bready(sh_bready),
        .m_shell_arid(sh_arid), .m_shell_araddr(sh_araddr), .m_shell_arlen(sh_arlen), .m_shell_arsize(sh_arsize),
        .m_shell_arburst(sh_arburst), .m_shell_arlock(), .m_shell_arcache(), .m_shell_arprot(), .m_shell_arqos(),
        .m_shell_aruser(), .m_shell_arvalid(sh_arvalid), .m_shell_arready(sh_arready),
        .m_shell_rid(sh_rid), .m_shell_rdata(sh_rdata), .m_shell_rresp(sh_rresp), .m_shell_rlast(sh_rlast),
        .m_shell_rvalid(sh_rvalid), .m_shell_rready(sh_rready),
        .m_direct(direct_x)
    );

    axil_handshake_ccross dut_cc (.s_aclk(xclk), .s_aresetn(xresetn), .m_aclk(dclk), .m_aresetn(dresetn),
                                  .s_axi(direct_x), .m_axi(direct_d));

    apu_direct_route #(.N_PORTS(2)) dut_route (.aclk(dclk), .aresetn(dresetn), .s_axi(direct_d), .m_axi(user_direct));

    axil_mux2 dut_mux (.aclk(dclk), .aresetn(dresetn), .s_axi_0(legacy), .s_axi_1(user_direct[0]), .m_axi(vport));

    // ------------------------------------------------------------ memories
    logic [63:0] shell_mem [longint];
    logic [63:0] vf_mem [2][longint];
    logic [63:0] ref_mem [longint];   // golden image of all CIPS-visible locations

    // Unwritten words read as a pattern of the memory and the word index.
    function automatic logic [63:0] rd_mem(ref logic [63:0] m [longint], input longint a, input logic [7:0] tag);
        return m.exists(a) ? m[a] : {8'hd0 | tag, 24'(a[23:0]), 32'(a)};
    endfunction

    // shell window slave: AXI4, in order, several outstanding, random latency
    typedef struct { logic [15:0] id; logic [43:0] addr; logic [7:0] len; logic [2:0] size; } req_s;
    req_s sh_rq [$];
    req_s sh_wq [$];
    int   sh_bq [$];
    logic [15:0] sh_bidq [$];
    // ready flags are registered from the queue occupancy
    initial begin sh_arready = 0; sh_awready = 0; sh_wready = 0; end
    always @(posedge xclk) begin
        if (sh_arvalid && sh_arready) sh_rq.push_back('{sh_arid, sh_araddr, sh_arlen, sh_arsize});
        if (sh_awvalid && sh_awready) sh_wq.push_back('{sh_awid, sh_awaddr, sh_awlen, sh_awsize});
    end
    // R
    initial begin
        sh_rvalid = 0;
        forever begin
            @(posedge xclk);
            if (sh_rq.size() != 0 && !sh_rvalid) begin
                req_s q = sh_rq[0];
                repeat ($urandom_range(0, 5)) @(posedge xclk);
                for (int b = 0; b <= q.len; b++) begin
                    #0.1;
                    sh_rid = q.id; sh_rdata = rd_mem(shell_mem, (q.addr >> 3) + b, 8'h0); sh_rresp = 2'b00;
                    sh_rlast = (b == q.len); sh_rvalid = 1;
                    do @(posedge xclk); while (!sh_rready);
                    #0.1 sh_rvalid = 0;
                end
                void'(sh_rq.pop_front());
            end
        end
    end
    // W and B
    int sh_wbeat = 0;
    always @(posedge xclk) begin
        #0.2;
        sh_arready = (sh_rq.size() < 4);
        sh_awready = (sh_wq.size() < 4);
        sh_wready  = (sh_wq.size() != 0);
    end
    always @(posedge xclk) begin
        if (sh_wvalid && sh_wready) begin
            longint a = (sh_wq[0].addr >> 3) + sh_wbeat;
            logic [63:0] v = rd_mem(shell_mem, a, 8'h0);
            for (int b = 0; b < 8; b++) if (sh_wstrb[b]) v[8*b +: 8] = sh_wdata[8*b +: 8];
            shell_mem[a] = v;
            if (sh_wlast) begin
                if (sh_wbeat != sh_wq[0].len) $fatal(1, "shell W burst length %0d != %0d", sh_wbeat, sh_wq[0].len);
                sh_bidq.push_back(sh_wq[0].id);
                void'(sh_wq.pop_front());
                sh_wbeat = 0;
            end else sh_wbeat++;
        end
    end
    initial begin
        sh_bvalid = 0;
        forever begin
            @(posedge xclk);
            if (sh_bidq.size() != 0) begin
                repeat ($urandom_range(0, 4)) @(posedge xclk);
                #0.1 sh_bid = sh_bidq.pop_front(); sh_bresp = 2'b00; sh_bvalid = 1;
                do @(posedge xclk); while (!sh_bready);
                #0.1 sh_bvalid = 0;
            end
        end
    end

    // vFPGA user ports: AXI4-Lite slaves with random latency (port 0 behind the mux)
    `define VF_SLAVE(P, IFC) \
    initial begin \
        IFC.arready = 0; IFC.rvalid = 0; IFC.awready = 0; IFC.wready = 0; IFC.bvalid = 0; \
        fork \
            forever begin \
                logic [63:0] a; \
                @(posedge dclk); \
                if (IFC.arvalid) begin \
                    repeat ($urandom_range(0, 3)) @(posedge dclk); \
                    #0.1 IFC.arready = 1; a = IFC.araddr; @(posedge dclk); #0.1 IFC.arready = 0; \
                    if (a >= 64'h1_0000) $fatal(1, "vFPGA %0d read outside its window: %h", P, a); \
                    repeat ($urandom_range(0, 3)) @(posedge dclk); \
                    #0.1 IFC.rdata = rd_mem(vf_mem[P], a >> 3, 8'(P + 1)); IFC.rresp = 2'b00; IFC.rvalid = 1; \
                    do @(posedge dclk); while (!IFC.rready); \
                    #0.1 IFC.rvalid = 0; \
                end \
            end \
            forever begin \
                logic [63:0] a, d; logic [7:0] s; \
                @(posedge dclk); \
                if (IFC.awvalid && IFC.wvalid) begin \
                    repeat ($urandom_range(0, 3)) @(posedge dclk); \
                    #0.1 IFC.awready = 1; IFC.wready = 1; a = IFC.awaddr; d = IFC.wdata; s = IFC.wstrb; \
                    @(posedge dclk); #0.1 IFC.awready = 0; IFC.wready = 0; \
                    if (a >= 64'h1_0000) $fatal(1, "vFPGA %0d write outside its window: %h", P, a); \
                    begin logic [63:0] v = rd_mem(vf_mem[P], a >> 3, 8'(P + 1)); \
                      for (int b = 0; b < 8; b++) if (s[b]) v[8*b +: 8] = d[8*b +: 8]; vf_mem[P][a >> 3] = v; end \
                    repeat ($urandom_range(0, 3)) @(posedge dclk); \
                    #0.1 IFC.bresp = 2'b00; IFC.bvalid = 1; \
                    do @(posedge dclk); while (!IFC.bready); \
                    #0.1 IFC.bvalid = 0; \
                end \
            end \
        join \
    end

    `VF_SLAVE(0, vport)
    `VF_SLAVE(1, user_direct[1])

    // ------------------------------------------------------------ legacy master on the vFPGA 0 port
    // Uses offsets 0x8000.. of vFPGA 0, the CIPS uses offsets below 0x8000.
    int legacy_errors = 0, legacy_ops = 0;
    bit legacy_run = 0;
    initial begin
        legacy.arvalid = 0; legacy.awvalid = 0; legacy.wvalid = 0; legacy.rready = 1; legacy.bready = 1;
        legacy.arprot = 0; legacy.awprot = 0; legacy.arqos = 0; legacy.awqos = 0; legacy.arregion = 0; legacy.awregion = 0;
        wait (legacy_run);
        while (legacy_run) begin
            logic [63:0] a = 64'h8000 + 8 * $urandom_range(0, 63), v = {$urandom, $urandom};
            @(posedge dclk); #0.1;
            legacy.awaddr = a; legacy.wdata = v; legacy.wstrb = 8'hff; legacy.awvalid = 1; legacy.wvalid = 1;
            fork
                begin do @(posedge dclk); while (!legacy.awready); #0.1 legacy.awvalid = 0; end
                begin do @(posedge dclk); while (!legacy.wready);  #0.1 legacy.wvalid = 0; end
            join
            do @(posedge dclk); while (!legacy.bvalid);
            #0.1 legacy.araddr = a; legacy.arvalid = 1;
            do @(posedge dclk); while (!legacy.arready);
            #0.1 legacy.arvalid = 0;
            do @(posedge dclk); while (!legacy.rvalid);
            if (legacy.rdata !== v) begin legacy_errors++; $display("legacy read %h: %h != %h", a, legacy.rdata, v); end
            legacy_ops++;
        end
    end

    // ------------------------------------------------------------ CIPS-side checker
    typedef struct { logic [15:0] id; logic [63:0] data [$]; logic [1:0] resp; } rexp_s;
    rexp_s rexp [$];
    typedef struct { logic [15:0] id; logic [1:0] resp; } bexp_s;
    bexp_s bexp [$];
    int errors = 0, reads_done = 0, writes_done = 0;
    int rbeat = 0;

    always @(posedge xclk) begin
        if (rvalid && rready) begin
            if (rexp.size() == 0) begin errors++; $display("unexpected R"); end
            else begin
                if (rid !== rexp[0].id || rresp !== rexp[0].resp ||
                    (rexp[0].resp == 2'b00 && rdata !== rexp[0].data[rbeat]) ||
                    rlast !== (rbeat == rexp[0].data.size() - 1)) begin
                    errors++;
                    $display("R mismatch id %h/%h resp %0d/%0d data %h/%h last %0d beat %0d",
                             rid, rexp[0].id, rresp, rexp[0].resp, rdata, rexp[0].data[rbeat], rlast, rbeat);
                end
                if (rlast) begin void'(rexp.pop_front()); rbeat = 0; reads_done++; end else rbeat++;
            end
        end
        if (bvalid && bready) begin
            if (bexp.size() == 0) begin errors++; $display("unexpected B"); end
            else begin
                if (bid !== bexp[0].id || bresp !== bexp[0].resp) begin
                    errors++; $display("B mismatch id %h/%h resp %0d/%0d", bid, bexp[0].id, bresp, bexp[0].resp);
                end
                void'(bexp.pop_front()); writes_done++;
            end
        end
    end

    // window classification for the golden model
    function automatic int target(input logic [43:0] a);   // 0 shell, 1 vf0, 2 vf1, 3 port regs, 4 decerr
        if (a < DIRECT || a >= DIRECT + 44'h1000_0000) return 0;
        if (a - DIRECT < 44'h1000) return 3;
        if (a >= USER0 && a < USER0 + 44'h1_0000) return 1;
        if (a >= USER1 && a < USER1 + 44'h1_0000) return 2;
        return 4;
    endfunction

    logic [63:0] scratch_ref = 0;
    function automatic logic [63:0] expect_word(input logic [43:0] a);
        case (target(a))
            0: return rd_mem(shell_mem, a >> 3, 8'h0);
            1: return rd_mem(vf_mem[0], (a - USER0) >> 3, 8'h1);
            2: return rd_mem(vf_mem[1], (a - USER1) >> 3, 8'h2);
            3: return (((a - DIRECT) >> 3) == 0) ? 64'h0000_0001_4150_5543 : (((a - DIRECT) >> 3) == 1) ? scratch_ref : 64'h0;
            default: return 64'h0;
        endcase
    endfunction

    task automatic send_ar(input logic [43:0] a, input logic [7:0] len, input logic [15:0] id);
        rexp_s e; e.id = id; e.resp = (target(a) == 4) ? 2'b11 : 2'b00;
        for (int b = 0; b <= len; b++) e.data.push_back(expect_word(a + 8 * b));
        rexp.push_back(e);
        @(posedge xclk); #0.1;
        araddr = a; arlen = len; arsize = 3'd3; arburst = 2'b01; arid = id; arvalid = 1;
        do @(posedge xclk); while (!arready);
        #0.1 arvalid = 0;
    endtask

    // single-beat or burst write; updates the golden model at issue
    task automatic send_w(input logic [43:0] a, input logic [7:0] len, input logic [15:0] id, input logic [63:0] v);
        bexp_s e; e.id = id; e.resp = (target(a) == 4) ? 2'b11 : 2'b00;
        bexp.push_back(e);
        for (int b = 0; b <= len; b++) begin
            logic [43:0] ab = a + 8 * b;
            if (target(ab) == 3 && ((ab - DIRECT) >> 3) == 1) scratch_ref = v + b;
        end
        @(posedge xclk); #0.1;
        awaddr = a; awlen = len; awsize = 3'd3; awburst = 2'b01; awid = id; awvalid = 1;
        do @(posedge xclk); while (!awready);
        #0.1 awvalid = 0;
        for (int b = 0; b <= len; b++) begin
            wdata = v + b; wstrb = 8'hff; wlast = (b == len); wvalid = 1;
            do @(posedge xclk); while (!wready);
            #0.1 wvalid = 0;
        end
    endtask

    task automatic wait_idle();
        while (rexp.size() != 0 || bexp.size() != 0) @(posedge xclk);
        repeat (4) @(posedge xclk);
    endtask

    function automatic logic [43:0] rand_addr();
        case ($urandom_range(0, 9))
            0, 1, 2: return SHELL + 8 * $urandom_range(0, 15);
            3, 4, 5: return USER0 + 8 * $urandom_range(0, 15);
            6:       return USER1 + 8 * $urandom_range(0, 15);
            7:       return DIRECT + 8 * $urandom_range(0, 3);
            8:       return DIRECT + 44'h10_0000 + 8 * $urandom_range(0, 15);   // vFPGA 0 TLB window
            default: return DIRECT + 44'h0f00_0000;                             // unmapped
        endcase
    endfunction

    // ------------------------------------------------------------ latency probe
    task automatic one_read_cycles(input logic [43:0] a, output real ns);
        realtime t0;
        @(posedge xclk); #0.1;
        begin rexp_s e; e.id = 16'h7; e.resp = 2'b00; e.data.push_back(expect_word(a)); rexp.push_back(e); end
        araddr = a; arlen = 0; arsize = 3'd2; arburst = 2'b01; arid = 16'h7; arvalid = 1; t0 = $realtime;
        do @(posedge xclk); while (!arready);
        #0.1 arvalid = 0;
        while (!(rvalid && rready)) @(posedge xclk);
        ns = $realtime - t0;
        wait_idle();
    endtask

    initial begin
        real ns;
        repeat (10) @(posedge xclk);
        xresetn = 1; dresetn = 1;
        repeat (20) @(posedge dclk);

        // Port registers
        send_ar(DIRECT, 0, 16'h11); send_ar(DIRECT + 8, 0, 16'h12);
        send_w(DIRECT + 8, 0, 16'h13, 64'hcafe_f00d_1234_5678); wait_idle();
        send_ar(DIRECT + 8, 0, 16'h14); wait_idle();

        // Sequential random single accesses with the legacy master running
        legacy_run = 1;
        for (int i = 0; i < 400; i++) begin
            logic [43:0] a = rand_addr();
            if ($urandom_range(0, 1)) send_ar(a, 0, 16'($urandom));
            else begin
                logic [63:0] v = {$urandom, $urandom};
                send_w(a, 0, 16'($urandom), v);
            end
            wait_idle();
        end

        // Two reads outstanding across windows (no writes meanwhile)
        for (int i = 0; i < 200; i++) begin
            send_ar(rand_addr(), 0, 16'($urandom));
            send_ar(rand_addr(), 0, 16'($urandom));
            wait_idle();
        end
        wait_idle();

        // Bursts into each window
        send_w(USER0 + 8, 3, 16'h21, 64'h1000); wait_idle();
        send_ar(USER0 + 8, 3, 16'h22); wait_idle();
        send_w(SHELL + 8, 3, 16'h23, 64'h2000); wait_idle();
        send_ar(SHELL + 8, 3, 16'h24); wait_idle();
        send_ar(DIRECT, 1, 16'h25); wait_idle();
        legacy_run = 0;
        repeat (50) @(posedge dclk);

        // Latency of an idle single read through the direct path (vFPGA slave answering
        // after 0-3 random cycles is replaced by its minimum in the report)
        one_read_cycles(DIRECT, ns);
        $display("direct port-register read: %0.1f ns", ns);

        if (errors != 0 || legacy_errors != 0) $fatal(1, "FAIL: %0d CIPS errors, %0d legacy errors", errors, legacy_errors);
        if (reads_done < 300 || writes_done < 100 || legacy_ops < 50)
            $fatal(1, "FAIL: too little traffic (%0d reads, %0d writes, %0d legacy)", reads_done, writes_done, legacy_ops);
        $display("PASS: %0d reads, %0d writes, %0d legacy accesses", reads_done, writes_done, legacy_ops);
        $finish;
    end

    initial begin #20ms; $fatal(1, "timeout"); end
endmodule
