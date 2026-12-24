// SPDX-License-Identifier: MIT
// Copyright (c) 2026, Systems Group, ETH Zurich
`timescale 1ns/1ps

// Drives qdma_rd_wrapper with two channels, a behavioural QDMA H2C stream model
// (in-order descriptors, packet-level TLAST, marker completion) and random
// backpressure on the command and both data outputs. Checks the descriptor
// sequence, the in-flight bound, one completion and one TLAST per request, and
// byte-exact data. EN=0 is the unchunked negative control: it must fail the bound.
module tb #(
    parameter integer EN = 1,
    parameter integer CHUNK = 448
);
  import lynxTypes::*;

  localparam integer N = 2;
  localparam integer NREQ = 16;
  localparam integer MAXLEN = 4096;

  typedef struct packed { logic [PADDR_BITS-1:0] paddr; logic [LEN_BITS-1:0] len; } req_t;
  typedef struct packed { logic [63:0] addr; logic [15:0] len; logic [11:0] qid; logic sop, eop, mrkr; } desc_t;

  logic clk = 0, resetn = 0;
  always #5 clk = ~clk;

  dmaIntf dma [N] ();
  qdmaH2CIntf cmd ();
  qdmaH2CSts sts ();
  qdmaH2CS src ();
  AXI4S dst [N] ();

  qdma_rd_wrapper #(.N_CHAN(N), .EN_H2C_INFLIGHT_LIMIT(EN), .H2C_CHUNK_BYTES(CHUNK)) dut (
    clk, resetn, dma, cmd, sts, src, dst);

  // Byte at address a; the expected payload of every request.
  function automatic logic [7:0] pat(input logic [63:0] a);
    return 8'(a * 37 + (a >> 8) * 11 + (a >> 16) * 3);
  endfunction

  task automatic fail(input string msg);
    $fatal(1, "H2C_INFLIGHT_LIMIT_FAIL: %s", msg);
  endtask

  // Requests per channel: the listed tail and power-of-two sizes, then random lengths.
  req_t plan [N][NREQ];
  int fixed_len [8] = '{64, 448, 449, 512, 808, 4096, 1, 448};
  initial begin
    for (int c = 0; c < N; c++)
      for (int k = 0; k < NREQ; k++) begin
        plan[c][k].len = (k < 8) ? LEN_BITS'(fixed_len[(k + 4*c) % 8]) : LEN_BITS'(1 + $urandom % MAXLEN);
        plan[c][k].paddr = 44'h0100_0000 + 44'(c) * 44'h10_0000 + 44'($urandom % 32768);
      end
  end

  // Expected QDMA descriptors, in acceptance order, and the H2C stream model's queue.
  desc_t exp_desc [$];
  desc_t dq [$];
  logic [11:0] stq [$];
  int ndesc = 0, outstanding = 0, max_out = 0, cyc = 0;
  int acc [N], dn [N], tlc [N];
  wire acc_fire [N];
  logic [7:0] rxb [N][MAXLEN + 64];
  int rxn [N];
  logic stalled [N];
  logic [511:0] sdata [N];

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

  // Requesters: hold valid and request stable until accepted.
  for (genvar c = 0; c < N; c++) begin : g_ch
    initial begin
      dma[c].valid = 0;
      dma[c].req = '0;
      wait (resetn);
      for (int k = 0; k < NREQ; k++) begin
        @(negedge clk);
        dma[c].valid = 1;
        dma[c].req.paddr = plan[c][k].paddr;
        dma[c].req.len = plan[c][k].len;
        do @(posedge clk); while (!dma[c].ready);
        @(negedge clk);
        dma[c].valid = 0;
        repeat ($urandom % 3) @(negedge clk);
      end
    end

    // Dynamic output backpressure
    always @(negedge clk) dst[c].tready = ($urandom % 3) != 0;

    assign acc_fire[c] = dma[c].valid && dma[c].ready;

    // Dynamic-output and completion checks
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

  // Requests are accepted, then QDMA commands are checked, in one fixed order per edge:
  // with the limit off, a request and its command can be accepted on the same edge.
  always @(posedge clk) if (resetn) begin
    desc_t d;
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
      // With the limit, a chunk is issued only after the previous one has fully drained.
      if (EN != 0 && outstanding != 0) fail("next chunk issued before the previous chunk drained");
      outstanding += cmd.req.len;
      if (outstanding > max_out) max_out = outstanding;
      if (outstanding > CHUNK) fail("outstanding H2C bytes exceed H2C_CHUNK_BYTES");
      dq.push_back(d);
      ndesc++;
    end
  end

  // Command backpressure
  always @(negedge clk) cmd.ready = ($urandom % 3) != 0;

  // H2C stream: data beats accepted by the wrapper drain outstanding bytes; packet end schedules the completion
  logic src_acc = 0;
  always @(posedge clk) if (resetn) begin
    src_acc = src.tvalid && src.tready;
    if (src_acc) begin
      outstanding -= src.payload.zero_byte ? 0 : (src.tlast ? 64 - int'(src.payload.mty) : 64);
      if (src.tlast) stq.push_back(src.payload.qid);
    end
  end

  // QDMA model: emit each accepted descriptor as beats of its packet, with random gaps
  desc_t cur;
  logic have_cur = 0;
  int boff;
  always @(negedge clk) begin
    if (!src.tvalid || src_acc) begin
      src.tvalid = 0;
      if ((have_cur || dq.size() > 0) && ($urandom % 4) != 0) begin
        int nb;
        logic last_in_desc;
        if (!have_cur) begin
          cur = dq.pop_front();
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

  // Status: one completion per packet, after its TLAST was accepted
  always @(negedge clk) begin
    sts.valid = 0;
    if (stq.size() > 0 && ($urandom % 2) == 0) begin
      sts.valid = 1;
      sts.qid = stq.pop_front();
      sts.port_id = 0;
      sts.op = 8'h1;
      sts.data = 0;
    end
  end

  function automatic bit all_done();
    all_done = exp_desc.size() == 0 && dq.size() == 0 && !have_cur && stq.size() == 0 && !src.tvalid;
    for (int c = 0; c < N; c++)
      all_done &= (acc[c] == NREQ && dn[c] == NREQ && tlc[c] == NREQ);
  endfunction

  initial begin
    src.tvalid = 0; src.tlast = 0; src.payload = '0;
    sts.valid = 0; sts.qid = 0; sts.port_id = 0; sts.op = 0; sts.data = 0;
    cmd.ready = 0;
    for (int c = 0; c < N; c++) begin acc[c] = 0; dn[c] = 0; tlc[c] = 0; rxn[c] = 0; stalled[c] = 0; end
    repeat (2) @(posedge clk);
    resetn = 1;
  end

  always @(posedge clk) if (resetn) begin
    cyc++;
    if (cyc > 200000) fail("timeout");
    if (all_done()) begin
      $display("H2C_INFLIGHT_LIMIT_PASS EN=%0d CHUNK=%0d descriptors=%0d max_outstanding=%0d",
               EN, CHUNK, ndesc, max_out);
      $finish;
    end
  end
endmodule
