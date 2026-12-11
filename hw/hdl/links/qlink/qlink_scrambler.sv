/**
 * QLINK scrambler reference model: parallel self-synchronous, x^58 + x^39 + 1.
 *
 * qlink_framer_raw inlines the same transform in closed form; this module is
 * the bit-serial reference the testbenches check it against.
 *
 * Scrambling is not optional for QEC: a syndrome is mostly zeros, so an
 * unscrambled line would sit near DC through every quiet round and the CDR
 * would lose lock. Self-synchronous (state fed from the ciphertext) means the
 * two ends never exchange state; the descrambler locks within 58 bits. The cost
 * is error multiplication (one line error becomes three), which the frame CRC
 * catches either way.
 *
 * INVERT=0 scrambles, INVERT=1 descrambles.
 */
module qlink_scrambler #(
    parameter bit INVERT = 0
) (
    input  logic [31:0] d_in,
    input  logic [57:0] state_in,
    output logic [31:0] d_out,
    output logic [57:0] state_out
);
    logic [57:0] s;
    logic [31:0] o;

    always_comb begin
        s = state_in;
        for (int i = 0; i < 32; i++) begin
            // x^58 + x^39 + 1
            automatic logic fb = s[57] ^ s[38];
            o[i] = d_in[i] ^ fb;
            // Self-synchronous: the shift register is fed by the CIPHERTEXT,
            // which is d_in on the descrambling side and o on the scrambling
            // side. Getting this backwards produces a scrambler that works in
            // simulation against itself and desynchronises on real hardware
            // the first time a bit error arrives.
            s = {s[56:0], INVERT ? d_in[i] : o[i]};
        end
    end

    assign d_out    = o;
    assign state_out = s;
endmodule
