`timescale 1ns / 1ps

// Attaches a transport integrity verdict to the final beat of each frame.
//
// Beats pass through a fixed DELAY-cycle pipeline. Verdicts arrive in frame
// order, at the earliest with the frame's final transfer and at the latest
// VERDICT_LATENCY cycles after it, and are queued. When a final beat leaves
// the pipeline it takes the oldest queued verdict; a failed verdict marks the
// beat bad. A final beat that leaves without a verdict, or a verdict without
// a frame, is reported as a missing verdict and the beat is marked bad.
//
// With ENABLE=0 the module is a register stage and every beat is good.
module peer_frame_verdict #(
    parameter bit ENABLE = 1'b1,
    parameter int DATA_W = 512,
    parameter int KEEP_W = DATA_W / 8,
    // Cycles between the packed final beat entering this stage and its
    // verdict being required. Must cover the transport's verdict latency
    // measured from the packed beat.
    parameter int DELAY = 4
) (
    input  logic              aclk,
    input  logic              aresetn,
    input  logic [DATA_W-1:0] s_tdata,
    input  logic [KEEP_W-1:0] s_tkeep,
    input  logic              s_tlast,
    input  logic              s_tvalid,
    input  logic              verdict_valid,
    input  logic              verdict_pass,
    output logic [DATA_W-1:0] m_tdata,
    output logic [KEEP_W-1:0] m_tkeep,
    output logic              m_tlast,
    output logic              m_tbad,
    output logic              m_tvalid,
    output logic              verdict_missing,   // one cycle per missing/spurious verdict
    output logic              verdict_failed     // one cycle per failed verdict
);
    if (!ENABLE) begin : g_bypass
        always_ff @(posedge aclk) begin
            if (!aresetn)
                m_tvalid <= 1'b0;
            else
                m_tvalid <= s_tvalid;
            m_tdata <= s_tdata;
            m_tkeep <= s_tkeep;
            m_tlast <= s_tlast;
        end
        assign m_tbad = 1'b0;
        assign verdict_missing = 1'b0;
        assign verdict_failed = 1'b0;
        wire _unused = verdict_valid ^ verdict_pass;
    end else begin : g_verdict
        localparam int QUEUE_DEPTH = 2 * DELAY + 2;
        localparam int QUEUE_W = $clog2(QUEUE_DEPTH + 1);

        logic [DELAY-1:0] pipe_valid;
        logic [DELAY-1:0] pipe_last;
        logic [DATA_W-1:0] pipe_data [DELAY];
        logic [KEEP_W-1:0] pipe_keep [DELAY];

        logic [QUEUE_DEPTH-1:0] queue_pass;
        logic [QUEUE_W-1:0] queue_count;
        logic exit_valid;
        logic exit_last;
        logic take_verdict;
        logic have_verdict;
        logic head_pass;

        assign exit_valid = pipe_valid[DELAY-1];
        assign exit_last = pipe_last[DELAY-1];
        assign take_verdict = exit_valid && exit_last;
        assign have_verdict = queue_count != 0 || verdict_valid;
        assign head_pass = queue_count != 0 ? queue_pass[0] : verdict_pass;

        always_ff @(posedge aclk) begin
            if (!aresetn) begin
                pipe_valid <= '0;
                pipe_last <= '0;
            end else begin
                pipe_valid <= {pipe_valid[DELAY-2:0], s_tvalid};
                pipe_last <= {pipe_last[DELAY-2:0], s_tvalid && s_tlast};
            end
            pipe_data[0] <= s_tdata;
            pipe_keep[0] <= s_tkeep;
            for (int stage = 1; stage < DELAY; stage++) begin
                pipe_data[stage] <= pipe_data[stage - 1];
                pipe_keep[stage] <= pipe_keep[stage - 1];
            end
        end

        // Verdict queue: push on verdict_valid, pop when a final beat exits.
        // A verdict arriving in the exit cycle with an empty queue is used
        // directly.
        always_ff @(posedge aclk) begin
            if (!aresetn) begin
                queue_count <= '0;
                queue_pass <= '0;
                m_tvalid <= 1'b0;
                m_tbad <= 1'b0;
                verdict_missing <= 1'b0;
                verdict_failed <= 1'b0;
            end else begin
                verdict_missing <= 1'b0;
                verdict_failed <= 1'b0;
                m_tvalid <= exit_valid;
                m_tbad <= 1'b0;
                if (take_verdict) begin
                    if (!have_verdict) begin
                        m_tbad <= 1'b1;
                        verdict_missing <= 1'b1;
                    end else if (!head_pass) begin
                        m_tbad <= 1'b1;
                        verdict_failed <= 1'b1;
                    end
                end

                case ({verdict_valid, take_verdict && queue_count != 0})
                    2'b10: begin
                        if (take_verdict) begin
                            // Consumed directly in this cycle.
                        end else if (queue_count == QUEUE_W'(QUEUE_DEPTH)) begin
                            verdict_missing <= 1'b1;
                        end else begin
                            queue_pass[queue_count] <= verdict_pass;
                            queue_count <= queue_count + 1'b1;
                        end
                    end
                    2'b01: begin
                        queue_pass <= queue_pass >> 1;
                        queue_count <= queue_count - 1'b1;
                    end
                    2'b11: begin
                        queue_pass <= queue_pass >> 1;
                        queue_pass[queue_count - 1'b1] <= verdict_pass;
                    end
                    default: ;
                endcase
            end
            m_tdata <= pipe_data[DELAY-1];
            m_tkeep <= pipe_keep[DELAY-1];
            m_tlast <= exit_last;
        end

        // A verdict that is still queued when no frame can claim it is a
        // spurious verdict: more verdicts than frames in flight.
        logic [QUEUE_W:0] frames_in_pipe;
        always_comb begin
            frames_in_pipe = '0;
            for (int stage = 0; stage < DELAY; stage++)
                frames_in_pipe += (QUEUE_W+1)'(pipe_valid[stage] && pipe_last[stage]);
        end

        initial begin
            if (DELAY < 2)
                $fatal(1, "peer_frame_verdict DELAY must be at least 2");
        end

`ifndef SYNTHESIS
        always_ff @(posedge aclk) begin
            if (aresetn && (QUEUE_W+1)'(queue_count) > frames_in_pipe + 1)
                $display("WARN peer_frame_verdict: %0d verdicts queued for %0d frames",
                         queue_count, frames_in_pipe);
        end
`endif
    end
endmodule
