`timescale 1ns / 1ps

// Local reset and decouple copies follow their source after a fixed delay.
module tb;
    logic aclk = 1'b0;
    always #2 aclk = ~aclk;

    logic aresetn = 1'b0;
    logic [2:0] decouple = '0;
    logic reset1, reset2, reset3;
    logic [2:0] decouple_q;

    reset_pipe #(.N_STAGES(1)) inst_reset1 (.aclk(aclk), .s_aresetn(aresetn), .m_aresetn(reset1));
    reset_pipe #(.N_STAGES(2)) inst_reset2 (.aclk(aclk), .s_aresetn(aresetn), .m_aresetn(reset2));
    reset_pipe #(.N_STAGES(3)) inst_reset3 (.aclk(aclk), .s_aresetn(aresetn), .m_aresetn(reset3));
    dcpl_copy #(.N_DCPL(3)) inst_copy (.aclk(aclk), .s_decouple(decouple), .m_decouple(decouple_q));

    logic [7:0] reset_history = '0;
    logic [2:0] decouple_history [8];

    always_ff @(posedge aclk) begin
        reset_history <= {reset_history[6:0], aresetn};
        decouple_history[0] <= decouple;
        for (int i = 1; i < 8; i++) decouple_history[i] <= decouple_history[i-1];
    end

    int cycle = 0;
    always @(posedge aclk) begin
        cycle <= cycle + 1;
        // Driven inputs change after the edge; compare after the copies settled.
        #1;
        if (cycle > 4) begin
            assert (reset1 == reset_history[0]) else $fatal(1, "1-stage reset delay");
            assert (reset2 == reset_history[1]) else $fatal(1, "2-stage reset delay");
            assert (reset3 == reset_history[2]) else $fatal(1, "3-stage reset delay");
            assert (decouple_q == decouple_history[0]) else $fatal(1, "decouple copy delay");
        end
    end

    initial begin
        // Copies start in reset / coupled before the first source edge.
        #1;
        assert (!reset1 && !reset2 && !reset3) else $fatal(1, "copies must start in reset");
        assert (decouple_q == '0) else $fatal(1, "decouple copy must start coupled");
        repeat (6) @(posedge aclk);
        for (int n = 0; n < 200; n++) begin
            @(posedge aclk);
            #0.5;
            aresetn = $urandom_range(0, 3) != 0;
            decouple = 3'($urandom);
        end
        $display("local copies: PASS");
        $finish;
    end
endmodule
