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

/**
 * Packet mover of the R5 provider: copies packets between the provider's packet
 * memories and processor memory over one AXI4 master.
 *
 * RX push: an arm allows one push. The head receive packet is written to the
 * buffer (its bytes only), then the descriptor body (info, generation, one
 * attribute byte per beat), and, after every write response, the token word at
 * descriptor + 0. The packet is popped when the token write completes. A packet
 * larger than the capacity is described but not copied or popped. An arm during
 * a push is for the next packet.
 *
 * TX pull: the source bytes are read into the transmit slot (zero past the end,
 * keep from the length, one stream ID, last on the final beat), committed, and the
 * completion word is written. A doorbell is accepted while that completion write
 * is still in flight. A short pull reads only the first tx_pull_data_bytes and
 * writes the slot entries past them as zero beats, one per cycle.
 *
 * One job runs at a time and a pending pull starts before a push. A job whose
 * epoch changed drains its bursts without publishing (no token, pop or commit).
 * Record write (READOUT_RECORD != 0): a 32-byte record from the record stream is written to
 * rec_address as one burst, through the same AW, W and B logic. It starts only from idle, after a
 * pending pull and a push. The head record is popped when its B response has been accepted, the
 * event carries the response result. A record is not restarted by a queued doorbell.
 *
 * Addresses are aligned to the bus width; the provider checks the ranges.
 */
module r5_provider_mover #(
    parameter integer DATA_BITS = 128,
    parameter integer BEAT_BITS = 6,
    parameter integer ENTRY_BYTES = 73,
    parameter integer STREAM_ID_BITS = 6,
    parameter integer READOUT_RECORD = 0
) (
    input  logic aclk,
    input  logic aresetn,
    input  logic [31:0] epoch,

    input  logic        rx_arm,
    input  logic [31:0] rx_arm_address,
    input  logic [12:0] rx_arm_capacity,
    input  logic [31:0] rx_arm_descriptor,
    output logic        rx_armed,
    output logic        rx_busy,
    input  logic        rx_ready,
    input  logic [6:0]  rx_head_beats,
    input  logic [12:0] rx_head_bytes,
    input  logic [31:0] rx_head_token,
    input  logic [31:0] rx_head_generation,
    output logic        rx_read_enable,
    output logic [BEAT_BITS-1:0] rx_read_beat,
    input  logic [ENTRY_BYTES*8-1:0] rx_read_data,
    output logic        rx_pop,
    output logic        rx_event,
    output logic [7:0]  rx_event_result,

    input  logic        tx_pull,
    input  logic [31:0] tx_pull_address,
    input  logic [31:0] tx_pull_completion,
    input  logic [12:0] tx_pull_bytes,
    input  logic [12:0] tx_pull_data_bytes,
    input  logic [STREAM_ID_BITS-1:0] tx_pull_id,
    output logic        tx_pending,
    output logic        tx_busy,
    output logic        tx_accept,
    input  logic        tx_space,
    input  logic [31:0] tx_token,
    output logic        tx_write_enable,
    output logic [BEAT_BITS-1:0] tx_write_beat,
    output logic [ENTRY_BYTES-1:0] tx_write_bytes,
    output logic [ENTRY_BYTES*8-1:0] tx_write_data,
    output logic        tx_commit,
    output logic        tx_event,
    output logic [7:0]  tx_event_result,

    input  logic        rec_valid,
    input  logic [31:0] rec_address,
    input  logic [255:0] rec_data,
    output logic        rec_pop,
    output logic        rec_event,
    output logic [7:0]  rec_event_result,

    output logic [31:0]          m_axi_awaddr,
    output logic [7:0]           m_axi_awlen,
    output logic [2:0]           m_axi_awsize,
    output logic [1:0]           m_axi_awburst,
    output logic [3:0]           m_axi_awcache,
    output logic [2:0]           m_axi_awprot,
    output logic                 m_axi_awvalid,
    input  logic                 m_axi_awready,
    output logic [DATA_BITS-1:0] m_axi_wdata,
    output logic [DATA_BITS/8-1:0] m_axi_wstrb,
    output logic                 m_axi_wlast,
    output logic                 m_axi_wvalid,
    input  logic                 m_axi_wready,
    input  logic [1:0]           m_axi_bresp,
    input  logic                 m_axi_bvalid,
    output logic                 m_axi_bready,
    output logic [31:0]          m_axi_araddr,
    output logic [7:0]           m_axi_arlen,
    output logic [2:0]           m_axi_arsize,
    output logic [1:0]           m_axi_arburst,
    output logic [3:0]           m_axi_arcache,
    output logic [2:0]           m_axi_arprot,
    output logic                 m_axi_arvalid,
    input  logic                 m_axi_arready,
    input  logic [DATA_BITS-1:0] m_axi_rdata,
    input  logic [1:0]           m_axi_rresp,
    input  logic                 m_axi_rlast,
    input  logic                 m_axi_rvalid,
    output logic                 m_axi_rready
);
    localparam integer BYTES = DATA_BITS / 8;
    localparam integer LANES = 512 / DATA_BITS;
    localparam integer LANE_BITS = $clog2(LANES);
    localparam integer SIZE = $clog2(BYTES);
    localparam integer ENTRY_BITS = ENTRY_BYTES * 8;
    localparam integer KEEP_LSB = 512;
    localparam integer ID_LSB = 576;
    localparam integer LAST_BIT = ID_LSB + STREAM_ID_BITS;
    localparam integer JOB_BITS = 10;
    localparam integer REC_BITS = 256;
    localparam integer REC_BEATS = REC_BITS / DATA_BITS;
    // Descriptor image: token, info, generation, zero, then one attribute byte per beat.
    localparam integer DESCRIPTOR_BYTES = 80;

    localparam logic [7:0] RESULT_OK = 8'd0;
    localparam logic [7:0] RESULT_ABORTED = 8'd12;
    localparam logic [7:0] RESULT_AXI_SLVERR = 8'd14;
    localparam logic [7:0] RESULT_AXI_DECERR = 8'd15;

    typedef enum logic [3:0] {
        S_IDLE, S_RX_DATA, S_RX_BODY, S_RX_TOKEN, S_TX_READ, S_TX_FILL, S_TX_SETTLE, S_TX_COMMIT,
        S_TX_DONE, S_REC_WRITE
    } state_t;

    state_t state;

    logic        armed;
    logic [31:0] arm_epoch;
    logic [31:0] arm_address;
    logic [12:0] arm_capacity;
    logic [31:0] arm_descriptor;

    logic        pull_pending;
    logic [31:0] pull_epoch;
    logic [31:0] pull_address;
    logic [31:0] pull_completion;
    logic [12:0] pull_bytes;
    logic [12:0] pull_data_bytes;
    logic [STREAM_ID_BITS-1:0] pull_id;

    logic [31:0] job_epoch;
    logic [12:0] job_bytes;
    logic [6:0]  job_beats;
    logic [31:0] job_token;
    logic [31:0] job_generation;
    logic        job_too_large;
    logic [1:0]  job_error;
    logic [6:0]  attribute [0:63];
    logic [31:0] completion_word;
    logic [REC_BITS-1:0] rec_q;

    // Write job: AW and W proceed independently over the same burst split.
    logic [31:0]         aw_address;
    logic [JOB_BITS-1:0] aw_left;
    logic [31:0]         w_address;
    logic [JOB_BITS-1:0] w_left;
    logic [JOB_BITS-1:0] w_burst_left;
    logic [JOB_BITS-1:0] w_index;
    logic [8:0]          b_outstanding;
    logic                write_state;
    logic                write_done;

    // Read job.
    logic [31:0]         ar_address;
    logic [JOB_BITS-1:0] ar_left;
    logic [JOB_BITS-1:0] r_index;
    logic [JOB_BITS-1:0] r_total;
    logic [BEAT_BITS:0]  fill_entry;

    // Receive entries: entry_q holds the entry being sent; a fetched entry waits in
    // the packet memory's output register.
    logic                   entry_valid;
    logic                   entry_fetched;
    logic [ENTRY_BITS-1:0]  entry_q;
    logic [BEAT_BITS:0]     fetch_entry;
    logic [BEAT_BITS:0]     load_entry;

    function automatic logic [JOB_BITS-1:0] burst_beats(
        input logic [31:0] address,
        input logic [JOB_BITS-1:0] left
    );
        logic [12:0] to_boundary;
        logic [12:0] beats;
        begin
            to_boundary = (13'h1000 - {1'b0, address[11:0]}) >> SIZE;
            beats = left < JOB_BITS'(16) ? 13'(left) : 13'd16;
            if (to_boundary < beats) beats = to_boundary;
            burst_beats = JOB_BITS'(beats);
        end
    endfunction

    function automatic logic [JOB_BITS-1:0] beats_for(input logic [12:0] bytes);
        beats_for = JOB_BITS'((14'(bytes) + 14'(BYTES - 1)) >> SIZE);
    endfunction

    function automatic logic [1:0] merge_error(input logic [1:0] error, input logic [1:0] response);
        merge_error = error != 2'b00 ? error : response;
    endfunction

    function automatic logic [7:0] error_result(input logic [1:0] error);
        error_result = error == 2'b00 ? RESULT_OK :
                       (error == 2'b11 ? RESULT_AXI_DECERR : RESULT_AXI_SLVERR);
    endfunction

    logic [DESCRIPTOR_BYTES*8-1:0] descriptor_image;
    logic [JOB_BITS-1:0]           w_burst;
    logic                          w_handshake;
    logic                          aw_handshake;
    logic                          b_handshake;
    logic                          r_handshake;
    logic [LANE_BITS-1:0]          w_lane;
    logic                          entry_advance;
    logic                          entry_consume;
    logic [LANE_BITS-1:0]          r_lane;
    logic [BEAT_BITS-1:0]          r_entry;
    logic [DATA_BITS-1:0]          r_masked;
    logic [6:0]                    tx_beats;
    logic [6:0]                    tx_final_bytes;
    logic                          start_pull;
    logic                          start_push;
    logic                          start_record;

    always_comb begin : descriptor
        integer beat;
        descriptor_image = '0;
        descriptor_image[0 +: 32] = job_token;
        descriptor_image[32 +: 13] = job_bytes;
        descriptor_image[48 +: 7] = job_beats;
        descriptor_image[62] = job_too_large;
        descriptor_image[64 +: 32] = job_generation;
        for (beat = 0; beat < 64; beat = beat + 1)
            descriptor_image[128 + beat*8 +: 8] = {1'b0, attribute[beat]};
    end

    always_comb begin
        rx_armed = armed && arm_epoch == epoch;
        tx_pending = pull_pending && pull_epoch == epoch;
        rx_busy = state == S_RX_DATA || state == S_RX_BODY || state == S_RX_TOKEN;
        tx_busy = state == S_TX_READ || state == S_TX_FILL || state == S_TX_SETTLE ||
                  state == S_TX_COMMIT || state == S_TX_DONE;
        // A doorbell may queue once the running pull has committed.
        tx_accept = !tx_pending && state != S_TX_READ && state != S_TX_FILL &&
                    state != S_TX_SETTLE && state != S_TX_COMMIT;
        start_pull = state == S_IDLE && tx_pending && tx_space;
        start_push = state == S_IDLE && !tx_pending && rx_armed && rx_ready;
        start_record = READOUT_RECORD != 0 && state == S_IDLE && rec_valid && !start_pull && !start_push;

        write_state = state == S_RX_DATA || state == S_RX_BODY || state == S_RX_TOKEN ||
                      state == S_TX_DONE || state == S_REC_WRITE;
        write_done = aw_left == 0 && w_left == 0 && b_outstanding == 0;

        m_axi_awaddr = aw_address;
        m_axi_awlen = 8'(burst_beats(aw_address, aw_left) - 1'b1);
        m_axi_awsize = 3'(SIZE);
        m_axi_awburst = 2'b01;
        m_axi_awcache = 4'b0010;
        m_axi_awprot = 3'b000;
        m_axi_awvalid = write_state && aw_left != 0;
        m_axi_bready = 1'b1;

        w_burst = w_burst_left != 0 ? w_burst_left : burst_beats(w_address, w_left);
        w_lane = LANE_BITS'(w_index);
        m_axi_wlast = w_burst == 1;
        m_axi_wdata = '0;
        m_axi_wstrb = '0;
        m_axi_wvalid = 1'b0;
        case (state)
            S_RX_DATA: begin
                m_axi_wvalid = w_left != 0 && entry_valid;
                m_axi_wdata = entry_q[w_lane*DATA_BITS +: DATA_BITS];
                for (integer j = 0; j < BYTES; j = j + 1)
                    m_axi_wstrb[j] = (14'(w_index) * BYTES + j) < 14'(job_bytes);
            end
            S_REC_WRITE: begin
                m_axi_wvalid = w_left != 0;
                m_axi_wdata = rec_q[w_index*DATA_BITS +: DATA_BITS];
                m_axi_wstrb = '1;
            end
            S_RX_BODY: begin
                m_axi_wvalid = w_left != 0;
                m_axi_wdata = descriptor_image[w_index*DATA_BITS +: DATA_BITS];
                for (integer j = 0; j < BYTES; j = j + 1)
                    m_axi_wstrb[j] = (integer'(w_index) * BYTES + j) >= 4 &&
                                     (integer'(w_index) * BYTES + j) <
                                         16 + (job_too_large ? 0 : integer'(job_beats));
            end
            S_RX_TOKEN: begin
                m_axi_wvalid = w_left != 0;
                m_axi_wdata[31:0] = job_token;
                m_axi_wstrb[3:0] = 4'hf;
            end
            S_TX_DONE: begin
                m_axi_wvalid = w_left != 0;
                m_axi_wdata[31:0] = completion_word;
                m_axi_wstrb[3:0] = 4'hf;
            end
            default: ;
        endcase

        aw_handshake = m_axi_awvalid && m_axi_awready;
        w_handshake = m_axi_wvalid && m_axi_wready;
        b_handshake = m_axi_bvalid && m_axi_bready;

        entry_advance = state == S_RX_DATA && w_handshake &&
                        (w_lane == LANE_BITS'(LANES - 1) || w_left == 1);
        entry_consume = entry_fetched && (!entry_valid || entry_advance);
        rx_read_enable = state == S_RX_DATA && fetch_entry < job_beats &&
                         (!entry_fetched || entry_consume);
        rx_read_beat = BEAT_BITS'(fetch_entry);

        m_axi_araddr = ar_address;
        m_axi_arlen = 8'(burst_beats(ar_address, ar_left) - 1'b1);
        m_axi_arsize = 3'(SIZE);
        m_axi_arburst = 2'b01;
        m_axi_arcache = 4'b0010;
        m_axi_arprot = 3'b000;
        m_axi_arvalid = state == S_TX_READ && ar_left != 0;
        m_axi_rready = state == S_TX_READ;
        r_handshake = m_axi_rvalid && m_axi_rready;

        // Transmit beats land in the slot as they arrive: lane 0 writes the whole entry
        // (other lanes zero, keep, ID, last), later lanes write only their bytes.
        tx_beats = 7'((14'(pull_bytes) + 14'd63) >> 6);
        tx_final_bytes = 7'(pull_bytes - {tx_beats - 7'd1, 6'd0});
        r_lane = LANE_BITS'(r_index);
        r_entry = BEAT_BITS'(r_index >> LANE_BITS);
        for (integer j = 0; j < BYTES; j = j + 1)
            r_masked[j*8 +: 8] = (14'(r_index) * BYTES + j) < 14'(pull_data_bytes) ?
                                 m_axi_rdata[j*8 +: 8] : 8'd0;
        tx_write_enable = state == S_TX_READ && r_handshake;
        tx_write_beat = r_entry;
        tx_write_bytes = '0;
        tx_write_data = '0;
        tx_write_data[r_lane*DATA_BITS +: DATA_BITS] = r_masked;
        if (r_lane == 0) begin
            tx_write_bytes = '1;
            tx_write_data[ID_LSB +: STREAM_ID_BITS] = pull_id;
            tx_write_data[LAST_BIT] = 7'(r_entry) + 1'b1 == tx_beats;
            tx_write_data[KEEP_LSB +: 64] =
                7'(r_entry) + 1'b1 != tx_beats || tx_final_bytes == 7'd64 ? '1 :
                (64'd1 << tx_final_bytes) - 64'd1;
        end else begin
            tx_write_bytes[r_lane*BYTES +: BYTES] = '1;
        end
        // Short pull: the entries past the data are zero beats.
        if (state == S_TX_FILL) begin
            tx_write_enable = 1'b1;
            tx_write_beat = BEAT_BITS'(fill_entry);
            tx_write_bytes = '1;
            tx_write_data = '0;
            tx_write_data[ID_LSB +: STREAM_ID_BITS] = pull_id;
            tx_write_data[LAST_BIT] = 7'(fill_entry) + 1'b1 == tx_beats;
            tx_write_data[KEEP_LSB +: 64] =
                7'(fill_entry) + 1'b1 != tx_beats || tx_final_bytes == 7'd64 ? '1 :
                (64'd1 << tx_final_bytes) - 64'd1;
        end
        tx_commit = state == S_TX_COMMIT && job_error == 2'b00 && job_epoch == epoch;
        // The pop lands with the return to idle, so the next push sees the next head.
        rx_pop = state == S_RX_TOKEN && write_done && job_error == 2'b00 &&
                 job_epoch == epoch && !job_too_large;
        rec_pop = READOUT_RECORD != 0 && state == S_REC_WRITE && write_done;
    end

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            state <= S_IDLE;
            armed <= 1'b0;
            pull_pending <= 1'b0;
            aw_left <= '0;
            w_left <= '0;
            ar_left <= '0;
            b_outstanding <= '0;
            entry_valid <= 1'b0;
            entry_fetched <= 1'b0;
            rx_event <= 1'b0;
            tx_event <= 1'b0;
            rec_event <= 1'b0;
        end else begin
            rx_event <= 1'b0;
            tx_event <= 1'b0;
            rec_event <= 1'b0;

            if (tx_pull) begin
                pull_pending <= 1'b1;
                pull_epoch <= epoch;
                pull_address <= tx_pull_address;
                pull_completion <= tx_pull_completion;
                pull_bytes <= tx_pull_bytes;
                pull_data_bytes <= tx_pull_data_bytes;
                pull_id <= tx_pull_id;
            end
            if (state == S_IDLE && pull_pending && pull_epoch != epoch)
                pull_pending <= 1'b0;

            if (aw_handshake) begin
                aw_address <= aw_address + (32'(burst_beats(aw_address, aw_left)) << SIZE);
                aw_left <= aw_left - burst_beats(aw_address, aw_left);
            end
            if (w_handshake) begin
                w_burst_left <= w_burst - 1'b1;
                w_address <= w_address + BYTES;
                w_left <= w_left - 1'b1;
                w_index <= w_index + 1'b1;
            end
            case ({aw_handshake, b_handshake})
                2'b10: b_outstanding <= b_outstanding + 1'b1;
                2'b01: b_outstanding <= b_outstanding - 1'b1;
                default: ;
            endcase
            if (b_handshake) job_error <= merge_error(job_error, m_axi_bresp);

            if (rx_read_enable) fetch_entry <= fetch_entry + 1'b1;
            if (entry_consume) begin
                entry_q <= rx_read_data;
                attribute[load_entry[5:0]] <=
                    {rx_read_data[LAST_BIT], rx_read_data[ID_LSB +: STREAM_ID_BITS]};
                load_entry <= load_entry + 1'b1;
                entry_valid <= 1'b1;
            end else if (entry_advance) begin
                entry_valid <= 1'b0;
            end
            if (rx_read_enable) entry_fetched <= 1'b1;
            else if (entry_consume) entry_fetched <= 1'b0;

            if (m_axi_arvalid && m_axi_arready) begin
                ar_address <= ar_address + (32'(burst_beats(ar_address, ar_left)) << SIZE);
                ar_left <= ar_left - burst_beats(ar_address, ar_left);
            end
            if (r_handshake) begin
                r_index <= r_index + 1'b1;
                job_error <= merge_error(job_error, m_axi_rresp);
            end

            case (state)
                S_IDLE: begin
                    job_error <= 2'b00;
                    w_index <= '0;
                    w_burst_left <= '0;
                    if (start_pull) begin
                        pull_pending <= 1'b0;
                        job_epoch <= pull_epoch;
                        ar_address <= pull_address;
                        ar_left <= beats_for(pull_data_bytes);
                        r_total <= beats_for(pull_data_bytes);
                        r_index <= '0;
                        state <= S_TX_READ;
                    end else if (start_push) begin
                        armed <= 1'b0;
                        job_epoch <= arm_epoch;
                        job_bytes <= rx_head_bytes;
                        job_beats <= rx_head_beats;
                        job_token <= rx_head_token;
                        job_generation <= rx_head_generation;
                        job_too_large <= rx_head_bytes > arm_capacity;
                        entry_valid <= 1'b0;
                        entry_fetched <= 1'b0;
                        fetch_entry <= '0;
                        load_entry <= '0;
                        if (rx_head_bytes > arm_capacity) begin
                            aw_address <= arm_descriptor;
                            aw_left <= beats_for(13'd16);
                            w_address <= arm_descriptor;
                            w_left <= beats_for(13'd16);
                            state <= S_RX_BODY;
                        end else begin
                            aw_address <= arm_address;
                            aw_left <= beats_for(rx_head_bytes);
                            w_address <= arm_address;
                            w_left <= beats_for(rx_head_bytes);
                            state <= S_RX_DATA;
                        end
                    end else if (start_record) begin
                        rec_q <= rec_data;
                        aw_address <= rec_address;
                        aw_left <= JOB_BITS'(REC_BEATS);
                        w_address <= rec_address;
                        w_left <= JOB_BITS'(REC_BEATS);
                        state <= S_REC_WRITE;
                    end
                end
                S_RX_DATA: if (write_done) begin
                    aw_address <= arm_descriptor;
                    aw_left <= beats_for(13'd16 + 13'(job_beats));
                    w_address <= arm_descriptor;
                    w_left <= beats_for(13'd16 + 13'(job_beats));
                    w_index <= '0;
                    w_burst_left <= '0;
                    state <= S_RX_BODY;
                end
                S_RX_BODY: if (write_done) begin
                    if (job_error != 2'b00 || job_epoch != epoch) begin
                        rx_event <= 1'b1;
                        rx_event_result <= job_error != 2'b00 ? error_result(job_error) :
                                           RESULT_ABORTED;
                        state <= S_IDLE;
                    end else begin
                        aw_address <= arm_descriptor;
                        aw_left <= JOB_BITS'(1);
                        w_address <= arm_descriptor;
                        w_left <= JOB_BITS'(1);
                        w_index <= '0;
                        w_burst_left <= '0;
                        state <= S_RX_TOKEN;
                    end
                end
                S_RX_TOKEN: if (write_done) begin
                    rx_event <= 1'b1;
                    rx_event_result <= job_error != 2'b00 ? error_result(job_error) :
                                       (job_epoch != epoch ? RESULT_ABORTED : RESULT_OK);
                    state <= S_IDLE;
                end
                S_TX_READ: if (ar_left == 0 && r_index == r_total) begin
                    fill_entry <= (BEAT_BITS+1)'((r_total + JOB_BITS'(LANES - 1)) >> LANE_BITS);
                    state <= (r_total + JOB_BITS'(LANES - 1)) >> LANE_BITS < JOB_BITS'(tx_beats) ?
                             S_TX_FILL : S_TX_SETTLE;
                end
                S_TX_FILL: begin
                    fill_entry <= fill_entry + 1'b1;
                    if (7'(fill_entry) + 1'b1 == tx_beats) state <= S_TX_SETTLE;
                end
                // The last slot write is registered by the provider; publish after it lands.
                S_TX_SETTLE: state <= S_TX_COMMIT;
                S_TX_COMMIT: begin
                    tx_event <= 1'b1;
                    tx_event_result <= job_error != 2'b00 ? error_result(job_error) :
                                       (job_epoch != epoch ? RESULT_ABORTED : RESULT_OK);
                    completion_word <= {1'b1, 7'd0, tx_token[15:0], error_result(job_error)};
                    if (job_epoch != epoch) begin
                        state <= S_IDLE;
                    end else begin
                        aw_address <= pull_completion;
                        aw_left <= JOB_BITS'(1);
                        w_address <= pull_completion;
                        w_left <= JOB_BITS'(1);
                        w_index <= '0;
                        w_burst_left <= '0;
                        state <= S_TX_DONE;
                    end
                end
                S_REC_WRITE: if (write_done) begin
                    rec_event <= 1'b1;
                    rec_event_result <= error_result(job_error);
                    state <= S_IDLE;
                end
                S_TX_DONE: if (write_done) state <= S_IDLE;
                default: state <= S_IDLE;
            endcase
            // An arm during a push is for the next packet.
            if (rx_arm) begin
                armed <= 1'b1;
                arm_epoch <= epoch;
                arm_address <= rx_arm_address;
                arm_capacity <= rx_arm_capacity;
                arm_descriptor <= rx_arm_descriptor;
            end
        end
    end

`ifndef SYNTHESIS
    initial begin
        assert(DATA_BITS == 64 || DATA_BITS == 128);
    end
`endif
endmodule
