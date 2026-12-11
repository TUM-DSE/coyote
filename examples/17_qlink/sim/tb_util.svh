// Shared check helpers for the unit testbenches. `include inside a module body.
// Any line containing FAIL makes run.sh exit non-zero.

int errors = 0;

task automatic check(input string name, input logic actual, input logic expected);
    if (actual !== expected) begin
        $display("  FAIL  %-50s got=%b exp=%b", name, actual, expected);
        errors++;
    end
endtask

task automatic check_u32(input string name,
                         input logic [31:0] actual, input logic [31:0] expected);
    if (actual !== expected) begin
        $display("  FAIL  %-50s got=%0d exp=%0d", name, actual, expected);
        errors++;
    end
endtask

task automatic check_gap(input string name,
                         input logic signed [31:0] actual,
                         input logic signed [31:0] expected);
    if (actual !== expected) begin
        $display("  FAIL  %-50s got=%0d exp=%0d", name, actual, expected);
        errors++;
    end
endtask

task automatic tb_finish(input string what);
    $display("");
    if (errors == 0) $display("PASS: %s: all checks passed", what);
    else             $display("FAIL: %s: %0d check(s) failed", what, errors);
    $finish;
endtask
