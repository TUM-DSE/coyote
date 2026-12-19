/**
 * This file is part of the Coyote <https://github.com/fpgasystems/Coyote>
 *
 * MIT Licence
 * Copyright (c) 2021-2025, Systems Group, ETH Zurich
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

(* KEEP_HIERARCHY = "yes" *)
module axim_reg_array #(
    parameter integer                       N_STAGES = 2
) (
    input  logic                            aclk,
    input  logic                            aresetn,

    AXI4.s                              s_axi,
    AXI4.m                             m_axi
);

// ----------------------------------------------------------------------------------------------------------------------- 
// Register slices
// ----------------------------------------------------------------------------------------------------------------------- 
AXI4 #(.AXI4_DATA_BITS(AVX_DATA_BITS)) axi_s [N_STAGES+1] ();

`AXI_ASSIGN(s_axi, axi_s[0])
`AXI_ASSIGN(axi_s[N_STAGES], m_axi)

// The reset travels along the stages, one register per stage, so each reset
// hop is as short as a data hop. Stage i leaves reset i+1 cycles after
// the entry reset; every stage holds ready low while in reset. An entry register
// sits between the reset source and the first stage (+1 cycle).
logic [N_STAGES:0] reset_chain;
reset_pipe #(.N_STAGES(1)) inst_entry_reset (.aclk(aclk), .s_aresetn(aresetn), .m_aresetn(reset_chain[0]));

for(genvar i = 0; i < N_STAGES; i++) begin : stages
    // Each stage registers its own reset from the previous stage. Inner stages are two-entry
    // buffers with registered ready and unreset payload, so only their
    // occupancy is reset and only local state enables the payload. The last
    // stage keeps the register slice, which drives the consumer directly
    // from registers.
    logic stage_aresetn;
    reset_pipe #(.N_STAGES(1)) inst_reset (.aclk(aclk), .s_aresetn(reset_chain[i]), .m_aresetn(stage_aresetn));
    assign reset_chain[i+1] = stage_aresetn;
    if (i < N_STAGES-1) begin : buffered
        axi_buffer #(.REGISTER_RESPONSES(1'b1)) inst_reg (.aclk(aclk), .aresetn(stage_aresetn), .s_axi(axi_s[i]), .m_axi(axi_s[i+1]));
    end else begin : sliced
        axim_reg inst_reg (.aclk(aclk), .aresetn(stage_aresetn), .s_axi(axi_s[i]), .m_axi(axi_s[i+1]));
    end
end

endmodule