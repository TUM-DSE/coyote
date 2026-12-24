// SPDX-License-Identifier: MIT
// Copyright (c) 2026, Systems Group, ETH Zurich
`timescale 1ns/1ps

// Drives qdma_rd_wrapper with two channels, a behavioural QDMA H2C model (in-order
// descriptors, packet-level TLAST, marker completion, issue-to-data latency) and,
// optionally, random backpressure. Checks the descriptor sequence, the beat budget,
// one completion and one TLAST per request, and byte-exact data. Reports cycles.
//
// Runtime plusargs (compile-time parameters select the wrapper configuration):
//   +MODE=0  mixed lengths: fixed list (1, 64, 448, 449, 512, 808, 1024, 4096) plus random
//   +MODE=1  small records back to back: 64 and 112 B
//   +MODE=2  large packets on two channels, 448 + 360 B back to back
//   +MODE=3  back-to-back 64/112/448 B
//   +MODE=4  back-to-back 448 B
//   +BP=1    random backpressure on command, data, status and requests (0: none)
//   +LAT=n   cycles from command acceptance to its first data beat
//   +BOUND=0 disable the beat-budget check (throughput comparison of EN=0 only)
// EN=0 is the unchunked negative control: it must fail the beat budget.
module tb #(
    parameter integer EN = 1,
    parameter integer CHUNK = 448,
    parameter integer BUDGET = 7
);
  import lynxTypes::*;

  localparam integer N = 2;
  localparam integer MAXREQ = 128;
  localparam integer MAXLEN = 4096;

  typedef struct packed { logic [PADDR_BITS-1:0] paddr; logic [LEN_BITS-1:0] len; } req_t;
  typedef struct packed { logic [63:0] addr; logic [15:0] len; logic [11:0] qid; logic sop, eop, mrkr; } desc_t;
  typedef struct { desc_t d; int t; } dqe_t;

  logic clk = 0, resetn = 0;
  always #5 clk = ~clk;

  dmaIntf dma [N] ();
  qdmaH2CIntf cmd ();
  qdmaH2CSts sts ();
  qdmaH2CS src ();
  AXI4S dst [N] ();

  qdma_rd_wrapper #(.N_CHAN(N), .EN_H2C_INFLIGHT_LIMIT(EN), .H2C_CHUNK_BYTES(CHUNK),
                    .H2C_INFLIGHT_BEATS(BUDGET)) dut (
    .aclk(clk), .aresetn(resetn), .s_dma_rd(dma), .m_qdma_h2c_cmd(cmd),
    .s_qdma_h2c_sts(sts), .qdma_out(src), .dyn_out(dst));

  int mode = 0, bp = 1, lat = 0, bound = 1, nreq = 16, cyc = 0;
  int ndesc = 0, max_beats = 0, outb = 0;
  req_t plan [N][MAXREQ];
  desc_t exp_desc [$];
  dqe_t dq [$];
  logic [11:0] stq [$];
  int acc [N], dn [N], tlc [N];
  logic [7:0] rxb [N][MAXLEN + 64];
  int rxn [N];
  logic stalled [N];
  logic [511:0] sdata [N];
  wire acc_fire [N];
  logic src_acc = 0;

  // Byte at address a: the expected payload of every request
  function automatic logic [7:0] pat(input logic [63:0] a);
    return 8'(a * 37 + (a >> 8) * 11 + (a >> 16) * 3);
  endfunction

  task automatic fail(input string msg);
    $fatal(1, "H2C_INFLIGHT_LIMIT_FAIL: %s", msg);
  endtask

  function automatic int beats_of(input int len);
    return (len == 0) ? 1 : (len + 63) / 64;
  endfunction

  function automatic int plan_len(input int c, input int k);
    int fixed_len [8] = '{64, 448, 449, 512, 808, 4096, 1, 448};
    int l0 [8] = '{448, 360, 449, 512, 808, 1024, 4096, 1};
    int l1 [8] = '{360, 448, 1, 4096, 1024, 808, 512, 449};
    case (mode)
      1: return (k % 2 == 0) ? 64 : 112;
      2: return (c == 0) ? l0[k % 8] : l1[k % 8];
      3: return (k % 3 == 0) ? 64 : ((k % 3 == 1) ? 112 : 448);
      4: return 448;
      default: return (k < 8) ? fixed_len[(k + 4*c) % 8] : 1 + $urandom % MAXLEN;
    endcase
  endfunction

  // Expected QDMA descriptors for one request, in acceptance order
  task automatic push_desc(input logic [11:0] qid, input logic [PADDR_BITS-1:0] paddr, input int len);
    int off, clen;
    desc_t d;
    off = 0;
    do begin
      clen = (len - off > ((EN != 0) ? CHUNK : 65535)) ? ((EN != 0) ? CHUNK : 65535) : len - off;
      d.addr = 64'(paddr) + 64'(off);
      d.len = 16'(clen);
      d.qid = qid;
      d.sop = (off == 0);
      d.eop = (off + clen == len);
      d.mrkr = d.eop;
      // The model packs beats only inside a descriptor, so interior descriptors must be beat-aligned.
      if (!d.eop && clen % 64 != 0) fail("model precondition: interior descriptor not beat-aligned");
      exp_desc.push_back(d);
      off += clen;
    end while (off < len);
  endtask

  initial begin
    void'($value$plusargs("MODE=%d", mode));
    void'($value$plusargs("BP=%d", bp));
    void'($value$plusargs("LAT=%d", lat));
    void'($value$plusargs("BOUND=%d", bound));
    nreq = (mode == 0 || mode == 2) ? ((mode == 0) ? 16 : 8) : ((mode == 4) ? 64 : 96);
    if (mode == 1) nreq = 64;
    for (int c = 0; c < N; c++)
      for (int k = 0; k < nreq; k++) begin
        plan[c][k].len = LEN_BITS'(plan_len(c, k));
        plan[c][k].paddr = 44'h0100_0000 + 44'(c) * 44'h10_0000 + 44'($urandom % 32768);
      end
    src.tvalid = 0; src.tlast = 0; src.payload = '0;
    sts.valid = 0; sts.qid = 0; sts.port_id = 0; sts.op = 0; sts.data = 0;
    cmd.ready = 0;
    for (int c = 0; c < N; c++) begin acc[c] = 0; dn[c] = 0; tlc[c] = 0; rxn[c] = 0; stalled[c] = 0; end
    repeat (2) @(posedge clk);
    resetn = 1;
  end

  // Requesters: hold valid and the request stable until accepted. With bp=0 the next request follows the handshake directly.
  for (genvar c = 0; c < N; c++) begin : g_ch
    initial begin
      dma[c].valid = 0;
      dma[c].req = '0;
      wait (resetn);
      for (int k = 0; k < nreq; k++) begin
        @(negedge clk);
        dma[c].valid = 1;
        dma[c].req.paddr = plan[c][k].paddr;
        dma[c].req.len = plan[c][k].len;
        do @(posedge clk); while (!dma[c].ready);
        if (bp != 0) begin
          @(negedge clk);
          dma[c].valid = 0;
          repeat ($urandom % 3) @(negedge clk);
        end
      end
      @(negedge clk);
      dma[c].valid = 0;
    end

    assign acc_fire[c] = dma[c].valid && dma[c].ready;

    // Dynamic output backpressure
    always @(negedge clk) dst[c].tready = (bp == 0) || (($urandom % 3) != 0);

    // Dynamic output: stability under stall, byte-exact payload, TLAST, completion
    always @(posedge clk) if (resetn) begin
      if (stalled[c] && (!dst[c].tvalid || dst[c].tdata != sdata[c]))
        fail("dynamic output changed under backpressure");
      stalled[c] = dst[c].tvalid && !dst[c].tready;
      sdata[c] = dst[c].tdata;

      if (dst[c].tvalid && dst[c].tready) begin
        if (tlc[c] >= acc[c]) fail("data beat for a request not yet accepted");
        for (int k = 0; k < 64; k++) if (dst[c].tkeep[k]) begin
          rxb[c][rxn[c]] = dst[c].tdata[8*k +: 8];
          rxn[c]++;
        end
        if (rxn[c] > int'(plan[c][tlc[c]].len)) fail("more data than the request length");
        if (dst[c].tlast) begin
          if (rxn[c] != int'(plan[c][tlc[c]].len)) fail("TLAST before the request length");
          for (int i = 0; i < rxn[c]; i++)
            if (rxb[c][i] != pat(64'(plan[c][tlc[c]].paddr) + i)) fail("data mismatch");
          tlc[c]++;
          rxn[c] = 0;
        end
      end

      if (dma[c].rsp.done) begin
        dn[c]++;
        if (dn[c] > tlc[c]) fail("completion before the request's TLAST");
      end
    end
  end

  // Request acceptance, QDMA command checks and beat budget, data acceptance, and end of test.
  always @(posedge clk) if (resetn) begin
    desc_t d;
    dqe_t e;
    cyc++;
    if (cyc > 300000) fail("timeout");

    // Data beat accepted by the wrapper frees one beat of the budget
    src_acc = src.tvalid && src.tready;
    if (src_acc) begin
      outb--;
      if (src.tlast) stq.push_back(src.payload.qid);
    end

    for (int c = 0; c < N; c++) if (acc_fire[c]) begin
      push_desc(12'(c + 1), plan[c][acc[c]].paddr, int'(plan[c][acc[c]].len));
      acc[c]++;
    end

    if (cmd.valid && cmd.ready) begin
      if (exp_desc.size() == 0) fail("unexpected QDMA command");
      d = exp_desc.pop_front();
      if (cmd.req.addr != d.addr || cmd.req.len != d.len || cmd.req.qid != d.qid ||
          cmd.req.sop != d.sop || cmd.req.eop != d.eop || cmd.req.mrkr_req != d.mrkr)
        fail($sformatf("descriptor mismatch: addr=%h len=%0d qid=%0d sop=%b eop=%b mrkr=%b",
             cmd.req.addr, cmd.req.len, cmd.req.qid, cmd.req.sop, cmd.req.eop, cmd.req.mrkr_req));
      outb += beats_of(int'(cmd.req.len));
      if (outb > max_beats) max_beats = outb;
      if (bound != 0 && outb > BUDGET) fail("outstanding H2C beats exceed H2C_INFLIGHT_BEATS");
      e.d = d;
      e.t = cyc + lat;
      dq.push_back(e);
      ndesc++;
    end

    if (acc[0] == nreq && acc[1] == nreq && dn[0] == nreq && dn[1] == nreq &&
        tlc[0] == nreq && tlc[1] == nreq && exp_desc.size() == 0 && dq.size() == 0 &&
        stq.size() == 0 && !src.tvalid) begin
      $display("H2C_INFLIGHT_LIMIT_PASS EN=%0d BUDGET=%0d CHUNK=%0d MODE=%0d BP=%0d LAT=%0d requests=%0d descriptors=%0d max_beats_outstanding=%0d cycles=%0d",
               EN, BUDGET, CHUNK, mode, bp, lat, 2 * nreq, ndesc, max_beats, cyc);
      $finish;
    end
  end

  // QDMA model: emit each accepted descriptor's beats in order, after its latency
  desc_t cur;
  logic have_cur = 0;
  int boff;
  always @(negedge clk) if (resetn) begin
    if (!src.tvalid || src_acc) begin
      src.tvalid = 0;
      if ((have_cur || (dq.size() > 0 && cyc >= dq[0].t)) && (bp == 0 || ($urandom % 4) != 0)) begin
        int nb;
        logic last_in_desc;
        dqe_t e;
        if (!have_cur) begin
          e = dq.pop_front();
          cur = e.d;
          have_cur = 1;
          boff = 0;
        end
        nb = (cur.len == 0) ? 0 : ((int'(cur.len) - boff > 64) ? 64 : int'(cur.len) - boff);
        last_in_desc = (cur.len == 0) || (boff + nb == int'(cur.len));
        src.payload.qid = cur.qid;
        src.payload.err = 0;
        src.payload.zero_byte = (cur.len == 0);
        src.payload.mty = 6'(64 - nb);
        src.payload.tdata = '0;
        for (int k = 0; k < nb; k++) src.payload.tdata[8*k +: 8] = pat(cur.addr + 64'(boff + k));
        src.tlast = cur.eop && last_in_desc;
        src.tvalid = 1;
        boff += nb;
        if (last_in_desc) have_cur = 0;
      end
    end
  end

  // Command ready and completion status (one pulse per packet, after its TLAST was accepted)
  always @(negedge clk) begin
    cmd.ready = (bp == 0) || (($urandom % 3) != 0);
    sts.valid = 0;
    if (stq.size() > 0 && (bp == 0 || ($urandom % 2) == 0)) begin
      sts.valid = 1;
      sts.qid = stq.pop_front();
      sts.port_id = 0;
      sts.op = 8'h1;
      sts.data = 0;
    end
  end
endmodule
