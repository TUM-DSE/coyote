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
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */

`timescale 1ns / 1ps

import lynxTypes::*;

/**
 * A72 control port: splits the CIPS M_AXI_FPD master between the shell control
 * window (axi_main, through the static SmartConnect) and the direct control
 * window, and answers a small identity/scratch block at the port itself.
 *
 *   [DIRECT_BASE, DIRECT_BASE + DIRECT_BYTES)  direct window
 *       offset < PROBE_BYTES                    port registers (this module)
 *       other offsets                           m_direct (AXI4-Lite, offset address)
 *   any other address                           m_shell (AXI4, to the SmartConnect), rebased
 *                                               from SHELL_BASE to SHELL_TARGET
 *
 * Port registers (64-bit):
 *   0x000  identity  {32'h0000_0001, "APUC"} (read-only)
 *   0x008  scratch   read/write
 *   other  read 0, writes ignored
 *
 * The direct window carries one read and one write at a time. Bursts are split
 * into single beats (INCR and WRAP advance by the beat size, FIXED does not;
 * Device accesses from the A72 are single beats). Exclusive accesses get OKAY,
 * so an exclusive sequence to the direct window fails as on any slave without
 * exclusive monitors.
 *
 * Ordering: transactions may target either window, but a direction (read or
 * write) only switches windows when every transaction it has outstanding in
 * the other window has completed, so responses return in request order as AXI
 * requires for any ID. A write's data is routed only after its address has been
 * decoded.
 *
 * The three request channels from the CIPS are registered (one entry each), so
 * neither window adds a combinational path back to the CIPS ready inputs. The
 * shell window costs one cycle on its request channels; its responses pass
 * through a two-way mux.
 */
module apu_ctrl_port #(
    parameter integer               ID_BITS      = 16,
    parameter integer               ADDR_BITS    = 44,
    parameter integer               USER_BITS    = 16,
    parameter logic [ADDR_BITS-1:0] DIRECT_BASE  = 44'h4_1000_0000,
    parameter logic [ADDR_BITS-1:0] DIRECT_BYTES = 44'h0_1000_0000,
    parameter logic [ADDR_BITS-1:0] PROBE_BYTES  = 44'h0_0000_1000,
    parameter logic [ADDR_BITS-1:0] SHELL_BASE   = 44'h4_0000_0000,
    parameter logic [ADDR_BITS-1:0] SHELL_TARGET = 44'h4_0000_0000
) (
    input  logic                    aclk,
    input  logic                    aresetn,

    // From the CIPS M_AXI_FPD (AXI4, 64-bit data)
    input  logic [ID_BITS-1:0]      s_awid,
    input  logic [ADDR_BITS-1:0]    s_awaddr,
    input  logic [7:0]              s_awlen,
    input  logic [2:0]              s_awsize,
    input  logic [1:0]              s_awburst,
    input  logic [0:0]              s_awlock,
    input  logic [3:0]              s_awcache,
    input  logic [2:0]              s_awprot,
    input  logic [3:0]              s_awqos,
    input  logic [USER_BITS-1:0]    s_awuser,
    input  logic                    s_awvalid,
    output logic                    s_awready,
    input  logic [63:0]             s_wdata,
    input  logic [7:0]              s_wstrb,
    input  logic                    s_wlast,
    input  logic                    s_wvalid,
    output logic                    s_wready,
    output logic [ID_BITS-1:0]      s_bid,
    output logic [1:0]              s_bresp,
    output logic                    s_bvalid,
    input  logic                    s_bready,
    input  logic [ID_BITS-1:0]      s_arid,
    input  logic [ADDR_BITS-1:0]    s_araddr,
    input  logic [7:0]              s_arlen,
    input  logic [2:0]              s_arsize,
    input  logic [1:0]              s_arburst,
    input  logic [0:0]              s_arlock,
    input  logic [3:0]              s_arcache,
    input  logic [2:0]              s_arprot,
    input  logic [3:0]              s_arqos,
    input  logic [USER_BITS-1:0]    s_aruser,
    input  logic                    s_arvalid,
    output logic                    s_arready,
    output logic [ID_BITS-1:0]      s_rid,
    output logic [63:0]             s_rdata,
    output logic [1:0]              s_rresp,
    output logic                    s_rlast,
    output logic                    s_rvalid,
    input  logic                    s_rready,

    // Shell control window (AXI4, same signals as the CIPS master)
    output logic [ID_BITS-1:0]      m_shell_awid,
    output logic [ADDR_BITS-1:0]    m_shell_awaddr,
    output logic [7:0]              m_shell_awlen,
    output logic [2:0]              m_shell_awsize,
    output logic [1:0]              m_shell_awburst,
    output logic [0:0]              m_shell_awlock,
    output logic [3:0]              m_shell_awcache,
    output logic [2:0]              m_shell_awprot,
    output logic [3:0]              m_shell_awqos,
    output logic [USER_BITS-1:0]    m_shell_awuser,
    output logic                    m_shell_awvalid,
    input  logic                    m_shell_awready,
    output logic [63:0]             m_shell_wdata,
    output logic [7:0]              m_shell_wstrb,
    output logic                    m_shell_wlast,
    output logic                    m_shell_wvalid,
    input  logic                    m_shell_wready,
    input  logic [ID_BITS-1:0]      m_shell_bid,
    input  logic [1:0]              m_shell_bresp,
    input  logic                    m_shell_bvalid,
    output logic                    m_shell_bready,
    output logic [ID_BITS-1:0]      m_shell_arid,
    output logic [ADDR_BITS-1:0]    m_shell_araddr,
    output logic [7:0]              m_shell_arlen,
    output logic [2:0]              m_shell_arsize,
    output logic [1:0]              m_shell_arburst,
    output logic [0:0]              m_shell_arlock,
    output logic [3:0]              m_shell_arcache,
    output logic [2:0]              m_shell_arprot,
    output logic [3:0]              m_shell_arqos,
    output logic [USER_BITS-1:0]    m_shell_aruser,
    output logic                    m_shell_arvalid,
    input  logic                    m_shell_arready,
    input  logic [ID_BITS-1:0]      m_shell_rid,
    input  logic [63:0]             m_shell_rdata,
    input  logic [1:0]              m_shell_rresp,
    input  logic                    m_shell_rlast,
    input  logic                    m_shell_rvalid,
    output logic                    m_shell_rready,

    // Direct control window (AXI4-Lite, address = offset in the window)
    AXI4L.m                         m_direct
);

localparam logic [1:0] RESP_OKAY = 2'b00;
localparam logic [63:0] IDENTITY = 64'h0000_0001_4150_5543;

function automatic logic in_direct(input logic [ADDR_BITS-1:0] addr);
    return (addr >= DIRECT_BASE) && (addr - DIRECT_BASE < DIRECT_BYTES);
endfunction

// Next beat address of a split burst (FIXED stays, INCR/WRAP advance aligned).
function automatic logic [ADDR_BITS-1:0] next_beat(
    input logic [ADDR_BITS-1:0] addr, input logic [2:0] size, input logic [1:0] burst
);
    logic [ADDR_BITS-1:0] step;
    step = ADDR_BITS'(1) << size;
    if (burst == 2'b00) return addr;
    return (addr & ~(step - 1)) + step;
endfunction

function automatic logic [1:0] worse(input logic [1:0] a, input logic [1:0] b);
    return (a > b) ? a : b;
endfunction

// ---------------------------------------------------------------------------
// Request holding registers (one entry per channel)
// ---------------------------------------------------------------------------
logic                   ar_q_valid, ar_q_direct;
logic [ID_BITS-1:0]     ar_q_id;
logic [ADDR_BITS-1:0]   ar_q_addr;
logic [7:0]             ar_q_len;
logic [2:0]             ar_q_size;
logic [1:0]             ar_q_burst;
logic [0:0]             ar_q_lock;
logic [3:0]             ar_q_cache, ar_q_qos;
logic [2:0]             ar_q_prot;
logic [USER_BITS-1:0]   ar_q_user;
logic                   ar_q_take;

logic                   aw_q_valid, aw_q_direct;
logic [ID_BITS-1:0]     aw_q_id;
logic [ADDR_BITS-1:0]   aw_q_addr;
logic [7:0]             aw_q_len;
logic [2:0]             aw_q_size;
logic [1:0]             aw_q_burst;
logic [0:0]             aw_q_lock;
logic [3:0]             aw_q_cache, aw_q_qos;
logic [2:0]             aw_q_prot;
logic [USER_BITS-1:0]   aw_q_user;
logic                   aw_q_take;

logic                   w_q_valid;
logic [63:0]            w_q_data;
logic [7:0]             w_q_strb;
logic                   w_q_last;
logic                   w_q_take;

assign s_arready = !ar_q_valid;
assign s_awready = !aw_q_valid;
assign s_wready  = !w_q_valid;

always_ff @(posedge aclk) begin
    if (!aresetn) begin
        ar_q_valid <= 1'b0;
        aw_q_valid <= 1'b0;
        w_q_valid  <= 1'b0;
    end else begin
        if (s_arvalid && s_arready) ar_q_valid <= 1'b1;
        else if (ar_q_take)         ar_q_valid <= 1'b0;
        if (s_awvalid && s_awready) aw_q_valid <= 1'b1;
        else if (aw_q_take)         aw_q_valid <= 1'b0;
        if (s_wvalid && s_wready)   w_q_valid  <= 1'b1;
        else if (w_q_take)          w_q_valid  <= 1'b0;
    end
end

always_ff @(posedge aclk) begin
    if (s_arvalid && s_arready) begin
        ar_q_id <= s_arid; ar_q_addr <= s_araddr; ar_q_len <= s_arlen; ar_q_size <= s_arsize;
        ar_q_burst <= s_arburst; ar_q_lock <= s_arlock; ar_q_cache <= s_arcache;
        ar_q_prot <= s_arprot; ar_q_qos <= s_arqos; ar_q_user <= s_aruser;
        ar_q_direct <= in_direct(s_araddr);
    end
    if (s_awvalid && s_awready) begin
        aw_q_id <= s_awid; aw_q_addr <= s_awaddr; aw_q_len <= s_awlen; aw_q_size <= s_awsize;
        aw_q_burst <= s_awburst; aw_q_lock <= s_awlock; aw_q_cache <= s_awcache;
        aw_q_prot <= s_awprot; aw_q_qos <= s_awqos; aw_q_user <= s_awuser;
        aw_q_direct <= in_direct(s_awaddr);
    end
    if (s_wvalid && s_wready) begin
        w_q_data <= s_wdata; w_q_strb <= s_wstrb; w_q_last <= s_wlast;
    end
end

// ---------------------------------------------------------------------------
// Port registers
// ---------------------------------------------------------------------------
logic [63:0] scratch;

function automatic logic [63:0] probe_read(input logic [ADDR_BITS-1:0] offset, input logic [63:0] scratch_value);
    case (offset[11:3])
        9'd0:    return IDENTITY;
        9'd1:    return scratch_value;
        default: return 64'd0;
    endcase
endfunction

// ---------------------------------------------------------------------------
// Reads
// ---------------------------------------------------------------------------
typedef enum logic [1:0] {RD_IDLE, RD_ADDR, RD_DATA, RD_RESP} rd_state_t;
rd_state_t              rd_state;
logic [3:0]             shell_rd_out;     // shell-window reads outstanding
logic [ID_BITS-1:0]     rd_id;
logic [ADDR_BITS-1:0]   rd_addr;          // absolute address of the current beat
logic [7:0]             rd_beats;         // beats left after the current one
logic [2:0]             rd_size;
logic [1:0]             rd_burst;
logic [63:0]            d_rdata;
logic [1:0]             d_rresp;
logic                   d_rlast;
logic                   d_rvalid;
logic                   direct_rd_active;

assign direct_rd_active = (rd_state != RD_IDLE);

// Shell window: the holding register drives the SmartConnect directly.
assign m_shell_arvalid = ar_q_valid && !ar_q_direct && !direct_rd_active;
assign m_shell_arid    = ar_q_id;
assign m_shell_araddr  = ar_q_addr - SHELL_BASE + SHELL_TARGET;
assign m_shell_arlen   = ar_q_len;
assign m_shell_arsize  = ar_q_size;
assign m_shell_arburst = ar_q_burst;
assign m_shell_arlock  = ar_q_lock;
assign m_shell_arcache = ar_q_cache;
assign m_shell_arprot  = ar_q_prot;
assign m_shell_arqos   = ar_q_qos;
assign m_shell_aruser  = ar_q_user;

logic rd_start;
assign rd_start  = ar_q_valid && ar_q_direct && (rd_state == RD_IDLE) && (shell_rd_out == 0);
assign ar_q_take = (m_shell_arvalid && m_shell_arready) || rd_start;

// Responses: the direct window owns R while a direct read is active; no
// shell-window read is outstanding then.
assign s_rvalid       = direct_rd_active ? d_rvalid : m_shell_rvalid;
assign s_rid          = direct_rd_active ? rd_id    : m_shell_rid;
assign s_rdata        = direct_rd_active ? d_rdata  : m_shell_rdata;
assign s_rresp        = direct_rd_active ? d_rresp  : m_shell_rresp;
assign s_rlast        = direct_rd_active ? d_rlast  : m_shell_rlast;
assign m_shell_rready = s_rready && !direct_rd_active;

assign m_direct.arprot   = 3'b000;
assign m_direct.arqos    = 4'b0;
assign m_direct.arregion = 4'b0;
assign m_direct.rready   = (rd_state == RD_DATA);

always_ff @(posedge aclk) begin
    if (!aresetn) begin
        shell_rd_out <= '0;
    end else begin
        case ({m_shell_arvalid && m_shell_arready, m_shell_rvalid && m_shell_rready && m_shell_rlast})
            2'b10:   shell_rd_out <= shell_rd_out + 1;
            2'b01:   shell_rd_out <= shell_rd_out - 1;
            default: ;
        endcase
    end
end

// Issue one beat of the current direct read: port registers answer at once.
task automatic rd_issue(input logic [ADDR_BITS-1:0] addr, input logic [7:0] beats_left);
    if (addr - DIRECT_BASE < PROBE_BYTES) begin
        d_rdata  <= probe_read(addr - DIRECT_BASE, scratch);
        d_rresp  <= RESP_OKAY;
        d_rlast  <= (beats_left == 0);
        d_rvalid <= 1'b1;
        rd_state <= RD_RESP;
    end else begin
        m_direct.araddr  <= AXI_ADDR_BITS'(addr - DIRECT_BASE);
        m_direct.arvalid <= 1'b1;
        rd_state <= RD_ADDR;
    end
endtask

always_ff @(posedge aclk) begin
    if (!aresetn) begin
        rd_state         <= RD_IDLE;
        d_rvalid         <= 1'b0;
        m_direct.arvalid <= 1'b0;
    end else begin
        case (rd_state)
            RD_IDLE: if (rd_start) begin
                rd_id    <= ar_q_id;
                rd_addr  <= ar_q_addr;
                rd_beats <= ar_q_len;
                rd_size  <= ar_q_size;
                rd_burst <= ar_q_burst;
                rd_issue(ar_q_addr, ar_q_len);
            end
            RD_ADDR: if (m_direct.arready) begin
                m_direct.arvalid <= 1'b0;
                rd_state <= RD_DATA;
            end
            RD_DATA: if (m_direct.rvalid) begin
                d_rdata  <= m_direct.rdata;
                d_rresp  <= m_direct.rresp;
                d_rlast  <= (rd_beats == 0);
                d_rvalid <= 1'b1;
                rd_state <= RD_RESP;
            end
            RD_RESP: if (s_rready) begin
                d_rvalid <= 1'b0;
                if (rd_beats == 0) begin
                    rd_state <= RD_IDLE;
                end else begin
                    rd_beats <= rd_beats - 1;
                    rd_addr  <= next_beat(rd_addr, rd_size, rd_burst);
                    rd_issue(next_beat(rd_addr, rd_size, rd_burst), rd_beats - 1);
                end
            end
            default: rd_state <= RD_IDLE;
        endcase
    end
end

// ---------------------------------------------------------------------------
// Writes
// ---------------------------------------------------------------------------
typedef enum logic [2:0] {WR_IDLE, WR_DATA, WR_SEND, WR_RESP, WR_BOUT} wr_state_t;
wr_state_t              wr_state;
logic [3:0]             shell_wr_out;     // shell-window writes awaiting B
logic signed [4:0]      shell_w_debt;     // shell-window AWs whose data is not yet all sent
logic [ID_BITS-1:0]     wr_id;
logic [ADDR_BITS-1:0]   wr_addr;
logic [7:0]             wr_beats;
logic [2:0]             wr_size;
logic [1:0]             wr_burst;
logic [1:0]             wr_resp;
logic                   d_bvalid;
logic                   aw_sent, w_sent;
logic                   direct_wr_active;

assign direct_wr_active = (wr_state != WR_IDLE);

assign m_shell_awvalid = aw_q_valid && !aw_q_direct && !direct_wr_active;
assign m_shell_awid    = aw_q_id;
assign m_shell_awaddr  = aw_q_addr - SHELL_BASE + SHELL_TARGET;
assign m_shell_awlen   = aw_q_len;
assign m_shell_awsize  = aw_q_size;
assign m_shell_awburst = aw_q_burst;
assign m_shell_awlock  = aw_q_lock;
assign m_shell_awcache = aw_q_cache;
assign m_shell_awprot  = aw_q_prot;
assign m_shell_awqos   = aw_q_qos;
assign m_shell_awuser  = aw_q_user;

// Write data goes to the shell window once its AW is known to go there: either
// an accepted shell AW still owes data, or the waiting AW is a shell AW whose
// data has not started (the SmartConnect may want W before it takes AW).
assign m_shell_wvalid = w_q_valid && !direct_wr_active &&
                        ((shell_w_debt > 0) || (shell_w_debt == 0 && aw_q_valid && !aw_q_direct));
assign m_shell_wdata  = w_q_data;
assign m_shell_wstrb  = w_q_strb;
assign m_shell_wlast  = w_q_last;

logic wr_start;
assign wr_start  = aw_q_valid && aw_q_direct && (wr_state == WR_IDLE) && (shell_wr_out == 0) && (shell_w_debt == 0);
assign aw_q_take = (m_shell_awvalid && m_shell_awready) || wr_start;

logic w_direct_take;
assign w_direct_take = w_q_valid && (wr_state == WR_DATA || (wr_state == WR_IDLE && wr_start));
assign w_q_take = (m_shell_wvalid && m_shell_wready) || w_direct_take;

assign s_bvalid       = direct_wr_active ? d_bvalid : m_shell_bvalid;
assign s_bid          = direct_wr_active ? wr_id    : m_shell_bid;
assign s_bresp        = direct_wr_active ? wr_resp  : m_shell_bresp;
assign m_shell_bready = s_bready && !direct_wr_active;

assign m_direct.awprot   = 3'b000;
assign m_direct.awqos    = 4'b0;
assign m_direct.awregion = 4'b0;
assign m_direct.bready   = (wr_state == WR_RESP);

always_ff @(posedge aclk) begin
    if (!aresetn) begin
        shell_wr_out <= '0;
        shell_w_debt <= '0;
    end else begin
        case ({m_shell_awvalid && m_shell_awready, m_shell_bvalid && m_shell_bready})
            2'b10:   shell_wr_out <= shell_wr_out + 1;
            2'b01:   shell_wr_out <= shell_wr_out - 1;
            default: ;
        endcase
        case ({m_shell_awvalid && m_shell_awready, m_shell_wvalid && m_shell_wready && m_shell_wlast})
            2'b10:   shell_w_debt <= shell_w_debt + 1;
            2'b01:   shell_w_debt <= shell_w_debt - 1;
            default: ;
        endcase
    end
end

// Take one data beat of the current direct write: port registers apply it at
// once, other beats go out as one AXI4-Lite write.
task automatic wr_beat(
    input logic [ADDR_BITS-1:0] addr, input logic [7:0] beats_left,
    input logic [2:0] size, input logic [1:0] burst
);
    if (addr - DIRECT_BASE < PROBE_BYTES) begin
        if (((addr - DIRECT_BASE) >> 3) == 1) begin
            for (int b = 0; b < 8; b++) if (w_q_strb[b]) scratch[8*b +: 8] <= w_q_data[8*b +: 8];
        end
        if (beats_left == 0) begin
            d_bvalid <= 1'b1;
            wr_state <= WR_BOUT;
        end else begin
            wr_beats <= beats_left - 1;
            wr_addr  <= next_beat(addr, size, burst);
            wr_state <= WR_DATA;
        end
    end else begin
        m_direct.awaddr  <= AXI_ADDR_BITS'(addr - DIRECT_BASE);
        m_direct.awvalid <= 1'b1;
        m_direct.wdata   <= w_q_data;
        m_direct.wstrb   <= w_q_strb;
        m_direct.wvalid  <= 1'b1;
        aw_sent  <= 1'b0;
        w_sent   <= 1'b0;
        wr_state <= WR_SEND;
    end
endtask

always_ff @(posedge aclk) begin
    if (!aresetn) begin
        wr_state         <= WR_IDLE;
        d_bvalid         <= 1'b0;
        m_direct.awvalid <= 1'b0;
        m_direct.wvalid  <= 1'b0;
        scratch          <= '0;
    end else begin
        case (wr_state)
            WR_IDLE: if (wr_start) begin
                wr_id    <= aw_q_id;
                wr_addr  <= aw_q_addr;
                wr_beats <= aw_q_len;
                wr_size  <= aw_q_size;
                wr_burst <= aw_q_burst;
                wr_resp  <= RESP_OKAY;
                if (w_q_valid) wr_beat(aw_q_addr, aw_q_len, aw_q_size, aw_q_burst);
                else           wr_state <= WR_DATA;
            end
            WR_DATA: if (w_q_valid) wr_beat(wr_addr, wr_beats, wr_size, wr_burst);
            WR_SEND: begin
                if (m_direct.awready) m_direct.awvalid <= 1'b0;
                if (m_direct.wready)  m_direct.wvalid  <= 1'b0;
                if ((aw_sent || m_direct.awready) && (w_sent || m_direct.wready)) wr_state <= WR_RESP;
                if (m_direct.awready) aw_sent <= 1'b1;
                if (m_direct.wready)  w_sent  <= 1'b1;
            end
            WR_RESP: if (m_direct.bvalid) begin
                wr_resp <= worse(wr_resp, m_direct.bresp);
                if (wr_beats == 0) begin
                    d_bvalid <= 1'b1;
                    wr_state <= WR_BOUT;
                end else begin
                    wr_beats <= wr_beats - 1;
                    wr_addr  <= next_beat(wr_addr, wr_size, wr_burst);
                    wr_state <= WR_DATA;
                end
            end
            WR_BOUT: if (s_bready) begin
                d_bvalid <= 1'b0;
                wr_state <= WR_IDLE;
            end
            default: wr_state <= WR_IDLE;
        endcase
    end
end

endmodule
