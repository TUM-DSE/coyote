`timescale 1ns / 1ps

module r5_packet_queue_provider #(
    parameter integer AXIL_ADDR_BITS = 16,
    parameter integer STREAM_DATA_BITS = 512,
    parameter integer STREAM_ID_BITS = 6,
    parameter integer GENERATION_BITS = 32,
    parameter integer QUEUE_DEPTH = 4,
    parameter integer MAX_PACKET_BEATS = 64,
    parameter integer MMIO_ADDR_BITS = 12,
    parameter integer MMIO_DATA_BITS = 64,
    parameter integer MMIO_TIMEOUT_CYCLES = 1024,
    parameter logic [15:0] EXPECTED_FIRMWARE_ABI = 16'd1,
    // Packet mover (r5_provider_mover) into processor memory over m_axi_mover. Its
    // targets must lie inside one of the two windows.
    parameter integer MOVER_ENABLE = 0,
    parameter integer MOVER_DATA_BITS = 128,
    // Short pull: TX_PULL[31:24] is the number of 64-byte beats to read (0: all); the
    // mover sends the beats past them as zeros. Feature bit 5.
    parameter integer MOVER_SHORT_PULL = 0,
    parameter logic [31:0] MOVER_WINDOW0_BASE = 32'hffe0_0000,
    parameter logic [31:0] MOVER_WINDOW0_BYTES = 32'h0004_0000,
    parameter logic [31:0] MOVER_WINDOW1_BASE = 32'hfffc_0000,
    parameter logic [31:0] MOVER_WINDOW1_BYTES = 32'h0004_0000,
    // Host posted request window (r5_request_window) shares the request stream with the DMA
    // path. The parent connects the window ports and sets the feature bit.
    parameter integer REQUEST_WINDOW = 0,
    parameter integer REQUEST_WINDOW_HOST_BITS = 512
) (
    input  logic aclk,
    input  logic aresetn,

    input  logic provider_selected,
    input  logic provider_quiesce,
    input  logic provider_abort,
    input  logic management_recover,
    input  logic [GENERATION_BITS-1:0] active_generation,
    output logic provider_available,
    output logic provider_healthy,
    output logic provider_idle,
    output logic provider_fault,
    output logic [GENERATION_BITS-1:0] endpoint_generation,
    output logic [15:0] firmware_runtime_abi,
    output logic [15:0] firmware_abi_id,
    output logic [255:0] firmware_image_identity,

    input  logic [AXIL_ADDR_BITS-1:0] s_axi_awaddr,
    input  logic [2:0]                s_axi_awprot,
    input  logic                      s_axi_awvalid,
    output logic                      s_axi_awready,
    input  logic [31:0]               s_axi_wdata,
    input  logic [3:0]                s_axi_wstrb,
    input  logic                      s_axi_wvalid,
    output logic                      s_axi_wready,
    output logic [1:0]                s_axi_bresp,
    output logic                      s_axi_bvalid,
    input  logic                      s_axi_bready,
    input  logic [AXIL_ADDR_BITS-1:0] s_axi_araddr,
    input  logic [2:0]                s_axi_arprot,
    input  logic                      s_axi_arvalid,
    output logic                      s_axi_arready,
    output logic [31:0]               s_axi_rdata,
    output logic [1:0]                s_axi_rresp,
    output logic                      s_axi_rvalid,
    input  logic                      s_axi_rready,

    input  logic [STREAM_DATA_BITS-1:0]   s_axis_request_tdata,
    input  logic [STREAM_DATA_BITS/8-1:0] s_axis_request_tkeep,
    input  logic [STREAM_ID_BITS-1:0]     s_axis_request_tid,
    input  logic                          s_axis_request_tlast,
    input  logic                          s_axis_request_tvalid,
    output logic                          s_axis_request_tready,
    input  logic [GENERATION_BITS-1:0]    s_axis_request_generation,

    output logic [STREAM_DATA_BITS-1:0]   m_axis_response_tdata,
    output logic [STREAM_DATA_BITS/8-1:0] m_axis_response_tkeep,
    output logic [STREAM_ID_BITS-1:0]     m_axis_response_tid,
    output logic                          m_axis_response_tlast,
    output logic                          m_axis_response_tvalid,
    input  logic                          m_axis_response_tready,
    output logic [GENERATION_BITS-1:0]    m_axis_response_generation,

    output logic [GENERATION_BITS-1:0] provider_mmio_generation,
    output logic [MMIO_ADDR_BITS-1:0]  provider_mmio_awaddr,
    output logic [2:0]                 provider_mmio_awprot,
    output logic                       provider_mmio_awvalid,
    input  logic                       provider_mmio_awready,
    output logic [MMIO_DATA_BITS-1:0]  provider_mmio_wdata,
    output logic [MMIO_DATA_BITS/8-1:0] provider_mmio_wstrb,
    output logic                       provider_mmio_wvalid,
    input  logic                       provider_mmio_wready,
    input  logic [1:0]                 provider_mmio_bresp,
    input  logic                       provider_mmio_bvalid,
    output logic                       provider_mmio_bready,
    output logic [MMIO_ADDR_BITS-1:0]  provider_mmio_araddr,
    output logic [2:0]                 provider_mmio_arprot,
    output logic                       provider_mmio_arvalid,
    input  logic                       provider_mmio_arready,
    input  logic [MMIO_DATA_BITS-1:0]  provider_mmio_rdata,
    input  logic [1:0]                 provider_mmio_rresp,
    input  logic                       provider_mmio_rvalid,
    output logic                       provider_mmio_rready,

    output logic [31:0]                m_axi_mover_awaddr,
    output logic [7:0]                 m_axi_mover_awlen,
    output logic [2:0]                 m_axi_mover_awsize,
    output logic [1:0]                 m_axi_mover_awburst,
    output logic [3:0]                 m_axi_mover_awcache,
    output logic [2:0]                 m_axi_mover_awprot,
    output logic                       m_axi_mover_awvalid,
    input  logic                       m_axi_mover_awready,
    output logic [MOVER_DATA_BITS-1:0] m_axi_mover_wdata,
    output logic [MOVER_DATA_BITS/8-1:0] m_axi_mover_wstrb,
    output logic                       m_axi_mover_wlast,
    output logic                       m_axi_mover_wvalid,
    input  logic                       m_axi_mover_wready,
    input  logic [1:0]                 m_axi_mover_bresp,
    input  logic                       m_axi_mover_bvalid,
    output logic                       m_axi_mover_bready,
    output logic [31:0]                m_axi_mover_araddr,
    output logic [7:0]                 m_axi_mover_arlen,
    output logic [2:0]                 m_axi_mover_arsize,
    output logic [1:0]                 m_axi_mover_arburst,
    output logic [3:0]                 m_axi_mover_arcache,
    output logic [2:0]                 m_axi_mover_arprot,
    output logic                       m_axi_mover_arvalid,
    input  logic                       m_axi_mover_arready,
    input  logic [MOVER_DATA_BITS-1:0] m_axi_mover_rdata,
    input  logic [1:0]                 m_axi_mover_rresp,
    input  logic                       m_axi_mover_rlast,
    input  logic                       m_axi_mover_rvalid,
    output logic                       m_axi_mover_rready,

    // Host request window (r5_request_window), used only when REQUEST_WINDOW is set.
    // Its packets share the request stream above (see the arbitration below).
    input  logic [31:0]                           request_window_awaddr = '0,
    input  logic                                  request_window_awvalid = 1'b0,
    output logic                                  request_window_awready,
    input  logic [REQUEST_WINDOW_HOST_BITS-1:0]   request_window_wdata = '0,
    input  logic [REQUEST_WINDOW_HOST_BITS/8-1:0] request_window_wstrb = '0,
    input  logic                                  request_window_wvalid = 1'b0,
    output logic                                  request_window_wready,
    output logic [1:0]                            request_window_bresp,
    output logic                                  request_window_bvalid,
    input  logic                                  request_window_bready = 1'b1
);
    // Request stream into the packet queue: the host DMA stream, or the request window.
    logic [511:0] rq_tdata;
    logic [63:0]  rq_tkeep;
    logic [STREAM_ID_BITS-1:0] rq_tid;
    logic         rq_tlast;
    logic         rq_tvalid;
    logic         rq_tready;
    logic         win_start;
    logic         win_start_ok;
    logic         win_sel;
    logic         win_take;
    logic [511:0] win_tdata;
    logic [63:0]  win_tkeep;
    logic [STREAM_ID_BITS-1:0] win_tid;
    logic         win_tlast;
    logic         win_tvalid;
    logic         win_tready;
    logic         rw_clear;
    logic         rw_sticky;
    logic [1:0]   rw_last_resp;
    logic [15:0]  rw_count;
    logic [31:0]  rw_last_doorbell;

    // The window and the DMA stream share the queue input, packet by packet. A window
    // packet streams while win_tvalid (win_sel) and holds the DMA stream. A window start
    // (win_take) waits for an open DMA packet to end, and takes the stream ahead of the
    // next DMA packet, so neither path is starved.
    assign win_sel = REQUEST_WINDOW != 0 && win_tvalid;
    assign win_take = REQUEST_WINDOW != 0 && win_start && win_start_ok;
    assign rq_tdata = win_sel ? win_tdata : s_axis_request_tdata;
    assign rq_tkeep = win_sel ? win_tkeep : s_axis_request_tkeep;
    assign rq_tid = win_sel ? win_tid : s_axis_request_tid;
    assign rq_tlast = win_sel ? win_tlast : s_axis_request_tlast;
    assign rq_tvalid = win_sel ? win_tvalid : (s_axis_request_tvalid && !win_take);
    assign s_axis_request_tready = rq_tready && !win_sel && !win_take;
    assign win_tready = REQUEST_WINDOW != 0 ? rq_tready : 1'b0;

    generate
        if (REQUEST_WINDOW != 0) begin : gen_request_window
            r5_request_window #(
                .MAX_BEATS(16),
                .HOST_DATA_BITS(REQUEST_WINDOW_HOST_BITS),
                .STREAM_ID_BITS(STREAM_ID_BITS)
            ) inst_request_window (
                .aclk(aclk), .aresetn(aresetn),
                .s_axi_awaddr(request_window_awaddr), .s_axi_awvalid(request_window_awvalid),
                .s_axi_awready(request_window_awready), .s_axi_wdata(request_window_wdata),
                .s_axi_wstrb(request_window_wstrb), .s_axi_wvalid(request_window_wvalid),
                .s_axi_wready(request_window_wready), .s_axi_bresp(request_window_bresp),
                .s_axi_bvalid(request_window_bvalid), .s_axi_bready(request_window_bready),
                .start_req(win_start), .start_ok(win_start_ok),
                .m_axis_request_tdata(win_tdata), .m_axis_request_tkeep(win_tkeep),
                .m_axis_request_tid(win_tid), .m_axis_request_tlast(win_tlast),
                .m_axis_request_tvalid(win_tvalid), .m_axis_request_tready(win_tready),
                .error_clear(rw_clear), .error_sticky(rw_sticky),
                .error_last_resp(rw_last_resp), .error_count(rw_count),
                .error_last_doorbell(rw_last_doorbell)
            );
        end else begin : gen_no_request_window
            assign request_window_awready = 1'b0;
            assign request_window_wready = 1'b0;
            assign request_window_bresp = 2'b00;
            assign request_window_bvalid = 1'b0;
            assign win_start = 1'b0;
            assign win_tdata = '0;
            assign win_tkeep = '0;
            assign win_tid = '0;
            assign win_tlast = 1'b0;
            assign win_tvalid = 1'b0;
            assign rw_sticky = 1'b0;
            assign rw_last_resp = 2'b00;
            assign rw_count = '0;
            assign rw_last_doorbell = '0;
        end
    endgenerate


    localparam integer KEEP_BITS = STREAM_DATA_BITS / 8;
    localparam integer DATA_WORDS = STREAM_DATA_BITS / 32;
    localparam integer KEEP_WORDS = (KEEP_BITS + 31) / 32;
    localparam integer SLOT_BITS = QUEUE_DEPTH <= 1 ? 1 : $clog2(QUEUE_DEPTH);
    localparam integer BEAT_BITS = MAX_PACKET_BEATS <= 1 ? 1 : $clog2(MAX_PACKET_BEATS);
    localparam integer COUNT_BITS = $clog2(QUEUE_DEPTH + 1);
    localparam integer PACKET_BEAT_COUNT_BITS = $clog2(MAX_PACKET_BEATS + 1);
    localparam integer TX_ENTRY_KEEP_LSB = STREAM_DATA_BITS;
    localparam integer TX_ENTRY_ID_LSB = TX_ENTRY_KEEP_LSB + KEEP_BITS;
    localparam integer TX_ENTRY_LAST_BIT = TX_ENTRY_ID_LSB + STREAM_ID_BITS;
    localparam integer TX_ENTRY_BITS = TX_ENTRY_LAST_BIT + 1;
    localparam integer TX_MEMORY_DEPTH = QUEUE_DEPTH * MAX_PACKET_BEATS;
    localparam integer PACKET_MEMORY_BYTES = (TX_ENTRY_BITS + 7) / 8;
    localparam integer PACKET_MEMORY_BITS = PACKET_MEMORY_BYTES * 8;
    localparam integer PACKET_MEMORY_ADDR_BITS =
        TX_MEMORY_DEPTH <= 1 ? 1 : $clog2(TX_MEMORY_DEPTH);
    localparam integer MMIO_TIMEOUT_BITS = MMIO_TIMEOUT_CYCLES <= 1 ? 1 : $clog2(MMIO_TIMEOUT_CYCLES + 1);

    localparam logic [31:0] PROTOCOL_MAGIC = 32'h31514c50;
    localparam logic [31:0] PROTOCOL_VERSION = 32'h0001_0000;
    localparam logic [31:0] IDENTITY_COMMIT_MAGIC = 32'h4944454e;

    localparam logic [1:0] AXI_OKAY = 2'b00;
    localparam logic [1:0] AXI_SLVERR = 2'b10;
    localparam logic [1:0] AXI_DECERR = 2'b11;

    localparam logic [7:0] CMD_NONE = 8'd0;
    localparam logic [7:0] CMD_GENERATION = 8'd1;
    localparam logic [7:0] CMD_IDENTITY = 8'd2;
    localparam logic [7:0] CMD_RX_POP = 8'd3;
    localparam logic [7:0] CMD_TX_COMMIT = 8'd4;
    localparam logic [7:0] CMD_TX_CANCEL = 8'd5;
    localparam logic [7:0] CMD_QUIESCE_ACK = 8'd6;
    localparam logic [7:0] CMD_FAULT = 8'd7;
    localparam logic [7:0] CMD_MMIO_SUBMIT = 8'd8;
    localparam logic [7:0] CMD_MMIO_ACK = 8'd9;
    localparam logic [7:0] CMD_TX_STAGE = 8'd10;
    localparam logic [7:0] CMD_MOVER_RX_ARM = 8'd11;
    localparam logic [7:0] CMD_MOVER_TX_PULL = 8'd12;

    localparam logic [7:0] RESULT_OK = 8'd0;
    localparam logic [7:0] RESULT_EMPTY = 8'd1;
    localparam logic [7:0] RESULT_FULL = 8'd2;
    localparam logic [7:0] RESULT_BAD_TOKEN = 8'd3;
    localparam logic [7:0] RESULT_STALE_GENERATION = 8'd4;
    localparam logic [7:0] RESULT_BAD_LENGTH = 8'd5;
    localparam logic [7:0] RESULT_BAD_KEEP = 8'd6;
    localparam logic [7:0] RESULT_BAD_LAST = 8'd7;
    localparam logic [7:0] RESULT_INCOMPLETE = 8'd8;
    localparam logic [7:0] RESULT_QUIESCING = 8'd9;
    localparam logic [7:0] RESULT_NOT_READY = 8'd10;
    localparam logic [7:0] RESULT_BUSY = 8'd11;
    localparam logic [7:0] RESULT_ABORTED = 8'd12;
    localparam logic [7:0] RESULT_TIMEOUT = 8'd13;
    localparam logic [7:0] RESULT_AXI_SLVERR = 8'd14;
    localparam logic [7:0] RESULT_AXI_DECERR = 8'd15;
    localparam logic [7:0] RESULT_BAD_ACCESS = 8'd16;
    localparam logic [7:0] RESULT_FIRMWARE_ID = 8'd17;
    localparam logic [7:0] RESULT_FAULTED = 8'd18;

    localparam logic [15:0] REG_MAGIC = 16'h0000;
    localparam logic [15:0] REG_VERSION = 16'h0004;
    localparam logic [15:0] REG_STREAM_SHAPE = 16'h0008;
    localparam logic [15:0] REG_QUEUE_SHAPE = 16'h000c;
    localparam logic [15:0] REG_STATUS = 16'h0010;
    localparam logic [15:0] REG_ACTIVE_GENERATION = 16'h0014;
    localparam logic [15:0] REG_ENDPOINT_GENERATION = 16'h0018;
    localparam logic [15:0] REG_COMMAND_GENERATION = 16'h001c;
    localparam logic [15:0] REG_LAST_COMMAND = 16'h0020;
    localparam logic [15:0] REG_LAST_TOKEN = 16'h0024;
    localparam logic [15:0] REG_FAULT = 16'h0028;
    localparam logic [15:0] REG_FAULT_DETAIL = 16'h002c;
    localparam logic [15:0] REG_QUIESCE_ACK = 16'h0030;
    localparam logic [15:0] REG_FIRMWARE_STATE = 16'h0034;
    localparam logic [15:0] REG_PROTOCOL_ERRORS = 16'h003c;
    localparam logic [15:0] REG_RUNTIME_ABI = 16'h0040;
    localparam logic [15:0] REG_FIRMWARE_ABI = 16'h0044;
    localparam logic [15:0] REG_IDENTITY_BASE = 16'h0048;
    localparam logic [15:0] REG_IDENTITY_COMMIT = 16'h0068;
    localparam logic [15:0] REG_IDENTITY_STATE = 16'h006c;

    localparam logic [15:0] REG_RX_STATUS = 16'h0100;
    localparam logic [15:0] REG_RX_TOKEN = 16'h0104;
    localparam logic [15:0] REG_RX_GENERATION = 16'h0108;
    localparam logic [15:0] REG_RX_BEATS = 16'h010c;
    localparam logic [15:0] REG_RX_BYTES = 16'h0110;
    localparam logic [15:0] REG_RX_POP = 16'h0114;
    localparam logic [15:0] REG_RX_DROPPED = 16'h0118;
    localparam logic [15:0] REG_RX_MALFORMED = 16'h011c;
    localparam logic [15:0] REG_RX_NONZERO_BEATS_LO = 16'h0120;
    localparam logic [15:0] REG_RX_NONZERO_BEATS_HI = 16'h0124;

    localparam logic [15:0] REG_TX_STATUS = 16'h0140;
    localparam logic [15:0] REG_TX_TOKEN = 16'h0144;
    localparam logic [15:0] REG_TX_BEATS = 16'h0148;
    localparam logic [15:0] REG_TX_COMMIT = 16'h014c;
    localparam logic [15:0] REG_TX_CANCEL = 16'h0150;
    localparam logic [15:0] REG_TX_REJECTED = 16'h0154;
    localparam logic [15:0] REG_PROVIDER_FEATURES = 16'h0158;
    localparam logic [15:0] REG_TX_DEFAULTS = 16'h015c;
    // Bit 8 enables stage defaults; bits [STREAM_ID_BITS-1:0] carry the default stream ID.
    localparam logic [31:0] TX_DEFAULTS_WRITE_MASK =
        32'h0000_0100 | ((32'd1 << STREAM_ID_BITS) - 32'd1);

    localparam logic [15:0] REG_MMIO_STATUS = 16'h0180;
    localparam logic [15:0] REG_MMIO_TOKEN = 16'h0184;
    localparam logic [15:0] REG_MMIO_ADDRESS = 16'h0188;
    localparam logic [15:0] REG_MMIO_WRITE_LO = 16'h018c;
    localparam logic [15:0] REG_MMIO_WRITE_HI = 16'h0190;
    localparam logic [15:0] REG_MMIO_OPERATION = 16'h0194;
    localparam logic [15:0] REG_MMIO_SUBMIT = 16'h0198;
    localparam logic [15:0] REG_MMIO_COMPLETION = 16'h019c;
    localparam logic [15:0] REG_MMIO_READ_LO = 16'h01a0;
    localparam logic [15:0] REG_MMIO_READ_HI = 16'h01a4;
    localparam logic [15:0] REG_MMIO_RESULT = 16'h01a8;
    localparam logic [15:0] REG_MMIO_ACK = 16'h01ac;

    localparam logic [15:0] REG_MOVER_RX_ADDRESS = 16'h01c0;
    localparam logic [15:0] REG_MOVER_RX_CAPACITY = 16'h01c4;
    localparam logic [15:0] REG_MOVER_RX_DESCRIPTOR = 16'h01c8;
    localparam logic [15:0] REG_MOVER_RX_ARM = 16'h01cc;
    localparam logic [15:0] REG_MOVER_TX_ADDRESS = 16'h01d0;
    localparam logic [15:0] REG_MOVER_TX_COMPLETION = 16'h01d4;
    localparam logic [15:0] REG_MOVER_TX_PULL = 16'h01d8;
    localparam logic [15:0] REG_MOVER_STATUS = 16'h01dc;
    // Request window error state: a write to REG_REQUEST_WINDOW_ERROR clears it.
    localparam logic [15:0] REG_REQUEST_WINDOW_ERROR = 16'h01e0;
    localparam logic [15:0] REG_REQUEST_WINDOW_COUNT = 16'h01e4;
    localparam logic [15:0] REG_REQUEST_WINDOW_DOORBELL = 16'h01e8;
    // Descriptor: token, info, generation, zero, then one attribute byte per beat.
    localparam logic [31:0] MOVER_DESCRIPTOR_BYTES = 32'd80;
    localparam logic [31:0] MOVER_COMPLETION_BYTES = 32'd16;
    localparam logic [31:0] MOVER_TX_PULL_WRITE_MASK =
        32'h0000_1fff | (((32'd1 << STREAM_ID_BITS) - 32'd1) << 16) |
        (MOVER_SHORT_PULL != 0 ? 32'hff00_0000 : 32'h0);

    localparam logic [15:0] RX_DATA_BASE = 16'h1000;
    localparam logic [15:0] RX_KEEP_BASE = 16'h2000;
    localparam logic [15:0] RX_ATTR_BASE = 16'h2200;
    localparam logic [15:0] TX_DATA_BASE = 16'h3000;
    localparam logic [15:0] TX_KEEP_BASE = 16'h4000;
    localparam logic [15:0] TX_ATTR_BASE = 16'h4200;

    // Register the complete receive-memory command after packet validity has
    // been classified. This keeps the 64-bit final-keep carry chain and stream
    // handshake qualification off the byte-memory BRAM pins while sustaining
    // one accepted beat per cycle.
    logic rx_memory_write_enable;
    logic [PACKET_MEMORY_ADDR_BITS-1:0] rx_memory_write_address;
    logic [PACKET_MEMORY_BYTES-1:0] rx_memory_write_bytes;
    logic [PACKET_MEMORY_BITS-1:0] rx_memory_write_data;
    logic rx_memory_write_enable_next;
    logic [PACKET_MEMORY_ADDR_BITS-1:0] rx_memory_write_address_next;
    logic [PACKET_MEMORY_BYTES-1:0] rx_memory_write_bytes_next;
    logic [PACKET_MEMORY_BITS-1:0] rx_memory_write_data_next;
    logic rx_memory_read_enable;
    logic [PACKET_MEMORY_ADDR_BITS-1:0] rx_memory_read_address;
    logic [PACKET_MEMORY_BITS-1:0] rx_memory_read_data;
    logic rx_memory_read_issued;
    // Receive descriptors are a shallow control FIFO. Keep every field in
    // flip-flops so completion arithmetic cannot be retimed into LUTRAM data
    // pins. The packet payload remains in block RAM below.
    (* ram_style = "registers" *)
    logic [GENERATION_BITS-1:0] rx_generation [0:QUEUE_DEPTH-1];
    (* ram_style = "registers" *)
    logic [31:0] rx_token [0:QUEUE_DEPTH-1];
    (* ram_style = "registers" *)
    logic [PACKET_BEAT_COUNT_BITS-1:0] rx_beats [0:QUEUE_DEPTH-1];
    (* ram_style = "registers" *)
    logic [12:0] rx_bytes [0:QUEUE_DEPTH-1];
    // Per-beat occupancy of the receive packet memory, indexed like that memory.
    // A beat is marked when any of its data bits is nonzero.
    (* ram_style = "registers" *)
    logic rx_beat_nonzero [0:TX_MEMORY_DEPTH-1];

    // Register the complete byte-memory command before it reaches BRAM pins.
    // AXI-Lite serializes staging writes through their response, so this extra
    // storage cycle does not reduce accepted command throughput.
    logic tx_memory_write_enable;
    logic [PACKET_MEMORY_ADDR_BITS-1:0] tx_memory_write_address;
    logic [PACKET_MEMORY_BYTES-1:0] tx_memory_write_bytes;
    logic [PACKET_MEMORY_BITS-1:0] tx_memory_write_data;
    logic tx_memory_read_enable;
    logic [PACKET_MEMORY_ADDR_BITS-1:0] tx_memory_read_address;
    logic [PACKET_MEMORY_BITS-1:0] tx_memory_read_data;
    logic tx_memory_read_pending;

    r5_packet_byte_memory #(
        .DATA_BYTES(PACKET_MEMORY_BYTES),
        .ADDR_BITS(PACKET_MEMORY_ADDR_BITS)
    ) inst_rx_packet_memory (
        .clk(aclk),
        .write_enable(rx_memory_write_enable),
        .write_address(rx_memory_write_address),
        .write_bytes(rx_memory_write_bytes),
        .write_data(rx_memory_write_data),
        .read_enable(rx_memory_read_enable),
        .read_address(rx_memory_read_address),
        .read_data(rx_memory_read_data)
    );

    r5_packet_byte_memory #(
        .DATA_BYTES(PACKET_MEMORY_BYTES),
        .ADDR_BITS(PACKET_MEMORY_ADDR_BITS)
    ) inst_tx_packet_memory (
        .clk(aclk),
        .write_enable(tx_memory_write_enable),
        .write_address(tx_memory_write_address),
        .write_bytes(tx_memory_write_bytes),
        .write_data(tx_memory_write_data),
        .read_enable(tx_memory_read_enable),
        .read_address(tx_memory_read_address),
        .read_data(tx_memory_read_data)
    );
    logic [GENERATION_BITS-1:0] tx_generation [0:QUEUE_DEPTH-1];

    logic [DATA_WORDS-1:0] tx_data_written [0:MAX_PACKET_BEATS-1];
    logic [KEEP_WORDS-1:0] tx_keep_written [0:MAX_PACKET_BEATS-1];
    logic tx_attr_written [0:MAX_PACKET_BEATS-1];
    logic [KEEP_BITS-1:0] tx_stage_keep [0:MAX_PACKET_BEATS-1];
    logic tx_stage_last [0:MAX_PACKET_BEATS-1];
    // Cleared as one compact mask between stages; stale per-beat payload metadata
    // is initialized only when firmware first touches that beat.
    logic [MAX_PACKET_BEATS-1:0] tx_metadata_current;
    logic [MAX_PACKET_BEATS-1:0] tx_intermediate_valid;
    logic [MAX_PACKET_BEATS-1:0] tx_final_valid;

    logic [SLOT_BITS-1:0] rx_head;
    logic [SLOT_BITS-1:0] rx_tail;
    logic [COUNT_BITS-1:0] rx_count;
    logic [SLOT_BITS-1:0] tx_head;
    logic [SLOT_BITS-1:0] tx_tail;
    logic [COUNT_BITS-1:0] tx_count;
    logic [BEAT_BITS-1:0] tx_output_beat;
    logic tx_output_valid;
    logic [TX_ENTRY_BITS-1:0] tx_output_entry;
    logic [GENERATION_BITS-1:0] tx_output_generation;
    logic [PACKET_BEAT_COUNT_BITS-1:0] tx_stage_beats;
    logic tx_stage_dirty;
    // A defaults stage fills unwritten lanes, keep words and attributes at commit.
    logic tx_stage_defaults;
    logic [STREAM_ID_BITS-1:0] tx_stage_default_id;
    logic fill_beat_valid;
    logic [7:0] fill_beat_result;
    logic [PACKET_MEMORY_BYTES-1:0] fill_write_bytes;
    logic [PACKET_MEMORY_BITS-1:0] fill_write_data;

    logic rx_packet_open;
    logic [BEAT_BITS-1:0] rx_input_beat;
    logic [31:0] next_rx_token;
    logic [31:0] tx_stage_token;

    // A window doorbell may start a packet only when no DMA packet is open.
    assign win_start_ok = !rx_packet_open;

    logic identity_valid;
    logic [15:0] runtime_abi;
    logic [15:0] firmware_abi;
    logic [31:0] firmware_identity [0:7];
    logic firmware_identity_nonzero;
    logic firmware_idle;
    logic quiesce_acknowledged;
    logic abort_seen;
    logic [31:0] command_generation;
    logic [31:0] fault_code;
    logic [31:0] fault_detail;
    logic [31:0] protocol_errors;
    logic [31:0] rx_dropped;
    logic [31:0] rx_malformed;
    logic [31:0] tx_rejected;
    logic tx_rejection_event;
    logic [15:0] command_serial;
    logic [7:0] last_command_opcode;
    logic [7:0] last_command_result;
    logic [31:0] last_command_token;
    logic [31:0] transport_epoch;
    logic provider_selected_d;
    logic [GENERATION_BITS-1:0] active_generation_d;
    logic abort_latched;

    logic aw_held;
    logic [AXIL_ADDR_BITS-1:0] held_awaddr;
    logic [2:0] held_awprot;
    logic [31:0] held_aw_epoch;
    logic w_held;
    logic [31:0] held_wdata;
    logic [3:0] held_wstrb;
    logic [31:0] held_w_epoch;
    logic read_pending;
    logic [AXIL_ADDR_BITS-1:0] held_araddr;
    logic [2:0] held_arprot;
    logic [31:0] held_ar_epoch;

    logic [MMIO_ADDR_BITS-1:0] mmio_address;
    logic [MMIO_DATA_BITS-1:0] mmio_write_data;
    logic [7:0] mmio_write_strobe;
    logic mmio_operation_write;
    logic [31:0] mmio_token;
    logic [31:0] mmio_completion_token;
    logic [MMIO_DATA_BITS-1:0] mmio_read_data_reg;
    logic [7:0] mmio_result;
    logic mmio_busy;
    logic mmio_done;
    logic mmio_aw_sent;
    logic mmio_w_sent;
    logic mmio_ar_sent;
    logic [MMIO_TIMEOUT_BITS-1:0] mmio_timeout_count;

    logic [31:0] mover_rx_address;
    logic [31:0] mover_rx_capacity;
    logic [31:0] mover_rx_descriptor;
    logic [31:0] mover_tx_address;
    logic [31:0] mover_tx_completion;
    logic [7:0] mover_rx_result;
    logic [7:0] mover_tx_result;
    logic mover_rx_arm_success;
    logic mover_tx_pull_success;
    logic mover_rx_armed;
    logic mover_rx_busy;
    logic mover_rx_read_enable;
    logic [BEAT_BITS-1:0] mover_rx_read_beat;
    logic mover_rx_pop;
    logic mover_rx_event;
    logic [7:0] mover_rx_event_result;
    logic mover_tx_pending;
    logic mover_tx_busy;
    logic mover_tx_accept;
    logic mover_tx_write_enable;
    logic [BEAT_BITS-1:0] mover_tx_write_beat;
    logic [PACKET_MEMORY_BYTES-1:0] mover_tx_write_bytes;
    logic [PACKET_MEMORY_BITS-1:0] mover_tx_write_data;
    logic mover_tx_commit;
    logic mover_tx_event;
    logic [7:0] mover_tx_event_result;
    logic mover_tx_owned;

    logic write_execute;
    logic write_epoch_valid;
    logic [15:0] write_address;
    logic [7:0] write_opcode;
    logic [7:0] write_result;
    logic [1:0] write_bus_response;
    logic write_known;
    logic tx_stage_write_success;
    logic rx_pop_success;
    logic tx_commit_success;
    logic tx_commit_validation_active;
    logic [PACKET_BEAT_COUNT_BITS-1:0] tx_commit_validation_beat;
    logic tx_commit_apply;
    // Packet completion crosses two protected register stages before it can
    // write descriptor storage. This boundary is intentionally stronger than
    // an ordinary pipeline: synthesis retiming across the former single
    // register recreated the final-keep carry cone at the descriptor input.
    (* keep = "true", dont_touch = "true" *) logic rx_completion_capture_valid;
    (* keep = "true", dont_touch = "true" *)
    logic [PACKET_BEAT_COUNT_BITS-1:0] rx_completion_capture_beats;
    (* keep = "true", dont_touch = "true" *)
    logic [PACKET_BEAT_COUNT_BITS-1:0] rx_completion_capture_prior_beats;
    (* keep = "true", dont_touch = "true" *)
    logic [6:0] rx_completion_capture_final_bytes;
    (* keep = "true", dont_touch = "true" *)
    logic [GENERATION_BITS-1:0] rx_completion_capture_generation;
    (* keep = "true", dont_touch = "true" *)
    logic [31:0] rx_completion_capture_token;

    (* keep = "true", dont_touch = "true" *) logic rx_completion_valid;
    (* keep = "true", dont_touch = "true" *)
    logic [PACKET_BEAT_COUNT_BITS-1:0] rx_completion_beats;
    (* keep = "true", dont_touch = "true" *) logic [12:0] rx_completion_bytes;
    (* keep = "true", dont_touch = "true" *)
    logic [GENERATION_BITS-1:0] rx_completion_generation;
    (* keep = "true", dont_touch = "true" *) logic [31:0] rx_completion_token;
    logic tx_cancel_success;
    logic identity_publish_success;
    logic generation_ack_success;
    logic quiesce_ack_success;
    logic mmio_submit_success;
    logic mmio_ack_success;

    logic rx_handshake;
    logic rx_keep_valid;
    logic rx_generation_valid;
    logic rx_malformed_event;
    logic rx_push_event;
    logic tx_pop_event;
    logic mmio_timeout_event;

    function automatic logic final_keep_valid(input logic [KEEP_BITS-1:0] keep);
        logic [KEEP_BITS-1:0] invalid_zero_to_one_transitions;
        begin
            // A final keep mask is a nonempty run of ones from lane zero.
            // Check for a one above any zero with a reduction tree instead of
            // putting a KEEP_BITS-wide increment carry chain in packet accept.
            invalid_zero_to_one_transitions = (~keep) & (keep >> 1);
            final_keep_valid = keep[0] && !(|invalid_zero_to_one_transitions);
        end
    endfunction

    function automatic logic [3:0] keep_octet_byte_count(
        input logic [7:0] keep
    );
        begin
            // Only contiguous low-lane masks reach this encoder. Explicit
            // octet decoding has bounded depth and avoids a 64-input popcount.
            case (keep)
                8'h00: keep_octet_byte_count = 4'd0;
                8'h01: keep_octet_byte_count = 4'd1;
                8'h03: keep_octet_byte_count = 4'd2;
                8'h07: keep_octet_byte_count = 4'd3;
                8'h0f: keep_octet_byte_count = 4'd4;
                8'h1f: keep_octet_byte_count = 4'd5;
                8'h3f: keep_octet_byte_count = 4'd6;
                8'h7f: keep_octet_byte_count = 4'd7;
                8'hff: keep_octet_byte_count = 4'd8;
                default: keep_octet_byte_count = 4'd0;
            endcase
        end
    endfunction

    function automatic logic [6:0] final_keep_byte_count(
        input logic [KEEP_BITS-1:0] keep
    );
        logic [5:0] lower_half;
        logic [5:0] upper_half;
        begin
            lower_half =
                (6'(keep_octet_byte_count(keep[7:0])) +
                 6'(keep_octet_byte_count(keep[15:8]))) +
                (6'(keep_octet_byte_count(keep[23:16])) +
                 6'(keep_octet_byte_count(keep[31:24])));
            upper_half =
                (6'(keep_octet_byte_count(keep[39:32])) +
                 6'(keep_octet_byte_count(keep[47:40]))) +
                (6'(keep_octet_byte_count(keep[55:48])) +
                 6'(keep_octet_byte_count(keep[63:56])));
            final_keep_byte_count = 7'(lower_half) + 7'(upper_half);
        end
    endfunction

    function automatic [SLOT_BITS-1:0] next_slot(input logic [SLOT_BITS-1:0] slot);
        begin
            if (slot == QUEUE_DEPTH - 1) begin
                next_slot = '0;
            end else begin
                next_slot = slot + 1'b1;
            end
        end
    endfunction

    function automatic integer tx_memory_index(
        input logic [SLOT_BITS-1:0] slot,
        input integer beat
    );
        tx_memory_index = slot * MAX_PACKET_BEATS + beat;
    endfunction

    function automatic logic staged_intermediate_valid(
        input logic [DATA_WORDS-1:0] data_written,
        input logic [KEEP_WORDS-1:0] keep_written,
        input logic attr_written,
        input logic [KEEP_BITS-1:0] keep,
        input logic last
    );
        staged_intermediate_valid = (&data_written) && (&keep_written) &&
                                    attr_written &&
                                    keep == {KEEP_BITS{1'b1}} && !last;
    endfunction

    function automatic logic staged_final_valid(
        input logic [DATA_WORDS-1:0] data_written,
        input logic [KEEP_WORDS-1:0] keep_written,
        input logic attr_written,
        input logic [KEEP_BITS-1:0] keep,
        input logic last
    );
        staged_final_valid = (&data_written) && (&keep_written) &&
                             attr_written && final_keep_valid(keep) && last;
    endfunction

    function automatic [KEEP_BITS-1:0] keep_with_word(
        input logic [KEEP_BITS-1:0] keep,
        input integer word_index,
        input logic [31:0] word
    );
        begin
            keep_with_word = keep;
            keep_with_word[word_index*32 +: 32] = word;
        end
    endfunction

    function automatic logic generation_ready;
        begin
            generation_ready = provider_selected && identity_valid && fault_code == 0 &&
                               !provider_abort && !abort_seen && active_generation != '0 &&
                               command_generation == active_generation;
        end
    endfunction

    function automatic [31:0] saturating_increment(input logic [31:0] value);
        begin
            saturating_increment = (&value) ? value : value + 1'b1;
        end
    endfunction

    // A mover range is bus-aligned and inside one window.
    function automatic logic mover_range(input logic [31:0] address, input logic [31:0] bytes);
        logic [32:0] range_end;
        begin
            range_end = {1'b0, address} + {1'b0, bytes};
            mover_range = address[$clog2(MOVER_DATA_BITS/8)-1:0] == 0 &&
                ((address >= MOVER_WINDOW0_BASE &&
                  range_end <= {1'b0, MOVER_WINDOW0_BASE} + {1'b0, MOVER_WINDOW0_BYTES}) ||
                 (address >= MOVER_WINDOW1_BASE &&
                  range_end <= {1'b0, MOVER_WINDOW1_BASE} + {1'b0, MOVER_WINDOW1_BYTES}));
        end
    endfunction

    function automatic logic rx_memory_address(input logic [15:0] address);
        rx_memory_address =
            (address >= RX_DATA_BASE && address < RX_DATA_BASE + 16'h1000) ||
            (address >= RX_KEEP_BASE && address < RX_KEEP_BASE + 16'h0200) ||
            (address >= RX_ATTR_BASE && address < RX_ATTR_BASE + 16'h0100);
    endfunction

    function automatic integer rx_memory_beat(input logic [15:0] address);
        integer word_index;
        begin
            if (address >= RX_DATA_BASE && address < RX_DATA_BASE + 16'h1000) begin
                word_index = (address - RX_DATA_BASE) >> 2;
                rx_memory_beat = word_index / DATA_WORDS;
            end else if (address >= RX_KEEP_BASE &&
                         address < RX_KEEP_BASE + 16'h0200) begin
                word_index = (address - RX_KEEP_BASE) >> 2;
                rx_memory_beat = word_index / KEEP_WORDS;
            end else begin
                rx_memory_beat = (address - RX_ATTR_BASE) >> 2;
            end
        end
    endfunction

    function automatic [31:0] rx_memory_value(
        input logic [PACKET_MEMORY_BITS-1:0] entry,
        input logic [15:0] address
    );
        integer word_index;
        integer lane_index;
        begin
            rx_memory_value = '0;
            if (address >= RX_DATA_BASE && address < RX_DATA_BASE + 16'h1000) begin
                word_index = (address - RX_DATA_BASE) >> 2;
                lane_index = word_index % DATA_WORDS;
                rx_memory_value = entry[lane_index*32 +: 32];
            end else if (address >= RX_KEEP_BASE &&
                         address < RX_KEEP_BASE + 16'h0200) begin
                word_index = (address - RX_KEEP_BASE) >> 2;
                lane_index = word_index % KEEP_WORDS;
                rx_memory_value =
                    entry[TX_ENTRY_KEEP_LSB + lane_index*32 +: 32];
            end else begin
                rx_memory_value[STREAM_ID_BITS-1:0] =
                    entry[TX_ENTRY_ID_LSB +: STREAM_ID_BITS];
                rx_memory_value[6] = entry[TX_ENTRY_LAST_BIT];
            end
        end
    endfunction

    always_comb begin
        s_axi_awready = !aw_held && !s_axi_bvalid &&
                        !tx_commit_validation_active;
        s_axi_wready = !w_held && !s_axi_bvalid &&
                       !tx_commit_validation_active;
        s_axi_arready = !read_pending && !s_axi_rvalid;
        write_execute = aw_held && w_held && !s_axi_bvalid;
        write_epoch_valid = held_aw_epoch == held_w_epoch && held_aw_epoch == transport_epoch;
        write_address = held_awaddr[15:0];

        write_opcode = CMD_NONE;
        write_result = RESULT_OK;
        write_bus_response = AXI_OKAY;
        write_known = 1'b1;
        tx_stage_write_success = 1'b0;
        rx_pop_success = 1'b0;
        tx_commit_success = 1'b0;
        tx_cancel_success = 1'b0;
        identity_publish_success = 1'b0;
        generation_ack_success = 1'b0;
        quiesce_ack_success = 1'b0;
        mmio_submit_success = 1'b0;
        mmio_ack_success = 1'b0;
        mover_rx_arm_success = 1'b0;
        rw_clear = 1'b0;
        mover_tx_pull_success = 1'b0;

        // Held address/data belong to independent AXI channels. Decode side
        // effects only when both halves of a new write are ready to execute.
        if (!write_execute) begin
            write_known = 1'b0;
        end else if (!write_epoch_valid) begin
            write_bus_response = AXI_SLVERR;
            write_result = RESULT_ABORTED;
        end else if (held_wstrb != 4'hf) begin
            write_bus_response = AXI_SLVERR;
            write_result = RESULT_BAD_ACCESS;
        end else if (MOVER_ENABLE == 0 && write_address >= REG_MOVER_RX_ADDRESS &&
                     write_address <= REG_MOVER_STATUS) begin
            write_known = 1'b0;
            write_bus_response = AXI_DECERR;
            write_result = RESULT_BAD_ACCESS;
        end else if (write_address >= TX_DATA_BASE && write_address < TX_DATA_BASE + 16'h1000) begin
            write_opcode = CMD_TX_STAGE;
            if (!generation_ready() || quiesce_acknowledged) begin
                write_result = provider_fault ? RESULT_FAULTED :
                               (quiesce_acknowledged ? RESULT_QUIESCING : RESULT_STALE_GENERATION);
            end else if (mover_tx_owned) begin
                write_result = RESULT_BUSY;
            end else if (tx_count == QUEUE_DEPTH) begin
                write_result = RESULT_FULL;
            end else begin
                tx_stage_write_success = 1'b1;
            end
        end else if (write_address >= TX_KEEP_BASE && write_address < TX_KEEP_BASE + 16'h0200) begin
            write_opcode = CMD_TX_STAGE;
            if (!generation_ready() || quiesce_acknowledged) begin
                write_result = provider_fault ? RESULT_FAULTED :
                               (quiesce_acknowledged ? RESULT_QUIESCING : RESULT_STALE_GENERATION);
            end else if (mover_tx_owned) begin
                write_result = RESULT_BUSY;
            end else if (tx_count == QUEUE_DEPTH) begin
                write_result = RESULT_FULL;
            end else begin
                tx_stage_write_success = 1'b1;
            end
        end else if (write_address >= TX_ATTR_BASE && write_address < TX_ATTR_BASE + 16'h0100) begin
            write_opcode = CMD_TX_STAGE;
            if (!generation_ready() || quiesce_acknowledged) begin
                write_result = provider_fault ? RESULT_FAULTED :
                               (quiesce_acknowledged ? RESULT_QUIESCING : RESULT_STALE_GENERATION);
            end else if (mover_tx_owned) begin
                write_result = RESULT_BUSY;
            end else if (tx_count == QUEUE_DEPTH) begin
                write_result = RESULT_FULL;
            end else begin
                tx_stage_write_success = 1'b1;
            end
        end else begin
            case (write_address)
                REG_COMMAND_GENERATION: begin
                    write_opcode = CMD_GENERATION;
                    if (!provider_selected || !provider_available || provider_fault ||
                        provider_abort || held_wdata == 0 || held_wdata != active_generation) begin
                        write_result = RESULT_STALE_GENERATION;
                    end else begin
                        generation_ack_success = 1'b1;
                    end
                end
                REG_RUNTIME_ABI, REG_FIRMWARE_ABI,
                REG_IDENTITY_BASE, REG_IDENTITY_BASE + 4, REG_IDENTITY_BASE + 8,
                REG_IDENTITY_BASE + 12, REG_IDENTITY_BASE + 16, REG_IDENTITY_BASE + 20,
                REG_IDENTITY_BASE + 24, REG_IDENTITY_BASE + 28: begin
                    // Identity may be refreshed while unselected. A successful
                    // commit advances endpoint_generation; bind validates the
                    // newly published generation before selecting this provider.
                    if (provider_selected) begin
                        write_result = RESULT_NOT_READY;
                    end
                end
                REG_IDENTITY_COMMIT: begin
                    write_opcode = CMD_IDENTITY;
                    if (held_wdata != IDENTITY_COMMIT_MAGIC || provider_selected ||
                        rx_count != 0 || tx_count != 0 || tx_stage_dirty || mmio_busy ||
                        runtime_abi == 0 || firmware_abi != EXPECTED_FIRMWARE_ABI ||
                        !firmware_identity_nonzero || (&endpoint_generation)) begin
                        write_result = RESULT_FIRMWARE_ID;
                    end else begin
                        identity_publish_success = 1'b1;
                    end
                end
                REG_RX_POP: begin
                    write_opcode = CMD_RX_POP;
                    if (!generation_ready()) begin
                        write_result = RESULT_STALE_GENERATION;
                    end else if (mover_rx_armed || mover_rx_busy) begin
                        write_result = RESULT_BUSY;
                    end else if (rx_count == 0) begin
                        write_result = RESULT_EMPTY;
                    end else if (held_wdata != rx_token[rx_head]) begin
                        write_result = RESULT_BAD_TOKEN;
                    end else begin
                        rx_pop_success = 1'b1;
                    end
                end
                REG_TX_BEATS: begin
                    write_opcode = CMD_TX_STAGE;
                    if (!generation_ready() || quiesce_acknowledged) begin
                        write_result = quiesce_acknowledged ? RESULT_QUIESCING : RESULT_STALE_GENERATION;
                    end else if (mover_tx_owned) begin
                        write_result = RESULT_BUSY;
                    end else if (tx_count == QUEUE_DEPTH) begin
                        write_result = RESULT_FULL;
                    end else if (held_wdata == 0 || held_wdata > MAX_PACKET_BEATS) begin
                        write_result = RESULT_BAD_LENGTH;
                    end
                end
                REG_TX_COMMIT: begin
                    write_opcode = CMD_TX_COMMIT;
                    if (!generation_ready()) begin
                        write_result = RESULT_STALE_GENERATION;
                    end else if (quiesce_acknowledged) begin
                        write_result = RESULT_QUIESCING;
                    end else if (held_wdata != tx_stage_token) begin
                        write_result = RESULT_BAD_TOKEN;
                    end else if (mover_tx_owned) begin
                        write_result = RESULT_BUSY;
                    end else if (tx_count == QUEUE_DEPTH) begin
                        write_result = RESULT_FULL;
                    end else begin
                        tx_commit_success = 1'b1;
                    end
                end
                REG_TX_DEFAULTS: begin
                    write_opcode = CMD_TX_STAGE;
                    if (!generation_ready() || quiesce_acknowledged) begin
                        write_result = quiesce_acknowledged ? RESULT_QUIESCING : RESULT_STALE_GENERATION;
                    end else if (mover_tx_owned) begin
                        write_result = RESULT_BUSY;
                    end else if (tx_count == QUEUE_DEPTH) begin
                        write_result = RESULT_FULL;
                    end else if ((held_wdata & ~TX_DEFAULTS_WRITE_MASK) != 0) begin
                        write_result = RESULT_BAD_ACCESS;
                    end
                end
                REG_TX_CANCEL: begin
                    write_opcode = CMD_TX_CANCEL;
                    if (held_wdata != tx_stage_token) begin
                        write_result = RESULT_BAD_TOKEN;
                    end else begin
                        tx_cancel_success = 1'b1;
                    end
                end
                REG_QUIESCE_ACK: begin
                    write_opcode = CMD_QUIESCE_ACK;
                    if (!generation_ready()) begin
                        write_result = RESULT_STALE_GENERATION;
                    end else if (!provider_quiesce || held_wdata != active_generation ||
                                 !firmware_idle || rx_count != 0 || tx_count != 0 ||
                                 tx_stage_dirty || rx_packet_open || mmio_busy || mmio_done ||
                                 mover_rx_busy || mover_tx_owned) begin
                        write_result = RESULT_BUSY;
                    end else begin
                        quiesce_ack_success = 1'b1;
                    end
                end
                REG_FIRMWARE_STATE: begin
                    write_opcode = held_wdata[1] ? CMD_FAULT : CMD_NONE;
                end
                REG_MMIO_ADDRESS, REG_MMIO_WRITE_LO, REG_MMIO_WRITE_HI,
                REG_MMIO_OPERATION: begin
                    if (!generation_ready() || quiesce_acknowledged || mmio_busy) begin
                        write_result = mmio_busy ? RESULT_BUSY :
                                       (quiesce_acknowledged ? RESULT_QUIESCING : RESULT_STALE_GENERATION);
                    end
                end
                REG_MMIO_SUBMIT: begin
                    write_opcode = CMD_MMIO_SUBMIT;
                    if (!generation_ready()) begin
                        write_result = RESULT_STALE_GENERATION;
                    end else if (quiesce_acknowledged) begin
                        write_result = RESULT_QUIESCING;
                    end else if (mmio_busy || mmio_done) begin
                        write_result = RESULT_BUSY;
                    end else if (held_wdata != mmio_token) begin
                        write_result = RESULT_BAD_TOKEN;
                    end else if (mmio_address[2:0] != 0) begin
                        write_result = RESULT_BAD_ACCESS;
                    end else begin
                        mmio_submit_success = 1'b1;
                    end
                end
                REG_MMIO_ACK: begin
                    write_opcode = CMD_MMIO_ACK;
                    if (!mmio_done || held_wdata != mmio_completion_token) begin
                        write_result = RESULT_BAD_TOKEN;
                    end else begin
                        mmio_ack_success = 1'b1;
                    end
                end
                REG_MOVER_RX_ADDRESS, REG_MOVER_RX_CAPACITY, REG_MOVER_RX_DESCRIPTOR,
                REG_MOVER_TX_ADDRESS, REG_MOVER_TX_COMPLETION: ;
                REG_REQUEST_WINDOW_ERROR: begin
                    if (REQUEST_WINDOW != 0) begin
                        rw_clear = 1'b1;
                    end else begin
                        write_known = 1'b0;
                        write_bus_response = AXI_DECERR;
                        write_result = RESULT_BAD_ACCESS;
                    end
                end
                REG_MOVER_RX_ARM: begin
                    write_opcode = CMD_MOVER_RX_ARM;
                    if (!generation_ready()) begin
                        write_result = RESULT_STALE_GENERATION;
                    end else if (quiesce_acknowledged) begin
                        write_result = RESULT_QUIESCING;
                    end else if (mover_rx_capacity == 0 ||
                                 mover_rx_capacity > MAX_PACKET_BEATS * 64 ||
                                 !mover_range(mover_rx_address, mover_rx_capacity) ||
                                 !mover_range(mover_rx_descriptor, MOVER_DESCRIPTOR_BYTES)) begin
                        write_result = RESULT_BAD_ACCESS;
                    end else begin
                        mover_rx_arm_success = 1'b1;
                    end
                end
                REG_MOVER_TX_PULL: begin
                    write_opcode = CMD_MOVER_TX_PULL;
                    if (!generation_ready()) begin
                        write_result = RESULT_STALE_GENERATION;
                    end else if (quiesce_acknowledged) begin
                        write_result = RESULT_QUIESCING;
                    end else if (!mover_tx_accept || tx_stage_dirty || tx_commit_validation_active) begin
                        write_result = RESULT_BUSY;
                    end else if (held_wdata[12:0] == 0 ||
                                 held_wdata[12:0] > MAX_PACKET_BEATS * 64 ||
                                 (MOVER_SHORT_PULL != 0 &&
                                  32'(held_wdata[31:24]) * 64 >= 32'(held_wdata[12:0]) + 64)) begin
                        write_result = RESULT_BAD_LENGTH;
                    end else if ((held_wdata & ~MOVER_TX_PULL_WRITE_MASK) != 0 ||
                                 !mover_range(mover_tx_address, {19'd0, held_wdata[12:0]}) ||
                                 !mover_range(mover_tx_completion, MOVER_COMPLETION_BYTES)) begin
                        write_result = RESULT_BAD_ACCESS;
                    end else begin
                        mover_tx_pull_success = 1'b1;
                    end
                end
                default: begin
                    write_known = 1'b0;
                    write_bus_response = AXI_DECERR;
                    write_result = RESULT_BAD_ACCESS;
                end
            endcase
        end
    end

    always_comb begin : packet_memory_control
        integer beat_index;

        rx_memory_write_enable_next = rx_handshake && !rx_malformed_event;
        rx_memory_write_address_next =
            PACKET_MEMORY_ADDR_BITS'(tx_memory_index(rx_tail, rx_input_beat));
        rx_memory_write_bytes_next = {PACKET_MEMORY_BYTES{1'b1}};
        rx_memory_write_data_next = '0;
        rx_memory_write_data_next[STREAM_DATA_BITS-1:0] = rq_tdata;
        rx_memory_write_data_next[TX_ENTRY_KEEP_LSB +: KEEP_BITS] = rq_tkeep;
        rx_memory_write_data_next[TX_ENTRY_ID_LSB +: STREAM_ID_BITS] = rq_tid;
        rx_memory_write_data_next[TX_ENTRY_LAST_BIT] = rq_tlast;

        // A register read of packet memory waits while the mover pushes.
        rx_memory_read_enable = (read_pending && !s_axi_rvalid &&
                                 !rx_memory_read_issued && !mover_rx_busy &&
                                 rx_memory_address(held_araddr[15:0])) ||
                                mover_rx_read_enable;
        beat_index = mover_rx_read_enable ? integer'(mover_rx_read_beat) :
                                            rx_memory_beat(held_araddr[15:0]);
        rx_memory_read_address =
            PACKET_MEMORY_ADDR_BITS'(tx_memory_index(rx_head, beat_index));

        tx_memory_read_enable =
            (!tx_output_valid && !tx_memory_read_pending &&
             tx_count != 0 && !provider_abort) ||
            (m_axis_response_tvalid && m_axis_response_tready &&
             !m_axis_response_tlast);
        if (m_axis_response_tvalid && m_axis_response_tready &&
            !m_axis_response_tlast)
            tx_memory_read_address = PACKET_MEMORY_ADDR_BITS'(
                tx_memory_index(tx_head, tx_output_beat + 1'b1));
        else
            tx_memory_read_address = PACKET_MEMORY_ADDR_BITS'(
                tx_memory_index(tx_head, tx_output_beat));
    end

    // Stage defaults: in a defaults stage an unwritten data lane is zero, an
    // unwritten keep word is all ones, and an unwritten attribute word is the stage
    // identity with the last flag implied by the beat count. The validation scan
    // stores these values into packet memory for the fields a beat did not write.
    always_comb begin : tx_defaults_beat
        integer lane_index;
        integer word_index;
        integer beat_index;
        logic [DATA_WORDS-1:0] data_mask;
        logic [KEEP_WORDS-1:0] keep_mask;
        logic attr_mask;
        logic [KEEP_BITS-1:0] keep_value;
        logic last_value;

        beat_index = tx_commit_validation_beat;
        data_mask = tx_metadata_current[beat_index] ? tx_data_written[beat_index] : '0;
        keep_mask = tx_metadata_current[beat_index] ? tx_keep_written[beat_index] : '0;
        attr_mask = tx_metadata_current[beat_index] && tx_attr_written[beat_index];
        keep_value = tx_stage_keep[beat_index];
        for (word_index = 0; word_index < KEEP_WORDS; word_index = word_index + 1) begin
            if (!keep_mask[word_index])
                keep_value[word_index*32 +: 32] = 32'hffff_ffff;
        end
        last_value = tx_commit_validation_beat + 1'b1 == tx_stage_beats;

        if (tx_stage_beats == 0) begin
            fill_beat_valid = 1'b0;
            fill_beat_result = RESULT_BAD_LENGTH;
        end else if (last_value ? !final_keep_valid(keep_value) :
                     keep_value != {KEEP_BITS{1'b1}}) begin
            fill_beat_valid = 1'b0;
            fill_beat_result = RESULT_BAD_KEEP;
        end else if (attr_mask && tx_stage_last[beat_index] != last_value) begin
            fill_beat_valid = 1'b0;
            fill_beat_result = RESULT_BAD_LAST;
        end else begin
            fill_beat_valid = 1'b1;
            fill_beat_result = RESULT_OK;
        end

        fill_write_bytes = '0;
        fill_write_data = '0;
        for (lane_index = 0; lane_index < DATA_WORDS; lane_index = lane_index + 1) begin
            if (!data_mask[lane_index])
                fill_write_bytes[lane_index*4 +: 4] = 4'hf;
        end
        for (word_index = 0; word_index < KEEP_WORDS; word_index = word_index + 1) begin
            if (!keep_mask[word_index]) begin
                fill_write_bytes[STREAM_DATA_BITS/8 + word_index*4 +: 4] = 4'hf;
                fill_write_data[TX_ENTRY_KEEP_LSB + word_index*32 +: 32] = 32'hffff_ffff;
            end
        end
        if (!attr_mask) begin
            fill_write_bytes[TX_ENTRY_ID_LSB/8] = 1'b1;
            fill_write_data[TX_ENTRY_ID_LSB +: STREAM_ID_BITS+1] =
                {last_value, tx_stage_default_id};
        end
    end

    always_comb begin
        // With the request window, a packet start waits until the previous packet's slot is
        // committed (rx_tail moves two cycles after its last beat), so the new packet cannot
        // write into that slot.
        rq_tready = provider_selected && identity_valid && fault_code == 0 &&
                                !provider_abort &&
                                (rx_packet_open ||
                                 (!provider_quiesce &&
                                  rx_count + rx_completion_capture_valid +
                                      rx_completion_valid < QUEUE_DEPTH &&
                                  (REQUEST_WINDOW == 0 ||
                                   (!rx_completion_capture_valid && !rx_completion_valid))));

        m_axis_response_tvalid = tx_output_valid && provider_selected && identity_valid &&
                                 fault_code == 0 && !provider_abort;
        m_axis_response_tdata = tx_output_entry[STREAM_DATA_BITS-1:0];
        m_axis_response_tkeep =
            tx_output_entry[TX_ENTRY_KEEP_LSB +: KEEP_BITS];
        m_axis_response_tid =
            tx_output_entry[TX_ENTRY_ID_LSB +: STREAM_ID_BITS];
        m_axis_response_tlast = tx_output_entry[TX_ENTRY_LAST_BIT];
        m_axis_response_generation = tx_output_generation;

        provider_mmio_generation = active_generation;
        provider_mmio_awaddr = mmio_address;
        provider_mmio_awprot = 3'b000;
        provider_mmio_awvalid = mmio_busy && mmio_operation_write && !mmio_aw_sent;
        provider_mmio_wdata = mmio_write_data;
        provider_mmio_wstrb = mmio_write_strobe;
        provider_mmio_wvalid = mmio_busy && mmio_operation_write && !mmio_w_sent;
        provider_mmio_bready = mmio_busy && mmio_operation_write && mmio_aw_sent && mmio_w_sent;
        provider_mmio_araddr = mmio_address;
        provider_mmio_arprot = 3'b000;
        provider_mmio_arvalid = mmio_busy && !mmio_operation_write && !mmio_ar_sent;
        provider_mmio_rready = mmio_busy && !mmio_operation_write && mmio_ar_sent;
    end

    always_comb begin
        rx_handshake = rq_tvalid && rq_tready;
        rx_keep_valid = rq_tlast ? final_keep_valid(rq_tkeep) :
                                              (rq_tkeep == {KEEP_BITS{1'b1}});
        rx_generation_valid = s_axis_request_generation != '0 &&
                              s_axis_request_generation == active_generation;
        rx_malformed_event = rx_handshake && (!rx_keep_valid || !rx_generation_valid ||
                             (!rq_tlast && rx_input_beat == MAX_PACKET_BEATS - 1));
        rx_push_event = rx_completion_valid;
        tx_pop_event = m_axis_response_tvalid && m_axis_response_tready && m_axis_response_tlast;
        mmio_timeout_event = mmio_busy && mmio_timeout_count == MMIO_TIMEOUT_CYCLES - 1;
    end

    always_comb begin
        firmware_identity_nonzero = |{firmware_identity[0], firmware_identity[1],
                                      firmware_identity[2], firmware_identity[3],
                                      firmware_identity[4], firmware_identity[5],
                                      firmware_identity[6], firmware_identity[7]};
        provider_fault = fault_code != 0;
        provider_available = identity_valid;
        firmware_runtime_abi = runtime_abi;
        firmware_abi_id = firmware_abi;
        firmware_image_identity = {firmware_identity[7], firmware_identity[6],
                                   firmware_identity[5], firmware_identity[4],
                                   firmware_identity[3], firmware_identity[2],
                                   firmware_identity[1], firmware_identity[0]};
        provider_healthy = identity_valid && fault_code == 0;
        provider_idle = firmware_idle && rx_count == 0 && tx_count == 0 &&
                        !rx_packet_open && !rx_completion_capture_valid &&
                        !rx_completion_valid && !tx_stage_dirty &&
                        !mmio_busy && !mmio_done && !mover_rx_busy && !mover_tx_owned &&
                        (!provider_quiesce || quiesce_acknowledged);
        mover_tx_owned = mover_tx_pending || mover_tx_busy;
    end

    function automatic [31:0] read_register(input logic [15:0] address, output logic known);
        integer beat_index;
        integer occupancy_index;
        integer occupancy_beat;
        logic [31:0] value;
        begin
            known = 1'b1;
            value = 32'd0;
            if (rx_memory_address(address)) begin
                beat_index = rx_memory_beat(address);
                if (rx_count != 0 && beat_index < rx_beats[rx_head])
                    value = rx_memory_value(rx_memory_read_data, address);
            end else begin
                case (address)
                    REG_MAGIC: value = PROTOCOL_MAGIC;
                    REG_VERSION: value = PROTOCOL_VERSION;
                    REG_STREAM_SHAPE: value = {8'(STREAM_ID_BITS), 8'(MAX_PACKET_BEATS), 8'(DATA_WORDS), 8'(KEEP_BITS)};
                    REG_QUEUE_SHAPE: value = {8'(AXIL_ADDR_BITS), 8'(QUEUE_DEPTH), 8'(QUEUE_DEPTH), 8'(MAX_PACKET_BEATS)};
                    REG_STATUS: begin
                        value[0] = identity_valid;
                        value[1] = provider_available;
                        value[2] = provider_healthy;
                        value[3] = provider_selected;
                        value[4] = command_generation == active_generation && active_generation != 0;
                        value[5] = provider_quiesce;
                        value[6] = quiesce_acknowledged;
                        value[7] = provider_idle;
                        value[8] = rx_count == 0;
                        value[9] = rx_count == QUEUE_DEPTH;
                        value[10] = tx_count == 0;
                        value[11] = tx_count == QUEUE_DEPTH;
                        value[12] = mmio_busy;
                        value[13] = provider_fault;
                        value[14] = abort_seen;
                        value[15] = &endpoint_generation;
                    end
                    REG_ACTIVE_GENERATION: value = active_generation;
                    REG_ENDPOINT_GENERATION: value = endpoint_generation;
                    REG_COMMAND_GENERATION: value = command_generation;
                    REG_LAST_COMMAND: value = {command_serial, last_command_opcode, last_command_result};
                    REG_LAST_TOKEN: value = last_command_token;
                    REG_FAULT: value = fault_code;
                    REG_FAULT_DETAIL: value = fault_detail;
                    REG_FIRMWARE_STATE: value = {30'd0, provider_fault, firmware_idle};
                    REG_PROTOCOL_ERRORS: value = protocol_errors;
                    REG_RUNTIME_ABI: value = {16'd0, runtime_abi};
                    REG_FIRMWARE_ABI: value = {16'd0, firmware_abi};
                    REG_IDENTITY_BASE, REG_IDENTITY_BASE + 4, REG_IDENTITY_BASE + 8,
                    REG_IDENTITY_BASE + 12, REG_IDENTITY_BASE + 16, REG_IDENTITY_BASE + 20,
                    REG_IDENTITY_BASE + 24, REG_IDENTITY_BASE + 28:
                        value = firmware_identity[(address - REG_IDENTITY_BASE) >> 2];
                    REG_IDENTITY_STATE: value = {endpoint_generation[15:0], 15'd0, identity_valid};
                    REG_RX_STATUS: value = {16'd0, 7'(rx_count), rx_packet_open, 7'(QUEUE_DEPTH-rx_count), rx_count == 0};
                    REG_RX_TOKEN: value = rx_count == 0 ? 0 : rx_token[rx_head];
                    REG_RX_GENERATION: value = rx_count == 0 ? 0 : rx_generation[rx_head];
                    REG_RX_BEATS: value = rx_count == 0 ? 0 : rx_beats[rx_head];
                    REG_RX_BYTES: value = rx_count == 0 ? 0 : rx_bytes[rx_head];
                    REG_RX_DROPPED: value = rx_dropped;
                    REG_RX_MALFORMED: value = rx_malformed;
                    REG_TX_STATUS: value = {16'd0, 7'(tx_count), tx_stage_dirty, 7'(QUEUE_DEPTH-tx_count), tx_count == QUEUE_DEPTH};
                    REG_TX_TOKEN: value = tx_stage_token;
                    REG_TX_BEATS: value = tx_stage_beats;
                    REG_TX_REJECTED: value = tx_rejected;
                    REG_PROVIDER_FEATURES: value = 32'h8000_0003 | (MOVER_ENABLE != 0 ? 32'h4 : 32'h0) |
                                             (REQUEST_WINDOW != 0 ? 32'h10 : 32'h0) |
                                             (MOVER_ENABLE != 0 && MOVER_SHORT_PULL != 0 ? 32'h20 : 32'h0);
                    REG_TX_DEFAULTS: begin
                        value = 32'd0;
                        value[8] = tx_stage_defaults;
                        value[STREAM_ID_BITS-1:0] = tx_stage_default_id;
                    end
                    REG_RX_NONZERO_BEATS_LO, REG_RX_NONZERO_BEATS_HI: begin
                        value = 32'd0;
                        for (occupancy_index = 0; occupancy_index < 32;
                             occupancy_index = occupancy_index + 1) begin
                            occupancy_beat = occupancy_index +
                                (address == REG_RX_NONZERO_BEATS_HI ? 32 : 0);
                            if (rx_count != 0 && occupancy_beat < rx_beats[rx_head] &&
                                occupancy_beat < MAX_PACKET_BEATS)
                                value[occupancy_index] =
                                    rx_beat_nonzero[tx_memory_index(rx_head, occupancy_beat)];
                        end
                    end
                    REG_MMIO_STATUS: value = {24'd0, mmio_result[3:0], mmio_operation_write, mmio_done, mmio_busy};
                    REG_MMIO_TOKEN: value = mmio_token;
                    REG_MMIO_ADDRESS: value = mmio_address;
                    REG_MMIO_WRITE_LO: value = mmio_write_data[31:0];
                    REG_MMIO_WRITE_HI: value = mmio_write_data[63:32];
                    REG_MMIO_OPERATION: value = {23'd0, mmio_write_strobe, mmio_operation_write};
                    REG_MMIO_COMPLETION: value = mmio_completion_token;
                    REG_MMIO_READ_LO: value = mmio_read_data_reg[31:0];
                    REG_MMIO_READ_HI: value = mmio_read_data_reg[63:32];
                    REG_MMIO_RESULT: value = mmio_result;
                    REG_MOVER_RX_ADDRESS: begin value = mover_rx_address; known = MOVER_ENABLE != 0; end
                    REG_MOVER_RX_CAPACITY: begin value = mover_rx_capacity; known = MOVER_ENABLE != 0; end
                    REG_MOVER_RX_DESCRIPTOR: begin value = mover_rx_descriptor; known = MOVER_ENABLE != 0; end
                    REG_MOVER_TX_ADDRESS: begin value = mover_tx_address; known = MOVER_ENABLE != 0; end
                    REG_MOVER_TX_COMPLETION: begin value = mover_tx_completion; known = MOVER_ENABLE != 0; end
                    REG_REQUEST_WINDOW_ERROR: begin
                        value = {23'd0, rw_sticky, 6'd0, rw_last_resp};
                        known = REQUEST_WINDOW != 0;
                    end
                    REG_REQUEST_WINDOW_COUNT: begin value = {16'd0, rw_count}; known = REQUEST_WINDOW != 0; end
                    REG_REQUEST_WINDOW_DOORBELL: begin value = rw_last_doorbell; known = REQUEST_WINDOW != 0; end
                    REG_MOVER_STATUS: begin
                        value = {mover_tx_result, mover_rx_result, 4'd0,
                                 4'($clog2(MOVER_DATA_BITS/8)), 4'd0, mover_tx_busy,
                                 mover_tx_pending, mover_rx_busy, mover_rx_armed};
                        known = MOVER_ENABLE != 0;
                    end
                    default: known = 1'b0;
                endcase
            end
            read_register = value;
        end
    endfunction

    integer identity_index;
    integer write_word_index;
    integer write_beat_index;
    integer write_lane_index;
    logic read_known;
    logic [31:0] read_value;

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            identity_valid <= 1'b0;
            runtime_abi <= '0;
            firmware_abi <= '0;
            endpoint_generation <= '0;
            firmware_idle <= 1'b0;
            quiesce_acknowledged <= 1'b0;
            abort_seen <= 1'b0;
            command_generation <= '0;
            fault_code <= '0;
            fault_detail <= '0;
            protocol_errors <= '0;
            rx_dropped <= '0;
            rx_malformed <= '0;
            tx_rejected <= '0;
            tx_rejection_event <= 1'b0;
            command_serial <= '0;
            last_command_opcode <= CMD_NONE;
            last_command_result <= RESULT_OK;
            last_command_token <= '0;
            transport_epoch <= 32'd1;
            provider_selected_d <= 1'b0;
            active_generation_d <= '0;
            abort_latched <= 1'b0;
            rx_head <= '0;
            rx_tail <= '0;
            rx_count <= '0;
            tx_head <= '0;
            tx_tail <= '0;
            tx_count <= '0;
            tx_output_beat <= '0;
            tx_output_valid <= 1'b0;
            tx_memory_read_pending <= 1'b0;
            // Validity alone resets the registered write commands. Payload is
            // overwritten before every assertion and is inaccessible otherwise.
            rx_memory_write_enable <= 1'b0;
            tx_memory_write_enable <= 1'b0;
            tx_output_entry <= '0;
            tx_output_generation <= '0;
            tx_stage_beats <= '0;
            tx_stage_defaults <= 1'b0;
            tx_stage_default_id <= '0;
            tx_stage_dirty <= 1'b0;
            tx_commit_validation_active <= 1'b0;
            tx_commit_validation_beat <= '0;
            tx_commit_apply <= 1'b0;
            rx_completion_capture_valid <= 1'b0;
            rx_completion_valid <= 1'b0;
            tx_metadata_current <= '0;
            tx_intermediate_valid <= '0;
            tx_final_valid <= '0;
            rx_packet_open <= 1'b0;
            rx_input_beat <= '0;
            next_rx_token <= 32'd1;
            tx_stage_token <= 32'd1;
            aw_held <= 1'b0;
            w_held <= 1'b0;
            read_pending <= 1'b0;
            rx_memory_read_issued <= 1'b0;
            s_axi_bvalid <= 1'b0;
            s_axi_bresp <= AXI_OKAY;
            s_axi_rvalid <= 1'b0;
            s_axi_rresp <= AXI_OKAY;
            s_axi_rdata <= '0;
            mmio_address <= '0;
            mmio_write_data <= '0;
            mmio_write_strobe <= '0;
            mmio_operation_write <= 1'b0;
            mmio_token <= 32'd1;
            mmio_completion_token <= '0;
            mmio_read_data_reg <= '0;
            mmio_result <= RESULT_OK;
            mmio_busy <= 1'b0;
            mmio_done <= 1'b0;
            mmio_aw_sent <= 1'b0;
            mmio_w_sent <= 1'b0;
            mmio_ar_sent <= 1'b0;
            mmio_timeout_count <= '0;
            mover_rx_address <= '0;
            mover_rx_capacity <= '0;
            mover_rx_descriptor <= '0;
            mover_tx_address <= '0;
            mover_tx_completion <= '0;
            mover_rx_result <= RESULT_OK;
            mover_tx_result <= RESULT_OK;
            for (identity_index = 0; identity_index < 8; identity_index = identity_index + 1) begin
                firmware_identity[identity_index] <= '0;
            end
        end else begin
            provider_selected_d <= provider_selected;
            active_generation_d <= active_generation;
            rx_memory_write_enable <= rx_memory_write_enable_next;
            rx_memory_write_address <= rx_memory_write_address_next;
            rx_memory_write_bytes <= rx_memory_write_bytes_next;
            rx_memory_write_data <= rx_memory_write_data_next;
            if (rx_memory_write_enable)
                rx_beat_nonzero[rx_memory_write_address] <=
                    |rx_memory_write_data[STREAM_DATA_BITS-1:0];
            tx_memory_write_enable <= 1'b0;
            tx_commit_apply <= 1'b0;
            // Completion descriptors advance every cycle, including
            // back-to-back one-beat packets. The capture stage contains only
            // registered keep-decoder output; the commit stage contains the
            // final narrow byte-count addition.
            rx_completion_capture_valid <= 1'b0;
            rx_completion_valid <= rx_completion_capture_valid;
            if (rx_completion_capture_valid) begin
                rx_completion_generation <= rx_completion_capture_generation;
                rx_completion_token <= rx_completion_capture_token;
                rx_completion_beats <= rx_completion_capture_beats;
                rx_completion_bytes <=
                    {rx_completion_capture_prior_beats, 6'b0} +
                    rx_completion_capture_final_bytes;
            end
            tx_rejection_event <= 1'b0;
            if (tx_rejection_event)
                tx_rejected <= saturating_increment(tx_rejected);

            if (s_axi_bvalid && s_axi_bready) begin
                s_axi_bvalid <= 1'b0;
            end
            if (s_axi_rvalid && s_axi_rready) begin
                s_axi_rvalid <= 1'b0;
            end

            if (s_axi_awvalid && s_axi_awready) begin
                aw_held <= 1'b1;
                held_awaddr <= s_axi_awaddr;
                held_awprot <= s_axi_awprot;
                held_aw_epoch <= transport_epoch;
            end
            if (s_axi_wvalid && s_axi_wready) begin
                w_held <= 1'b1;
                held_wdata <= s_axi_wdata;
                held_wstrb <= s_axi_wstrb;
                held_w_epoch <= transport_epoch;
            end
            if (s_axi_arvalid && s_axi_arready) begin
                read_pending <= 1'b1;
                held_araddr <= s_axi_araddr;
                held_arprot <= s_axi_arprot;
                held_ar_epoch <= transport_epoch;
            end
            if (read_pending && !s_axi_rvalid) begin
                if (rx_memory_address(held_araddr[15:0]) &&
                    !rx_memory_read_issued) begin
                    if (!mover_rx_busy) rx_memory_read_issued <= 1'b1;
                end else begin
                    read_pending <= 1'b0;
                    rx_memory_read_issued <= 1'b0;
                    read_value = read_register(held_araddr[15:0], read_known);
                    s_axi_rdata <= read_value;
                    s_axi_rresp <=
                        (held_ar_epoch != transport_epoch) ? AXI_SLVERR :
                        (read_known ? AXI_OKAY : AXI_DECERR);
                    s_axi_rvalid <= 1'b1;
                end
            end

            if (write_execute) begin
                aw_held <= 1'b0;
                w_held <= 1'b0;
                if (!(write_opcode == CMD_TX_COMMIT && tx_commit_success)) begin
                    s_axi_bresp <= write_bus_response;
                    s_axi_bvalid <= 1'b1;
                end else begin
                    tx_commit_validation_active <= 1'b1;
                    tx_commit_validation_beat <= '0;
                end

                if (write_known && write_bus_response == AXI_OKAY &&
                    write_opcode != CMD_NONE &&
                    !(write_opcode == CMD_TX_COMMIT && tx_commit_success)) begin
                    command_serial <= command_serial + 1'b1;
                    last_command_opcode <= write_opcode;
                    last_command_result <= write_result;
                    last_command_token <= held_wdata;
                end
                if (write_bus_response == AXI_SLVERR || write_bus_response == AXI_DECERR) begin
                    protocol_errors <= saturating_increment(protocol_errors);
                end

                if (tx_stage_write_success) begin
                    if (write_address >= TX_DATA_BASE && write_address < TX_DATA_BASE + 16'h1000) begin
                        write_word_index = (write_address - TX_DATA_BASE) >> 2;
                        write_beat_index = write_word_index / DATA_WORDS;
                        write_lane_index = write_word_index % DATA_WORDS;
                        tx_memory_write_enable <= 1'b1;
                        tx_memory_write_address <= PACKET_MEMORY_ADDR_BITS'(
                            tx_memory_index(tx_tail, write_beat_index));
                        tx_memory_write_bytes <= '0;
                        tx_memory_write_bytes[write_lane_index*4 +: 4] <= 4'hf;
                        tx_memory_write_data <= '0;
                        tx_memory_write_data[write_lane_index*32 +: 32] <=
                            held_wdata;
                        if (tx_metadata_current[write_beat_index]) begin
                            tx_data_written[write_beat_index][write_lane_index] <= 1'b1;
                            tx_intermediate_valid[write_beat_index] <=
                                staged_intermediate_valid(
                                    tx_data_written[write_beat_index] |
                                        ({{(DATA_WORDS-1){1'b0}}, 1'b1} << write_lane_index),
                                    tx_keep_written[write_beat_index],
                                    tx_attr_written[write_beat_index],
                                    tx_stage_keep[write_beat_index],
                                    tx_stage_last[write_beat_index]);
                            tx_final_valid[write_beat_index] <=
                                staged_final_valid(
                                    tx_data_written[write_beat_index] |
                                        ({{(DATA_WORDS-1){1'b0}}, 1'b1} << write_lane_index),
                                    tx_keep_written[write_beat_index],
                                    tx_attr_written[write_beat_index],
                                    tx_stage_keep[write_beat_index],
                                    tx_stage_last[write_beat_index]);
                        end else begin
                            tx_data_written[write_beat_index] <=
                                {{(DATA_WORDS-1){1'b0}}, 1'b1} << write_lane_index;
                            tx_keep_written[write_beat_index] <= '0;
                            tx_attr_written[write_beat_index] <= 1'b0;
                            tx_stage_keep[write_beat_index] <= '0;
                            tx_stage_last[write_beat_index] <= 1'b0;
                            tx_intermediate_valid[write_beat_index] <= 1'b0;
                            tx_final_valid[write_beat_index] <= 1'b0;
                        end
                        tx_metadata_current[write_beat_index] <= 1'b1;
                        tx_stage_dirty <= 1'b1;
                    end else if (write_address >= TX_KEEP_BASE && write_address < TX_KEEP_BASE + 16'h0200) begin
                        write_word_index = (write_address - TX_KEEP_BASE) >> 2;
                        write_beat_index = write_word_index / KEEP_WORDS;
                        write_lane_index = write_word_index % KEEP_WORDS;
                        tx_memory_write_enable <= 1'b1;
                        tx_memory_write_address <= PACKET_MEMORY_ADDR_BITS'(
                            tx_memory_index(tx_tail, write_beat_index));
                        tx_memory_write_bytes <= '0;
                        tx_memory_write_bytes[
                            STREAM_DATA_BITS/8 + write_lane_index*4 +: 4] <=
                            4'hf;
                        tx_memory_write_data <= '0;
                        tx_memory_write_data[
                            TX_ENTRY_KEEP_LSB + write_lane_index*32 +: 32] <=
                            held_wdata;
                        if (tx_metadata_current[write_beat_index]) begin
                            tx_stage_keep[write_beat_index][write_lane_index*32 +: 32] <=
                                held_wdata;
                            tx_keep_written[write_beat_index][write_lane_index] <= 1'b1;
                            tx_intermediate_valid[write_beat_index] <=
                                staged_intermediate_valid(
                                    tx_data_written[write_beat_index],
                                    tx_keep_written[write_beat_index] |
                                        ({{(KEEP_WORDS-1){1'b0}}, 1'b1} << write_lane_index),
                                    tx_attr_written[write_beat_index],
                                    keep_with_word(tx_stage_keep[write_beat_index],
                                                   write_lane_index, held_wdata),
                                    tx_stage_last[write_beat_index]);
                            tx_final_valid[write_beat_index] <=
                                staged_final_valid(
                                    tx_data_written[write_beat_index],
                                    tx_keep_written[write_beat_index] |
                                        ({{(KEEP_WORDS-1){1'b0}}, 1'b1} << write_lane_index),
                                    tx_attr_written[write_beat_index],
                                    keep_with_word(tx_stage_keep[write_beat_index],
                                                   write_lane_index, held_wdata),
                                    tx_stage_last[write_beat_index]);
                        end else begin
                            tx_data_written[write_beat_index] <= '0;
                            tx_keep_written[write_beat_index] <=
                                {{(KEEP_WORDS-1){1'b0}}, 1'b1} << write_lane_index;
                            tx_attr_written[write_beat_index] <= 1'b0;
                            tx_stage_keep[write_beat_index] <=
                                keep_with_word('0, write_lane_index, held_wdata);
                            tx_stage_last[write_beat_index] <= 1'b0;
                            tx_intermediate_valid[write_beat_index] <= 1'b0;
                            tx_final_valid[write_beat_index] <= 1'b0;
                        end
                        tx_metadata_current[write_beat_index] <= 1'b1;
                        tx_stage_dirty <= 1'b1;
                    end else if (write_address >= TX_ATTR_BASE && write_address < TX_ATTR_BASE + 16'h0100) begin
                        write_beat_index = (write_address - TX_ATTR_BASE) >> 2;
                        tx_memory_write_enable <= 1'b1;
                        tx_memory_write_address <= PACKET_MEMORY_ADDR_BITS'(
                            tx_memory_index(tx_tail, write_beat_index));
                        tx_memory_write_bytes <= '0;
                        tx_memory_write_bytes[TX_ENTRY_ID_LSB/8] <= 1'b1;
                        tx_memory_write_data <= '0;
                        tx_memory_write_data[
                            TX_ENTRY_ID_LSB +: STREAM_ID_BITS+1] <=
                            held_wdata[STREAM_ID_BITS:0];
                        if (tx_metadata_current[write_beat_index]) begin
                            tx_stage_last[write_beat_index] <= held_wdata[6];
                            tx_attr_written[write_beat_index] <= 1'b1;
                            tx_intermediate_valid[write_beat_index] <=
                                staged_intermediate_valid(
                                    tx_data_written[write_beat_index],
                                    tx_keep_written[write_beat_index], 1'b1,
                                    tx_stage_keep[write_beat_index],
                                    held_wdata[6]);
                            tx_final_valid[write_beat_index] <=
                                staged_final_valid(
                                    tx_data_written[write_beat_index],
                                    tx_keep_written[write_beat_index], 1'b1,
                                    tx_stage_keep[write_beat_index],
                                    held_wdata[6]);
                        end else begin
                            tx_data_written[write_beat_index] <= '0;
                            tx_keep_written[write_beat_index] <= '0;
                            tx_attr_written[write_beat_index] <= 1'b1;
                            tx_stage_keep[write_beat_index] <= '0;
                            tx_stage_last[write_beat_index] <= held_wdata[6];
                            tx_intermediate_valid[write_beat_index] <= 1'b0;
                            tx_final_valid[write_beat_index] <= 1'b0;
                        end
                        tx_metadata_current[write_beat_index] <= 1'b1;
                        tx_stage_dirty <= 1'b1;
                    end
                end else if (write_bus_response == AXI_OKAY &&
                             write_result == RESULT_OK) begin
                    case (write_address)
                            REG_COMMAND_GENERATION: if (generation_ack_success) command_generation <= held_wdata;
                            REG_RUNTIME_ABI: runtime_abi <= held_wdata[15:0];
                            REG_FIRMWARE_ABI: firmware_abi <= held_wdata[15:0];
                            REG_IDENTITY_BASE, REG_IDENTITY_BASE + 4, REG_IDENTITY_BASE + 8,
                            REG_IDENTITY_BASE + 12, REG_IDENTITY_BASE + 16, REG_IDENTITY_BASE + 20,
                            REG_IDENTITY_BASE + 24, REG_IDENTITY_BASE + 28:
                                firmware_identity[(write_address - REG_IDENTITY_BASE) >> 2] <= held_wdata;
                            REG_IDENTITY_COMMIT: if (identity_publish_success) begin
                                identity_valid <= 1'b1;
                                endpoint_generation <= endpoint_generation + 1'b1;
                            end
                            REG_TX_BEATS: tx_stage_beats <= held_wdata[PACKET_BEAT_COUNT_BITS-1:0];
                            REG_TX_DEFAULTS: begin
                                tx_stage_defaults <= held_wdata[8];
                                tx_stage_default_id <= held_wdata[STREAM_ID_BITS-1:0];
                            end
                            REG_FIRMWARE_STATE: begin
                                firmware_idle <= held_wdata[0];
                                if (held_wdata[1]) begin
                                    fault_code <= held_wdata[31:16] == 0 ? 32'h0001_0001 : {16'd0, held_wdata[31:16]};
                                    fault_detail <= held_wdata;
                                end
                            end
                            REG_QUIESCE_ACK: if (quiesce_ack_success) quiesce_acknowledged <= 1'b1;
                            REG_MMIO_ADDRESS: mmio_address <= held_wdata[MMIO_ADDR_BITS-1:0];
                            REG_MMIO_WRITE_LO: mmio_write_data[31:0] <= held_wdata;
                            REG_MMIO_WRITE_HI: mmio_write_data[63:32] <= held_wdata;
                            REG_MMIO_OPERATION: begin
                                mmio_operation_write <= held_wdata[0];
                                mmio_write_strobe <= held_wdata[8:1];
                            end
                            REG_MOVER_RX_ADDRESS: mover_rx_address <= held_wdata;
                            REG_MOVER_RX_CAPACITY: mover_rx_capacity <= held_wdata;
                            REG_MOVER_RX_DESCRIPTOR: mover_rx_descriptor <= held_wdata;
                            REG_MOVER_TX_ADDRESS: mover_tx_address <= held_wdata;
                            REG_MOVER_TX_COMPLETION: mover_tx_completion <= held_wdata;
                        default: ;
                    endcase
                end

                if (write_opcode == CMD_TX_COMMIT && !tx_commit_success)
                    tx_rejection_event <= 1'b1;
                if (write_opcode == CMD_MOVER_RX_ARM) mover_rx_result <= write_result;
                if (write_opcode == CMD_MOVER_TX_PULL) mover_tx_result <= write_result;
            end
            if (mover_rx_event) mover_rx_result <= mover_rx_event_result;
            if (mover_tx_event) mover_tx_result <= mover_tx_event_result;

            if (tx_commit_validation_active) begin : validate_staged_packet
                logic selected_beat_valid;
                logic legacy_beat_valid;
                logic [7:0] selected_result;
                legacy_beat_valid =
                    tx_commit_validation_beat + 1'b1 == tx_stage_beats ?
                    staged_final_valid(
                        tx_data_written[tx_commit_validation_beat],
                        tx_keep_written[tx_commit_validation_beat],
                        tx_attr_written[tx_commit_validation_beat],
                        tx_stage_keep[tx_commit_validation_beat],
                        tx_stage_last[tx_commit_validation_beat]) :
                    staged_intermediate_valid(
                        tx_data_written[tx_commit_validation_beat],
                        tx_keep_written[tx_commit_validation_beat],
                        tx_attr_written[tx_commit_validation_beat],
                        tx_stage_keep[tx_commit_validation_beat],
                        tx_stage_last[tx_commit_validation_beat]);

                selected_beat_valid = tx_stage_defaults ? fill_beat_valid : legacy_beat_valid;
                selected_result = tx_stage_defaults ? fill_beat_result :
                                  (legacy_beat_valid ? RESULT_OK : RESULT_INCOMPLETE);
                if (tx_stage_defaults) begin
                    tx_memory_write_enable <= 1'b1;
                    tx_memory_write_address <= PACKET_MEMORY_ADDR_BITS'(
                        tx_memory_index(tx_tail, tx_commit_validation_beat));
                    tx_memory_write_bytes <= fill_write_bytes;
                    tx_memory_write_data <= fill_write_data;
                end

                if (!selected_beat_valid ||
                    tx_commit_validation_beat + 1'b1 == tx_stage_beats) begin
                    tx_commit_validation_active <= 1'b0;
                    s_axi_bresp <= AXI_OKAY;
                    s_axi_bvalid <= 1'b1;
                    command_serial <= command_serial + 1'b1;
                    last_command_opcode <= CMD_TX_COMMIT;
                    last_command_result <= selected_result;
                    last_command_token <= tx_stage_token;
                    if (selected_beat_valid)
                        tx_commit_apply <= 1'b1;
                    else
                        tx_rejection_event <= 1'b1;
                end else begin
                    tx_commit_validation_beat <=
                        tx_commit_validation_beat + 1'b1;
                end
            end

            if (mover_tx_write_enable) begin
                tx_memory_write_enable <= 1'b1;
                tx_memory_write_address <= PACKET_MEMORY_ADDR_BITS'(
                    tx_memory_index(tx_tail, integer'(mover_tx_write_beat)));
                tx_memory_write_bytes <= mover_tx_write_bytes;
                tx_memory_write_data <= mover_tx_write_data;
            end

            if (rx_handshake && !rx_malformed_event) begin
                if (!rx_packet_open) begin
                    rx_packet_open <= 1'b1;
                    rx_input_beat <= '0;
                end
                if (rq_tlast) begin
                    rx_packet_open <= 1'b0;
                    rx_input_beat <= '0;
                    rx_completion_capture_valid <= 1'b1;
                    rx_completion_capture_generation <= active_generation;
                    rx_completion_capture_token <= next_rx_token;
                    rx_completion_capture_beats <= rx_input_beat + 1'b1;
                    rx_completion_capture_prior_beats <= rx_input_beat;
                    rx_completion_capture_final_bytes <=
                        final_keep_byte_count(rq_tkeep);
                    if (&next_rx_token) begin
                        fault_code <= 32'h0002_0001;
                        fault_detail <= next_rx_token;
                    end else begin
                        next_rx_token <= next_rx_token + 1'b1;
                    end
                end else begin
                    rx_input_beat <= rx_input_beat + 1'b1;
                end
            end
            if (rx_completion_valid) begin
                rx_generation[rx_tail] <= rx_completion_generation;
                rx_token[rx_tail] <= rx_completion_token;
                rx_beats[rx_tail] <= rx_completion_beats;
                rx_bytes[rx_tail] <= rx_completion_bytes;
                rx_tail <= next_slot(rx_tail);
            end
            if (rx_malformed_event) begin
                rx_packet_open <= 1'b0;
                rx_input_beat <= '0;
                rx_malformed <= saturating_increment(rx_malformed);
                fault_code <= 32'h0002_0002;
                fault_detail <= {24'd0, rq_tlast, rq_tid};
            end

            if (tx_commit_apply) begin
                tx_generation[tx_tail] <= active_generation;
                tx_tail <= next_slot(tx_tail);
                tx_stage_dirty <= 1'b0;
                tx_stage_beats <= '0;
                tx_stage_defaults <= 1'b0;
                tx_metadata_current <= '0;
                tx_intermediate_valid <= '0;
                tx_final_valid <= '0;
                if (&tx_stage_token) begin
                    fault_code <= 32'h0003_0001;
                    fault_detail <= tx_stage_token;
                end else begin
                    tx_stage_token <= tx_stage_token + 1'b1;
                end
            end else if (mover_tx_commit) begin
                tx_generation[tx_tail] <= active_generation;
                tx_tail <= next_slot(tx_tail);
                if (&tx_stage_token) begin
                    fault_code <= 32'h0003_0001;
                    fault_detail <= tx_stage_token;
                end else begin
                    tx_stage_token <= tx_stage_token + 1'b1;
                end
            end else if (tx_cancel_success) begin
                tx_stage_dirty <= 1'b0;
                tx_stage_beats <= '0;
                tx_stage_defaults <= 1'b0;
                tx_metadata_current <= '0;
                tx_intermediate_valid <= '0;
                tx_final_valid <= '0;
                if (&tx_stage_token) begin
                    fault_code <= 32'h0003_0001;
                    fault_detail <= tx_stage_token;
                end else begin
                    tx_stage_token <= tx_stage_token + 1'b1;
                end
            end

            if (tx_memory_read_pending) begin
                tx_output_entry <= tx_memory_read_data[TX_ENTRY_BITS-1:0];
                tx_output_generation <= tx_generation[tx_head];
                tx_output_valid <= 1'b1;
                tx_memory_read_pending <= 1'b0;
            end
            if (!tx_output_valid && !tx_memory_read_pending &&
                tx_count != 0 && !provider_abort) begin
                tx_memory_read_pending <= 1'b1;
            end
            if (m_axis_response_tvalid && m_axis_response_tready) begin
                tx_output_valid <= 1'b0;
                if (m_axis_response_tlast) begin
                    tx_head <= next_slot(tx_head);
                    tx_output_beat <= '0;
                end else begin
                    tx_output_beat <= tx_output_beat + 1'b1;
                    tx_memory_read_pending <= 1'b1;
                end
            end

            case ({rx_push_event, rx_pop_success || mover_rx_pop})
                2'b10: rx_count <= rx_count + 1'b1;
                2'b01: begin
                    rx_count <= rx_count - 1'b1;
                    rx_head <= next_slot(rx_head);
                end
                2'b11: rx_head <= next_slot(rx_head);
                default: ;
            endcase
            case ({tx_commit_apply || mover_tx_commit, tx_pop_event})
                2'b10: tx_count <= tx_count + 1'b1;
                2'b01: tx_count <= tx_count - 1'b1;
                default: ;
            endcase

            if (mmio_submit_success) begin
                mmio_busy <= 1'b1;
                mmio_done <= 1'b0;
                mmio_result <= RESULT_OK;
                mmio_completion_token <= mmio_token;
                mmio_aw_sent <= 1'b0;
                mmio_w_sent <= 1'b0;
                mmio_ar_sent <= 1'b0;
                mmio_timeout_count <= '0;
            end
            if (mmio_busy) begin
                if (provider_mmio_awvalid && provider_mmio_awready) mmio_aw_sent <= 1'b1;
                if (provider_mmio_wvalid && provider_mmio_wready) mmio_w_sent <= 1'b1;
                if (provider_mmio_arvalid && provider_mmio_arready) mmio_ar_sent <= 1'b1;
                if (provider_mmio_bvalid && provider_mmio_bready) begin
                    mmio_busy <= 1'b0;
                    mmio_done <= 1'b1;
                    mmio_result <= provider_mmio_bresp == AXI_OKAY ? RESULT_OK :
                                   (provider_mmio_bresp == AXI_SLVERR ? RESULT_AXI_SLVERR : RESULT_AXI_DECERR);
                end else if (provider_mmio_rvalid && provider_mmio_rready) begin
                    mmio_busy <= 1'b0;
                    mmio_done <= 1'b1;
                    mmio_read_data_reg <= provider_mmio_rdata;
                    mmio_result <= provider_mmio_rresp == AXI_OKAY ? RESULT_OK :
                                   (provider_mmio_rresp == AXI_SLVERR ? RESULT_AXI_SLVERR : RESULT_AXI_DECERR);
                end else if (mmio_timeout_event) begin
                    mmio_busy <= 1'b0;
                    mmio_done <= 1'b1;
                    mmio_result <= RESULT_TIMEOUT;
                    fault_code <= 32'h0004_0001;
                    fault_detail <= mmio_completion_token;
                end else begin
                    mmio_timeout_count <= mmio_timeout_count + 1'b1;
                end
            end
            if (mmio_ack_success) begin
                mmio_done <= 1'b0;
                if (&mmio_token) begin
                    fault_code <= 32'h0004_0002;
                    fault_detail <= mmio_token;
                end else begin
                    mmio_token <= mmio_token + 1'b1;
                end
            end

            if (identity_publish_success) begin
                firmware_idle <= 1'b1;
            end
            if (generation_ack_success) begin
                abort_seen <= 1'b0;
                quiesce_acknowledged <= 1'b0;
            end

            if ((!provider_selected_d && provider_selected) ||
                (provider_selected && active_generation_d != active_generation)) begin
                transport_epoch <= transport_epoch + 1'b1;
                command_generation <= '0;
                quiesce_acknowledged <= 1'b0;
                rx_packet_open <= 1'b0;
                rx_input_beat <= '0;
                rx_head <= '0;
                rx_tail <= '0;
                rx_count <= '0;
                rx_completion_capture_valid <= 1'b0;
                rx_completion_valid <= 1'b0;
                tx_head <= '0;
                tx_tail <= '0;
                tx_count <= '0;
                tx_output_beat <= '0;
                tx_output_valid <= 1'b0;
                tx_memory_read_pending <= 1'b0;
                tx_stage_dirty <= 1'b0;
                tx_stage_beats <= '0;
                tx_stage_defaults <= 1'b0;
                tx_metadata_current <= '0;
                tx_intermediate_valid <= '0;
                tx_final_valid <= '0;
                if (!(&tx_stage_token)) tx_stage_token <= tx_stage_token + 1'b1;
                mmio_busy <= 1'b0;
                mmio_done <= 1'b0;
            end
            if (provider_selected_d && !provider_selected) begin
                transport_epoch <= transport_epoch + 1'b1;
                command_generation <= '0;
                quiesce_acknowledged <= 1'b0;
            end

            if (provider_abort && !abort_latched) begin
                abort_latched <= 1'b1;
                abort_seen <= 1'b1;
                transport_epoch <= transport_epoch + 1'b1;
                command_generation <= '0;
                quiesce_acknowledged <= 1'b0;
                rx_packet_open <= 1'b0;
                rx_input_beat <= '0;
                rx_head <= '0;
                rx_tail <= '0;
                rx_count <= '0;
                rx_completion_capture_valid <= 1'b0;
                rx_completion_valid <= 1'b0;
                tx_head <= '0;
                tx_tail <= '0;
                tx_count <= '0;
                tx_output_beat <= '0;
                tx_output_valid <= 1'b0;
                tx_memory_read_pending <= 1'b0;
                tx_stage_dirty <= 1'b0;
                tx_stage_beats <= '0;
                tx_stage_defaults <= 1'b0;
                tx_metadata_current <= '0;
                tx_intermediate_valid <= '0;
                tx_final_valid <= '0;
                if (!(&tx_stage_token)) tx_stage_token <= tx_stage_token + 1'b1;
                mmio_busy <= 1'b0;
                mmio_done <= 1'b1;
                mmio_result <= RESULT_ABORTED;
                mmio_completion_token <= mmio_token;
                protocol_errors <= saturating_increment(protocol_errors);
            end else if (!provider_abort) begin
                abort_latched <= 1'b0;
            end

            if (management_recover) begin
                identity_valid <= 1'b0;
                runtime_abi <= '0;
                firmware_abi <= '0;
                firmware_idle <= 1'b0;
                command_generation <= '0;
                quiesce_acknowledged <= 1'b0;
                abort_seen <= 1'b0;
                fault_code <= '0;
                fault_detail <= '0;
                transport_epoch <= transport_epoch + 1'b1;
                rx_head <= '0;
                rx_tail <= '0;
                rx_count <= '0;
                rx_completion_capture_valid <= 1'b0;
                rx_completion_valid <= 1'b0;
                tx_head <= '0;
                tx_tail <= '0;
                tx_count <= '0;
                tx_output_beat <= '0;
                tx_output_valid <= 1'b0;
                tx_memory_read_pending <= 1'b0;
                tx_stage_dirty <= 1'b0;
                tx_stage_beats <= '0;
                tx_stage_defaults <= 1'b0;
                tx_metadata_current <= '0;
                tx_intermediate_valid <= '0;
                tx_final_valid <= '0;
                if (!(&tx_stage_token)) tx_stage_token <= tx_stage_token + 1'b1;
                rx_packet_open <= 1'b0;
                read_pending <= 1'b0;
                rx_memory_read_issued <= 1'b0;
                mmio_busy <= 1'b0;
                mmio_done <= 1'b0;
            end
        end
    end

    generate
        if (MOVER_ENABLE != 0) begin : gen_mover
            r5_provider_mover #(
                .DATA_BITS(MOVER_DATA_BITS),
                .BEAT_BITS(BEAT_BITS),
                .ENTRY_BYTES(PACKET_MEMORY_BYTES),
                .STREAM_ID_BITS(STREAM_ID_BITS)
            ) inst_mover (
                .aclk(aclk), .aresetn(aresetn), .epoch(transport_epoch),
                .rx_arm(mover_rx_arm_success), .rx_arm_address(mover_rx_address),
                .rx_arm_capacity(mover_rx_capacity[12:0]),
                .rx_arm_descriptor(mover_rx_descriptor),
                .rx_armed(mover_rx_armed), .rx_busy(mover_rx_busy),
                .rx_ready(rx_count != 0 && generation_ready()),
                .rx_head_beats(7'(rx_beats[rx_head])), .rx_head_bytes(rx_bytes[rx_head]),
                .rx_head_token(rx_token[rx_head]), .rx_head_generation(rx_generation[rx_head]),
                .rx_read_enable(mover_rx_read_enable), .rx_read_beat(mover_rx_read_beat),
                .rx_read_data(rx_memory_read_data), .rx_pop(mover_rx_pop),
                .rx_event(mover_rx_event), .rx_event_result(mover_rx_event_result),
                .tx_pull(mover_tx_pull_success), .tx_pull_address(mover_tx_address),
                .tx_pull_completion(mover_tx_completion), .tx_pull_bytes(held_wdata[12:0]),
                .tx_pull_data_bytes(MOVER_SHORT_PULL != 0 && held_wdata[31:24] != 0 &&
                                    {held_wdata[30:24], 6'd0} < held_wdata[12:0] ?
                                    {held_wdata[30:24], 6'd0} : held_wdata[12:0]),
                .tx_pull_id(held_wdata[16 +: STREAM_ID_BITS]),
                .tx_pending(mover_tx_pending), .tx_busy(mover_tx_busy),
                .tx_accept(mover_tx_accept),
                .tx_space(tx_count != QUEUE_DEPTH), .tx_token(tx_stage_token),
                .tx_write_enable(mover_tx_write_enable), .tx_write_beat(mover_tx_write_beat),
                .tx_write_bytes(mover_tx_write_bytes), .tx_write_data(mover_tx_write_data),
                .tx_commit(mover_tx_commit),
                .tx_event(mover_tx_event), .tx_event_result(mover_tx_event_result),
                .m_axi_awaddr(m_axi_mover_awaddr), .m_axi_awlen(m_axi_mover_awlen),
                .m_axi_awsize(m_axi_mover_awsize), .m_axi_awburst(m_axi_mover_awburst),
                .m_axi_awcache(m_axi_mover_awcache), .m_axi_awprot(m_axi_mover_awprot),
                .m_axi_awvalid(m_axi_mover_awvalid), .m_axi_awready(m_axi_mover_awready),
                .m_axi_wdata(m_axi_mover_wdata), .m_axi_wstrb(m_axi_mover_wstrb),
                .m_axi_wlast(m_axi_mover_wlast), .m_axi_wvalid(m_axi_mover_wvalid),
                .m_axi_wready(m_axi_mover_wready),
                .m_axi_bresp(m_axi_mover_bresp), .m_axi_bvalid(m_axi_mover_bvalid),
                .m_axi_bready(m_axi_mover_bready),
                .m_axi_araddr(m_axi_mover_araddr), .m_axi_arlen(m_axi_mover_arlen),
                .m_axi_arsize(m_axi_mover_arsize), .m_axi_arburst(m_axi_mover_arburst),
                .m_axi_arcache(m_axi_mover_arcache), .m_axi_arprot(m_axi_mover_arprot),
                .m_axi_arvalid(m_axi_mover_arvalid), .m_axi_arready(m_axi_mover_arready),
                .m_axi_rdata(m_axi_mover_rdata), .m_axi_rresp(m_axi_mover_rresp),
                .m_axi_rlast(m_axi_mover_rlast), .m_axi_rvalid(m_axi_mover_rvalid),
                .m_axi_rready(m_axi_mover_rready)
            );
        end else begin : gen_no_mover
            assign mover_rx_armed = 1'b0;
            assign mover_rx_busy = 1'b0;
            assign mover_rx_read_enable = 1'b0;
            assign mover_rx_read_beat = '0;
            assign mover_rx_pop = 1'b0;
            assign mover_rx_event = 1'b0;
            assign mover_rx_event_result = '0;
            assign mover_tx_pending = 1'b0;
            assign mover_tx_busy = 1'b0;
            assign mover_tx_accept = 1'b0;
            assign mover_tx_write_enable = 1'b0;
            assign mover_tx_write_beat = '0;
            assign mover_tx_write_bytes = '0;
            assign mover_tx_write_data = '0;
            assign mover_tx_commit = 1'b0;
            assign mover_tx_event = 1'b0;
            assign mover_tx_event_result = '0;
            assign m_axi_mover_awaddr = '0;
            assign m_axi_mover_awlen = '0;
            assign m_axi_mover_awsize = '0;
            assign m_axi_mover_awburst = '0;
            assign m_axi_mover_awcache = '0;
            assign m_axi_mover_awprot = '0;
            assign m_axi_mover_awvalid = 1'b0;
            assign m_axi_mover_wdata = '0;
            assign m_axi_mover_wstrb = '0;
            assign m_axi_mover_wlast = 1'b0;
            assign m_axi_mover_wvalid = 1'b0;
            assign m_axi_mover_bready = 1'b1;
            assign m_axi_mover_araddr = '0;
            assign m_axi_mover_arlen = '0;
            assign m_axi_mover_arsize = '0;
            assign m_axi_mover_arburst = '0;
            assign m_axi_mover_arcache = '0;
            assign m_axi_mover_arprot = '0;
            assign m_axi_mover_arvalid = 1'b0;
            assign m_axi_mover_rready = 1'b1;
        end
    endgenerate

`ifndef SYNTHESIS
    initial begin
        assert(STREAM_DATA_BITS == 512);
        assert(KEEP_BITS == 64);
        assert(STREAM_ID_BITS == 6);
        assert(GENERATION_BITS == 32);
        assert(MMIO_DATA_BITS == 64);
        assert(MAX_PACKET_BEATS > 0 && MAX_PACKET_BEATS <= 64);
        assert(QUEUE_DEPTH > 0);
        assert((QUEUE_DEPTH & (QUEUE_DEPTH - 1)) == 0);
        assert(MMIO_TIMEOUT_CYCLES > 1);
    end

    property stable_response_stream;
        @(posedge aclk) disable iff (!aresetn || provider_abort)
        m_axis_response_tvalid && !m_axis_response_tready |=>
            m_axis_response_tvalid && $stable({m_axis_response_tdata, m_axis_response_tkeep,
                                               m_axis_response_tid, m_axis_response_tlast,
                                               m_axis_response_generation});
    endproperty
    assert property(stable_response_stream);

    property stable_write_response;
        @(posedge aclk) disable iff (!aresetn)
        s_axi_bvalid && !s_axi_bready |=> s_axi_bvalid && $stable(s_axi_bresp);
    endproperty
    assert property(stable_write_response);

    property stable_read_response;
        @(posedge aclk) disable iff (!aresetn)
        s_axi_rvalid && !s_axi_rready |=> s_axi_rvalid && $stable({s_axi_rdata, s_axi_rresp});
    endproperty
    assert property(stable_read_response);
`endif

endmodule

/* verilator lint_off DECLFILENAME */
module r5_packet_byte_memory #(
    parameter integer DATA_BYTES = 73,
    parameter integer ADDR_BITS = 8
) (
    input  logic                    clk,
    input  logic                    write_enable,
    input  logic [ADDR_BITS-1:0]    write_address,
    input  logic [DATA_BYTES-1:0]   write_bytes,
    input  logic [DATA_BYTES*8-1:0] write_data,
    input  logic                    read_enable,
    input  logic [ADDR_BITS-1:0]    read_address,
    output logic [DATA_BYTES*8-1:0] read_data
);
    localparam integer DEPTH = 1 << ADDR_BITS;
    (* ram_style = "block" *) logic [DATA_BYTES*8-1:0] memory [0:DEPTH-1];

    always_ff @(posedge clk) begin
        if (write_enable) begin
            for (integer byte_index = 0; byte_index < DATA_BYTES; byte_index++) begin
                if (write_bytes[byte_index])
                    memory[write_address][byte_index*8 +: 8] <=
                        write_data[byte_index*8 +: 8];
            end
        end
        if (read_enable)
            read_data <= memory[read_address];
    end
endmodule
/* verilator lint_on DECLFILENAME */
