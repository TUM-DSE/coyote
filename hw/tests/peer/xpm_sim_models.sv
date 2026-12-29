`timescale 1ns / 1ps

// Behavioral models of the Xilinx XPM cells used by the peer transport, for
// device-free simulation with Verilator. They model the documented port
// behavior and synchronizer latency, not the vendor implementation. Not for
// synthesis.

module xpm_cdc_single #(
    parameter int DEST_SYNC_FF = 4,
    parameter int INIT_SYNC_FF = 0,
    parameter int SIM_ASSERT_CHK = 0,
    parameter int SRC_INPUT_REG = 1
) (
    input  logic src_clk,
    input  logic src_in,
    input  logic dest_clk,
    output logic dest_out
);
    logic src_q;
    logic [DEST_SYNC_FF-1:0] sync = '0;
    always_ff @(posedge src_clk) src_q <= src_in;
    wire src_value = SRC_INPUT_REG ? src_q : src_in;
    always_ff @(posedge dest_clk) sync <= {sync[DEST_SYNC_FF-2:0], src_value};
    assign dest_out = sync[DEST_SYNC_FF-1];
endmodule

module xpm_cdc_array_single #(
    parameter int DEST_SYNC_FF = 4,
    parameter int INIT_SYNC_FF = 0,
    parameter int SIM_ASSERT_CHK = 0,
    parameter int SRC_INPUT_REG = 1,
    parameter int WIDTH = 2
) (
    input  logic             src_clk,
    input  logic [WIDTH-1:0] src_in,
    input  logic             dest_clk,
    output logic [WIDTH-1:0] dest_out
);
    logic [WIDTH-1:0] src_q;
    logic [WIDTH-1:0] sync [DEST_SYNC_FF];
    initial for (int i = 0; i < DEST_SYNC_FF; i++) sync[i] = '0;
    always_ff @(posedge src_clk) src_q <= src_in;
    wire [WIDTH-1:0] src_value = SRC_INPUT_REG ? src_q : src_in;
    always_ff @(posedge dest_clk) begin
        sync[0] <= src_value;
        for (int i = 1; i < DEST_SYNC_FF; i++) sync[i] <= sync[i-1];
    end
    assign dest_out = sync[DEST_SYNC_FF-1];
endmodule

module xpm_cdc_gray #(
    parameter int DEST_SYNC_FF = 4,
    parameter int INIT_SYNC_FF = 0,
    parameter int REG_OUTPUT = 0,
    parameter int SIM_ASSERT_CHK = 0,
    parameter int SIM_LOSSLESS_GRAY_CHK = 0,
    parameter int WIDTH = 2
) (
    input  logic             src_clk,
    input  logic [WIDTH-1:0] src_in_bin,
    input  logic             dest_clk,
    output logic [WIDTH-1:0] dest_out_bin
);
    logic [WIDTH-1:0] src_gray;
    logic [WIDTH-1:0] sync [DEST_SYNC_FF];
    logic [WIDTH-1:0] bin;
    logic [WIDTH-1:0] bin_q;
    initial begin
        src_gray = '0;
        for (int i = 0; i < DEST_SYNC_FF; i++) sync[i] = '0;
    end
    always_ff @(posedge src_clk) src_gray <= src_in_bin ^ (src_in_bin >> 1);
    always_ff @(posedge dest_clk) begin
        sync[0] <= src_gray;
        for (int i = 1; i < DEST_SYNC_FF; i++) sync[i] <= sync[i-1];
    end
    always_comb begin
        bin[WIDTH-1] = sync[DEST_SYNC_FF-1][WIDTH-1];
        for (int i = WIDTH - 2; i >= 0; i--)
            bin[i] = bin[i+1] ^ sync[DEST_SYNC_FF-1][i];
    end
    always_ff @(posedge dest_clk) bin_q <= bin;
    assign dest_out_bin = REG_OUTPUT ? bin_q : bin;
endmodule

module xpm_cdc_async_rst #(
    parameter int DEST_SYNC_FF = 4,
    parameter int INIT_SYNC_FF = 0,
    parameter int RST_ACTIVE_HIGH = 0
) (
    input  logic src_arst,
    input  logic dest_clk,
    output logic dest_arst
);
    localparam logic ACTIVE = RST_ACTIVE_HIGH ? 1'b1 : 1'b0;
    logic [DEST_SYNC_FF-1:0] sync = {DEST_SYNC_FF{ACTIVE}};
    wire asserted = (src_arst == ACTIVE);
    always_ff @(posedge dest_clk or posedge asserted) begin
        if (asserted)
            sync <= {DEST_SYNC_FF{ACTIVE}};
        else
            sync <= {sync[DEST_SYNC_FF-2:0], ~ACTIVE};
    end
    assign dest_arst = sync[DEST_SYNC_FF-1];
endmodule

// First-word-fall-through asynchronous FIFO. Pointers cross through Gray
// synchronizers, so flags and counts lag like the vendor FIFO's.
module xpm_fifo_async #(
    parameter string FIFO_MEMORY_TYPE = "auto",
    parameter int FIFO_WRITE_DEPTH = 2048,
    parameter int WRITE_DATA_WIDTH = 32,
    parameter int READ_DATA_WIDTH = 32,
    parameter string READ_MODE = "std",
    parameter int FIFO_READ_LATENCY = 1,
    parameter int CDC_SYNC_STAGES = 2,
    parameter int PROG_FULL_THRESH = 10,
    parameter int PROG_EMPTY_THRESH = 10,
    parameter int RD_DATA_COUNT_WIDTH = 1,
    parameter int WR_DATA_COUNT_WIDTH = 1,
    parameter string USE_ADV_FEATURES = "0707",
    parameter string ECC_MODE = "no_ecc",
    parameter int RELATED_CLOCKS = 0,
    parameter int SIM_ASSERT_CHK = 0,
    parameter int WAKEUP_TIME = 0,
    parameter int FULL_RESET_VALUE = 0,
    parameter int DOUT_RESET_VALUE = 0
) (
    input  logic                           rst,
    input  logic                           wr_clk,
    input  logic                           wr_en,
    input  logic [WRITE_DATA_WIDTH-1:0]    din,
    output logic                           full,
    output logic                           prog_full,
    output logic [WR_DATA_COUNT_WIDTH-1:0] wr_data_count,
    output logic                           overflow,
    output logic                           wr_rst_busy,
    output logic                           almost_full,
    output logic                           wr_ack,
    input  logic                           rd_clk,
    input  logic                           rd_en,
    output logic [READ_DATA_WIDTH-1:0]     dout,
    output logic                           empty,
    output logic [RD_DATA_COUNT_WIDTH-1:0] rd_data_count,
    output logic                           underflow,
    output logic                           rd_rst_busy,
    output logic                           prog_empty,
    output logic                           almost_empty,
    output logic                           data_valid,
    input  logic                           sleep,
    input  logic                           injectsbiterr,
    input  logic                           injectdbiterr,
    output logic                           sbiterr,
    output logic                           dbiterr
);
    localparam int AW = $clog2(FIFO_WRITE_DEPTH);
    logic [WRITE_DATA_WIDTH-1:0] mem [FIFO_WRITE_DEPTH];
    logic [AW:0] wptr = '0, rptr = '0;
    logic [AW:0] wptr_gray = '0, rptr_gray = '0;
    logic [AW:0] wptr_gray_sync [CDC_SYNC_STAGES];
    logic [AW:0] rptr_gray_sync [CDC_SYNC_STAGES];
    initial for (int i = 0; i < CDC_SYNC_STAGES; i++) begin
        wptr_gray_sync[i] = '0;
        rptr_gray_sync[i] = '0;
    end

    function automatic logic [AW:0] gray2bin(input logic [AW:0] g);
        logic [AW:0] b;
        b[AW] = g[AW];
        for (int i = AW - 1; i >= 0; i--) b[i] = b[i+1] ^ g[i];
        return b;
    endfunction

    wire [AW:0] rptr_w = gray2bin(rptr_gray_sync[CDC_SYNC_STAGES-1]);
    wire [AW:0] wptr_r = gray2bin(wptr_gray_sync[CDC_SYNC_STAGES-1]);
    wire [AW:0] wr_count = wptr - rptr_w;
    wire [AW:0] rd_count = wptr_r - rptr;

    assign full = wr_count == (AW+1)'(FIFO_WRITE_DEPTH);
    assign prog_full = wr_count >= (AW+1)'(PROG_FULL_THRESH);
    assign almost_full = wr_count >= (AW+1)'(FIFO_WRITE_DEPTH - 1);
    assign wr_data_count = WR_DATA_COUNT_WIDTH'(wr_count);
    assign wr_rst_busy = 1'b0;
    assign empty = rd_count == 0;
    assign almost_empty = rd_count <= 1;
    assign prog_empty = rd_count <= (AW+1)'(PROG_EMPTY_THRESH);
    assign rd_data_count = RD_DATA_COUNT_WIDTH'(rd_count);
    assign rd_rst_busy = 1'b0;
    assign data_valid = !empty;
    assign dout = mem[rptr[AW-1:0]];
    assign sbiterr = 1'b0;
    assign dbiterr = 1'b0;

    always_ff @(posedge wr_clk) begin
        overflow <= wr_en && full;
        wr_ack <= wr_en && !full;
        if (wr_en && !full) begin
            mem[wptr[AW-1:0]] <= din;
            wptr <= wptr + 1'b1;
            wptr_gray <= (wptr + 1'b1) ^ ((wptr + 1'b1) >> 1);
        end
        rptr_gray_sync[0] <= rptr_gray;
        for (int i = 1; i < CDC_SYNC_STAGES; i++) rptr_gray_sync[i] <= rptr_gray_sync[i-1];
    end

    always_ff @(posedge rd_clk) begin
        underflow <= rd_en && empty;
        if (rd_en && !empty) begin
            rptr <= rptr + 1'b1;
            rptr_gray <= (rptr + 1'b1) ^ ((rptr + 1'b1) >> 1);
        end
        wptr_gray_sync[0] <= wptr_gray;
        for (int i = 1; i < CDC_SYNC_STAGES; i++) wptr_gray_sync[i] <= wptr_gray_sync[i-1];
    end

    initial begin
        if (READ_MODE != "fwft")
            $fatal(1, "xpm_fifo_async model supports only READ_MODE=fwft");
        if (WRITE_DATA_WIDTH != READ_DATA_WIDTH)
            $fatal(1, "xpm_fifo_async model requires equal widths");
    end
    wire _unused = rst ^ sleep ^ injectsbiterr ^ injectdbiterr;
endmodule
