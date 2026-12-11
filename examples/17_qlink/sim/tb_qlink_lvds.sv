// tb_qlink_lvds -- behavioral LVDS link model: latency formula, only the sent bytes
// arrive (the rest reads 0), receive-window gating, a launch while busy is counted. One clk edge = one 3.2 ns beat.
`timescale 1ns/1ps
module tb_qlink_lvds;
    `include "tb_util.svh"

    logic         clk = 0, rstn, tx_start, rx_win_open;
    logic [15:0]  tx_bytes;
    logic [511:0] tx_data;
    logic         rx_valid, busy;
    logic [511:0] rx_data;
    logic [15:0]  rx_bytes;
    logic [31:0]  c_dropped, c_collide;

    logic [511:0] last_rx_data;
    logic         deliver_when_closed;
    int           n;

    qlink_phy_lvds dut (.*);

    always #1.6 clk = ~clk;                       // 3.2 ns beat
    always @(posedge clk) if (rx_valid) last_rx_data <= rx_data;

    task automatic do_reset;
        rstn = 0; tx_start = 0; rx_win_open = 1; tx_bytes = 0; tx_data = 0;
        repeat (3) @(posedge clk);
        rstn = 1; @(posedge clk);
    endtask

    // Drive one record with the window open; return beats from accept to rx_valid.
    task automatic send_timed(input [15:0] nbytes, input [511:0] data, output int beats);
        @(negedge clk);
        tx_bytes = nbytes; tx_data = data; rx_win_open = 1; tx_start = 1;
        @(posedge clk);                            // accept edge
        @(negedge clk) tx_start = 0;
        beats = 0;
        while (!rx_valid) begin @(posedge clk); beats = beats + 1; end
        @(negedge clk);
        wait (!busy);                              // let the turnaround tail finish
        @(posedge clk);
    endtask

    // Drive one record with the window closed; it must never deliver.
    task automatic send_closed(input [15:0] nbytes, input [511:0] data);
        deliver_when_closed = 0;
        @(negedge clk);
        tx_bytes = nbytes; tx_data = data; rx_win_open = 0; tx_start = 1;
        @(posedge clk);
        @(negedge clk) tx_start = 0;
        repeat (60) begin @(posedge clk); if (rx_valid) deliver_when_closed = 1; end
    endtask

    logic [511:0] d18, d50, d14, d3;
    initial begin
        d18 = {16{32'h1818_0000}} | 512'h12;
        d50 = {16{32'h5050_0000}} | 512'h34;
        d14 = {16{32'h1414_0000}} | 512'h56;
        d3  = {16{32'h0303_0000}} | 512'h78;

        do_reset();

        send_timed(16'd18, d18, n); check_u32("lat 18B", n, 32'd17);   // 5 + 12
        send_timed(16'd50, d50, n); check_u32("lat 50B", n, 32'd39);   // 5 + 34
        check    ("50B: bytes 0..49 arrive, the rest 0",
                  (last_rx_data === (d50 & ((512'd1 << 400) - 1))), 1'b1);
        send_timed(16'd14, d14, n); check_u32("lat 14B", n, 32'd15);   // 5 + 10
        check    ("14B: bytes 0..13 arrive, the rest 0",
                  (last_rx_data === (d14 & ((512'd1 << 112) - 1))), 1'b1);
        send_timed(16'd3,  d3,  n); check_u32("lat 3B boundary", n, 32'd7); // 5 + 2 exact

        send_closed(16'd50, d50);
        check    ("win closed: no deliver", deliver_when_closed, 1'b0);
        check_u32("win closed: counted",    c_dropped,           32'd1);

        // a second launch while the link is busy is lost -- and counted
        @(negedge clk) begin tx_bytes = 16'd18; tx_data = d18; rx_win_open = 1; tx_start = 1; end
        @(negedge clk) tx_start = 0;
        repeat (5) @(negedge clk);
        tx_start = 1; @(negedge clk) tx_start = 0;
        wait (!busy); @(posedge clk);
        check_u32("launch while busy: counted", c_collide, 32'd1);

        tb_finish("tb_qlink_lvds");
    end

    initial begin #100000 $display("  FAIL TIMEOUT tb_qlink_lvds"); $finish; end
endmodule
