`timescale 1ns / 1ps

/**
 * @brief   Registered local copy of an active-low synchronous reset.
 *
 * The first stage is kept as its own register so that each instance has a
 * distinct copy that the placer can move towards its consumers; the last
 * stage is replicated by synthesis so that no copy drives more than 32 loads.
 * Assertion and release are both delayed by exactly N_STAGES cycles.
 */
module reset_pipe #(
    parameter integer                       N_STAGES = 2
) (
    input  logic                            aclk,
    input  logic                            s_aresetn,
    output logic                            m_aresetn
);

    (* DONT_TOUCH = "yes" *) logic aresetn_head = 1'b0;

    always_ff @(posedge aclk) begin
        aresetn_head <= s_aresetn;
    end

    (* max_fanout = 32 *) logic aresetn_tail = 1'b0;

    if (N_STAGES <= 1) begin : single
        assign m_aresetn = aresetn_head;
    end
    else if (N_STAGES == 2) begin : pair
        always_ff @(posedge aclk) aresetn_tail <= aresetn_head;
        assign m_aresetn = aresetn_tail;
    end
    else begin : chain
        logic [N_STAGES-3:0] aresetn_mid = '0;

        always_ff @(posedge aclk) begin
            aresetn_mid[0] <= aresetn_head;
            for (int i = 1; i < N_STAGES-2; i++)
                aresetn_mid[i] <= aresetn_mid[i-1];
            aresetn_tail <= aresetn_mid[N_STAGES-3];
        end

        assign m_aresetn = aresetn_tail;
    end

endmodule
