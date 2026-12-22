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

 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.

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

`include "axi_macros.svh"
`include "lynx_macros.svh"

/**
 * @brief   Host write path of an application whose host streams are owned
 *          by a resident dynamic service.
 *
 * Drop-in replacement for local_credits_host_wr. Requests are queued and
 * split at PMTU_HOST exactly as with credits, but the application's output is
 * passed to the service without credits: the service decides which host
 * write carries it, so it cannot be held back for this vFPGA's own write
 * requests. The service provides flow control. Only one host stream per
 * vFPGA is supported.
 *
 * The request output and the application's output are registered here (as
 * the credit arbiter and the data queue do in local_credits_host_wr), so the
 * region boundary is register to register in both directions.
 */
module local_forward_host_wr #(
    parameter N_DESTS                   = 1,
    parameter QDEPTH                    = 4
) (
    metaIntf.s                          s_req,
    metaIntf.m                          m_req,

    AXI4SR.s                            s_axis [N_DESTS],
    AXI4S.m                             m_axis,

    input  logic    					aclk,
	input  logic    					aresetn
);

    if (N_DESTS != 1) begin : gen_unsupported
        $error("local_forward_host_wr supports exactly one host stream");
    end

    metaIntf #(.STYPE(req_t)) req_q (.*);
    metaIntf #(.STYPE(req_t)) req_parsed (.*);
    AXI4S axis_d (.*);

    queue_meta #(.QDEPTH(QDEPTH)) inst_queue_sink (.aclk(aclk), .aresetn(aresetn), .s_meta(s_req), .m_meta(req_q));
    req_parser #(.PARSE_SIZE(PMTU_HOST)) inst_parser (.aclk(aclk), .aresetn(aresetn), .s_req(req_q), .m_req(req_parsed));
    meta_reg #(.DATA_BITS($bits(req_t))) inst_req_reg (.aclk(aclk), .aresetn(aresetn), .s_meta(req_parsed), .m_meta(m_req));

    assign axis_d.tvalid    = s_axis[0].tvalid;
    assign axis_d.tdata     = s_axis[0].tdata;
    assign axis_d.tkeep     = s_axis[0].tkeep;
    assign axis_d.tlast     = s_axis[0].tlast;
    assign s_axis[0].tready = axis_d.tready;

    axis_reg inst_dq_reg (.aclk(aclk), .aresetn(aresetn), .s_axis(axis_d), .m_axis(m_axis));

endmodule
