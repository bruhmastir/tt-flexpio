module instruction_memory #(
    parameter ADDR_W = 7          // 7 = 128 words, 8 = 256 words
) (
    input wire clk,
    input wire [ADDR_W-1:0] waddr,
    input wire [15:0] wdata,
    input wire we,
    input wire [ADDR_W-1:0] addr, // Address from the Program Counter
    output reg [15:0] instr       // 16-bit instruction word output
);

    // Declare an array of 2^ADDR_W words, each 16 bits wide
    reg [15:0] mem [0:(1<<ADDR_W)-1];

    `ifndef SYNTHESIS
    initial begin
        // Initialize memory to zero (NOPs / safe defaults)
        integer i;
        for (i = 0; i < (1<<ADDR_W); i = i + 1) begin
            mem[i] = 16'h0000;
        end
        
        // --- LOAD MULTI-INSTRUCTION TEST PROGRAM ---
        $readmemh("program.hex", mem);
    end
    `endif

    // Combinational read: output the instruction at the current address instantly
    always @(*) begin
        instr = mem[addr];
    end

    // Synchronous write: write data to memory on the rising edge of the clock if write enable is high
    always @(posedge clk) begin
        if (we) begin
            mem[waddr] <= wdata;
        end
    end

endmodule