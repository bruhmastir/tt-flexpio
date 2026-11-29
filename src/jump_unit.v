`default_nettype none

// Jump-condition unit: decides whether a JMPA / JMPB is taken.
// Comparisons live here, not in the ALU, so the ALU stays purely arithmetic.
//
//  cond | JMPB (a vs b)     | JMPA (a, bit n = bit_index)
//  -----+-------------------+----------------------------
//   00  | a == b            | a == 0
//   01  | a != b            | a != 0
//   10  | a <  b (unsigned) | a[n] == 1
//   11  | a >= b (unsigned) | a[n] == 0

module jump_unit (
    input  wire       jmp_a,      // JMPA: single-register test
    input  wire       jmp_b,      // JMPB: two-register compare
    input  wire [1:0] cond,       // Condition select (instr[1:0])
    input  wire [2:0] bit_index,  // JMPA bit index (instr[4:2])
    input  wire [7:0] a,          // rd_data1 (Reg 1)
    input  wire [7:0] b,          // rd_data2 (Reg 2, JMPB only)
    output reg        take        // 1 = conditional jump taken
);

    wire bit_n = a[bit_index];

    always @(*) begin
        take = 1'b0;
        if (jmp_b) begin
            case (cond)
                2'b00: take = (a == b);
                2'b01: take = (a != b);
                2'b10: take = (a <  b);
                2'b11: take = (a >= b);
            endcase
        end else if (jmp_a) begin
            case (cond)
                2'b00: take = (a == 8'd0);
                2'b01: take = (a != 8'd0);
                2'b10: take =  bit_n;
                2'b11: take = ~bit_n;
            endcase
        end
    end

endmodule
