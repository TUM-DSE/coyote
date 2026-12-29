`timescale 1ns / 1ps

// Store-and-forward frame buffer. A frame becomes visible at the output only
// after its final beat was written without the bad flag. A bad final beat or
// a frame longer than MAX_FRAME_BEATS removes the frame being written.
//
// flush (one cycle) ends the current epoch: the frame being written and every
// stored frame whose first beat has not been delivered are removed. A frame
// whose first beat was already delivered is delivered to its end, so the
// output never carries a truncated frame. No beat is accepted until that
// remainder has been delivered.
//
// The output side is registered: the RAM read is followed by a two-entry
// queue, so m_tvalid/m_tdata never depend combinationally on the RAM or on
// s_*, and steady streaming sustains one beat per cycle.
module peer_frame_commit_buffer #(
    parameter int DATA_W = 512,
    parameter int KEEP_W = DATA_W / 8,
    parameter int DEPTH = 256,
    parameter int MAX_FRAME_BEATS = 128
) (
    input  logic              aclk,
    input  logic              aresetn,
    input  logic              flush,
    input  logic [DATA_W-1:0] s_tdata,
    input  logic [KEEP_W-1:0] s_tkeep,
    input  logic              s_tlast,
    input  logic              s_tbad,
    input  logic              s_tvalid,
    output logic              s_tready,
    output logic [DATA_W-1:0] m_tdata,
    output logic [KEEP_W-1:0] m_tkeep,
    output logic              m_tlast,
    output logic              m_tvalid,
    input  logic              m_tready,
    output logic              frame_committed,  // one cycle per committed frame
    output logic              frame_dropped,    // one cycle per bad or oversize frame
    output logic              frame_oversize,   // one cycle per oversize frame
    output logic [15:0]       flushed_frames,   // frames removed by the last flush (valid with flush_done)
    output logic              flush_done,       // one cycle when a flush completed
    output logic [$clog2(DEPTH+1)-1:0] occupancy
);
    localparam int ADDR_W = $clog2(DEPTH);
    localparam int COUNT_W = $clog2(DEPTH + 1);
    localparam int FRAME_W = $clog2(MAX_FRAME_BEATS + 1);
    localparam int WORD_W = DATA_W + KEEP_W + 1;

    (* ram_style = "block" *) logic [WORD_W-1:0] ram [DEPTH];
    // Final-beat flags, read without latency to stop reads at a frame end.
    (* ram_style = "distributed" *) logic last_flag [DEPTH];
    logic ram_last_at_read;

    logic [ADDR_W:0] wr_ptr;      // next write address
    logic [ADDR_W:0] commit_ptr;  // end of the last committed frame
    logic [ADDR_W:0] rd_ptr;      // next RAM read
    logic [FRAME_W-1:0] frame_beats;
    logic discarding;             // dropping the rest of an oversize frame
    logic finishing;              // after flush: delivering a started frame
    logic read_frame_open;        // a frame has words read but not its final word
    logic out_frame_open;         // a frame has beats delivered but not its final beat
    logic [15:0] frames_stored;   // committed frames whose final beat is not delivered
    logic [COUNT_W-1:0] used;

    assign used = COUNT_W'(wr_ptr - rd_ptr);
    assign occupancy = used;

    assign s_tready = aresetn && !flush && !finishing &&
                      (discarding || used < COUNT_W'(DEPTH));

    wire accept = s_tvalid && s_tready;
    wire write_beat = accept && !discarding;
    wire beat_oversize = write_beat && !s_tlast &&
                         frame_beats == FRAME_W'(MAX_FRAME_BEATS - 1);
    wire commit = write_beat && s_tlast && !s_tbad;

    always_ff @(posedge aclk) begin
        if (write_beat) begin
            ram[wr_ptr[ADDR_W-1:0]] <= {s_tlast, s_tkeep, s_tdata};
            last_flag[wr_ptr[ADDR_W-1:0]] <= s_tlast;
        end
    end
    assign ram_last_at_read = last_flag[rd_ptr[ADDR_W-1:0]];

    // Read side: one-cycle RAM read into a two-entry queue.
    logic [1:0] queue_count;
    logic read_pending;
    logic [WORD_W-1:0] head_word;
    logic [WORD_W-1:0] tail_word;
    logic [WORD_W-1:0] read_word;
    logic read_issue;
    logic dequeue;
    logic delivered_last;
    logic [1:0] queue_after;
    logic stop_reads;

    assign dequeue = m_tvalid && m_tready;
    assign delivered_last = dequeue && m_tlast;
    // While finishing, only words of the frame in delivery are read.
    assign stop_reads = flush || (finishing && !read_frame_open);
    assign read_issue = rd_ptr != commit_ptr && !stop_reads &&
                        (2'(queue_count) + 2'(read_pending) - 2'(dequeue)) < 2'd2;

    always_ff @(posedge aclk) begin
        if (read_issue)
            read_word <= ram[rd_ptr[ADDR_W-1:0]];
    end

    assign m_tvalid = queue_count != 0;
    assign {m_tlast, m_tkeep, m_tdata} = head_word;
    assign queue_after = queue_count - 2'(dequeue);

    always_ff @(posedge aclk) begin
        if (dequeue)
            head_word <= tail_word;
        if (read_pending) begin
            if (queue_after == 0)
                head_word <= read_word;
            else
                tail_word <= read_word;
        end
    end

    // Remove every stored word: the queue, a pending read and the RAM.
    task automatic drop_all();
        queue_count <= '0;
        read_pending <= 1'b0;
        read_frame_open <= 1'b0;
        rd_ptr <= rd_ptr + (read_issue ? 1'b1 : 1'b0);
        wr_ptr <= rd_ptr + (read_issue ? 1'b1 : 1'b0);
        commit_ptr <= rd_ptr + (read_issue ? 1'b1 : 1'b0);
        frames_stored <= '0;
    endtask

    logic [15:0] flush_count;

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            wr_ptr <= '0;
            commit_ptr <= '0;
            rd_ptr <= '0;
            frame_beats <= '0;
            discarding <= 1'b0;
            finishing <= 1'b0;
            read_frame_open <= 1'b0;
            out_frame_open <= 1'b0;
            frames_stored <= '0;
            queue_count <= '0;
            read_pending <= 1'b0;
            frame_committed <= 1'b0;
            frame_dropped <= 1'b0;
            frame_oversize <= 1'b0;
            flush_done <= 1'b0;
            flushed_frames <= '0;
            flush_count <= '0;
        end else begin
            frame_committed <= commit;
            frame_dropped <= 1'b0;
            frame_oversize <= 1'b0;
            flush_done <= 1'b0;

            // Write side.
            if (discarding) begin
                if (accept && s_tlast)
                    discarding <= 1'b0;
            end else if (write_beat) begin
                if (s_tlast) begin
                    frame_beats <= '0;
                    if (s_tbad) begin
                        wr_ptr <= commit_ptr;
                        frame_dropped <= 1'b1;
                    end else begin
                        wr_ptr <= wr_ptr + 1'b1;
                        commit_ptr <= wr_ptr + 1'b1;
                    end
                end else if (beat_oversize) begin
                    frame_beats <= '0;
                    wr_ptr <= commit_ptr;
                    discarding <= 1'b1;
                    frame_dropped <= 1'b1;
                    frame_oversize <= 1'b1;
                end else begin
                    frame_beats <= frame_beats + 1'b1;
                    wr_ptr <= wr_ptr + 1'b1;
                end
            end

            // Read side.
            if (read_issue) begin
                rd_ptr <= rd_ptr + 1'b1;
                read_frame_open <= !ram_last_at_read;
            end
            read_pending <= read_issue;
            queue_count <= queue_after + 2'(read_pending);
            if (dequeue)
                out_frame_open <= !m_tlast;

            case ({commit, delivered_last})
                2'b10: frames_stored <= frames_stored + 1'b1;
                2'b01: frames_stored <= frames_stored - 1'b1;
                default: ;
            endcase

            // Epoch end.
            if (flush) begin
                frame_beats <= '0;
                discarding <= 1'b0;
                if (out_frame_open && !delivered_last) begin
                    // Deliver the started frame; drop the uncommitted one now
                    // and the rest once the started frame has been delivered.
                    finishing <= 1'b1;
                    wr_ptr <= commit_ptr;
                    flush_count <= frames_stored - 16'd1 + 16'(frame_beats != 0);
                end else begin
                    drop_all();
                    out_frame_open <= 1'b0;
                    flush_done <= 1'b1;
                    flushed_frames <= frames_stored - 16'(delivered_last) +
                                      16'(frame_beats != 0);
                end
            end else if (finishing && delivered_last) begin
                finishing <= 1'b0;
                drop_all();
                flush_done <= 1'b1;
                flushed_frames <= flush_count;
            end
        end
    end

    initial begin
        if (DEPTH < 2 || (DEPTH & (DEPTH - 1)) != 0)
            $fatal(1, "peer_frame_commit_buffer DEPTH must be a power of two");
        if (MAX_FRAME_BEATS < 1 || MAX_FRAME_BEATS > DEPTH)
            $fatal(1, "peer_frame_commit_buffer MAX_FRAME_BEATS must be within DEPTH");
        if (KEEP_W != DATA_W / 8)
            $fatal(1, "peer_frame_commit_buffer keep width is invalid");
    end

`ifndef SYNTHESIS
    logic stalled;
    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            stalled <= 1'b0;
        end else begin
            if (stalled) begin
                assert ($stable(m_tdata)) else $error("commit buffer data changed while stalled");
                assert ($stable(m_tlast)) else $error("commit buffer last changed while stalled");
            end
            stalled <= m_tvalid && !m_tready;
            assert (used <= COUNT_W'(DEPTH)) else $error("commit buffer overfilled");
        end
    end
`endif
endmodule
