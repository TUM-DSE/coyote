`timescale 1ns / 1ps

import lynxTypes::*;

/**
 * @brief   Registered copy of the decouple vector for one group of decouplers.
 *
 * Each decoupler group takes its own copy so that the copy can be placed
 * next to the group instead of one register driving every group across the
 * device. Every copy delays the decouple vector by exactly one cycle, so all
 * groups still change state in the same cycle. The copies are not reset: they
 * follow the reset value of the decouple vector one cycle after it.
 *
 * KEEP_HIERARCHY keeps each copy a separate cell. Without it synthesis
 * flattens the copies and merges the equivalent registers (they share
 * clock and input), so one copy placed next to a resident service drove
 * the host decouplers of every region across an SLR (V80, three regions:
 * decouple_q -> axis_decoupler_gate -> application register-slice CE,
 * -1.13 ns at 250 MHz).
 */
(* KEEP_HIERARCHY = "yes" *)
module dcpl_copy #(
    parameter integer                       N_DCPL = N_REGIONS
) (
    input  logic                            aclk,

    input  logic [N_DCPL-1:0]               s_decouple,
    output logic [N_DCPL-1:0]               m_decouple
);

    (* DONT_TOUCH = "yes" *) logic [N_DCPL-1:0] decouple_q = '0;

    always_ff @(posedge aclk) begin
        decouple_q <= s_decouple;
    end

    assign m_decouple = decouple_q;

endmodule
