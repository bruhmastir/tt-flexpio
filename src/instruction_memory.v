module instruction_memory #(
    parameter ADDR_W = 7          // 7 = 128 words, 8 = 256 words
) (
    input wire              clk,
    input wire [ADDR_W-1:0] waddr0,
    input wire [ADDR_W-1:0] waddr1,
    input wire [15:0]       wdata0,
    input wire [15:0]       wdata1,
    input wire              we0,
    input wire              we1,
    input wire [ADDR_W-1:0] addr0, // Address from the Program Counter 0
    input wire [ADDR_W-1:0] addr1, // Address from the Program Counter 1
    output reg [15:0]       instr0, // 16-bit instruction word output to core 0
    output reg [15:0]       instr1 // 16-bit instruction word output to core 1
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
        instr0 = mem[addr0];
        instr1 = mem[addr1];
    end

    // Synchronous write: write data to memory on the rising edge of the clock if write enable is high
    always @(posedge clk) begin
        if (we1) mem[waddr1] <= wdata1;
        if (we0) mem[waddr0] <= wdata0;
    end

endmodule