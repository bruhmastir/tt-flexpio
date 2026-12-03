`default_nettype none

module loader #(
	parameter ADDR_W = 7
)(
	input  wire              clk,
	input  wire              rst_n,


	// From the core
	input  wire              halt,  // High if the core is halted
	input  wire              halt_rise,  // High for one cycle when the core halts

	input  wire              load,
	input  wire              load_rise,
	input  wire              load_fall,

	input  wire              strobe_edge,

	input  wire [7:0]        data_in, // Data from the host uio_sync2
	input  wire [15:0]       instr,

	
	// To instruction memory
	output wire              load_we,
	output wire [ADDR_W-1:0] load_waddr, // For writing instructions into memory when loading
	output wire [15:0]       load_wdata,
	output reg  [ADDR_W-1:0] load_raddr, // For readback of instructions
	output wire [7:0]        readback_byte
);

	// Helpers
	wire strobe = strobe_edge && halt; // Only strobe when the core is halted
	reg [7:0] hi_byte;
	reg [1:0] byte_state; // 0 = address next, 1 = high byte, 2 = low byte (write or readback)
	reg [ADDR_W-1:0] start_addr;

	assign load_we = strobe && load && (byte_state == 2'd2) && !halt_rise && !load_rise && !load_fall;

	assign load_waddr = load_raddr;
	assign load_wdata = {hi_byte, data_in};

	assign readback_byte = (byte_state == 2'd2) ? instr[7:0] : instr[15:8];

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			// Reset logic here
			load_raddr <= {ADDR_W{1'b0}};
			byte_state <= 2'b00;
			start_addr <= {ADDR_W{1'b0}};
			hi_byte <= 8'b0;
		end else begin
			// Main logic here
			if (halt_rise) begin
				if (load) begin
					byte_state <= 2'b00; // Reset byte state when loading starts
				end else begin
					byte_state <= 2'b01; // Ready to read back the high byte
					load_raddr <= start_addr; // Reset load address to start address
				end
			end else if (load_rise && halt) begin
				if (strobe) begin
					load_raddr <= data_in[ADDR_W-1:0]; // Capture load address
					start_addr <= data_in[ADDR_W-1:0]; // Capture start address
					byte_state <= 2'b01; // 0 = address next, 1 = high byte, 2 = low byte
				end else begin
					byte_state <= 2'b00; // Reset byte state if not strobing
				end
			end else if (load_fall && halt) begin
				load_raddr <= start_addr; // Reset load address to start address
				if (strobe) begin
					byte_state <= 2'd2;
				end else begin
					byte_state <= 2'd1;
				end
			end else if (strobe) begin
				if (load) begin
					case (byte_state)
						2'd0: begin
							load_raddr <= data_in[ADDR_W-1:0]; // Capture load address
							start_addr <= data_in[ADDR_W-1:0]; // Capture start address
							byte_state <= 2'd1; // 0 = address next, 1 = high byte, 2 = low byte
						end
						2'd1: begin
							hi_byte <= data_in; // Capture hi byte
							byte_state <= 2'd2; // 0 = address next, 1 = high byte, 2 = low byte
						end
						2'd2: begin
							load_raddr <= load_raddr + 1'b1; // Increment load address for next instruction
							byte_state <= 2'd1; // 0 = address next, 1 = high byte, 2 = low byte
						end
						default: begin
							byte_state <= 2'd0; // Default to waiting for address byte
						end
					endcase
				end else begin
					case (byte_state)
						2'd1: begin
							byte_state <= 2'd2;
						end
						2'd2: begin
							load_raddr <= load_raddr + 1'b1; // Increment load address for next instruction
							byte_state <= 2'd1; // 0 = address next, 1 = high byte, 2 = low byte
						end
						default: begin
							// Do nothing, stay in the current state
						end
					endcase
				end
			end
		end
	end
endmodule