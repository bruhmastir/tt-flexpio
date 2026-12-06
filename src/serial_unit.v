`default_nettype none

// ============================================================================
// Module: serial_unit
// Description:
//   Serial shifter unit for executing OUT_S (serial transmit) and IN_S (serial
//   receive) instructions with configurable bit rate (RATE), bit count (1..8),
//   bit order (LSB-first or MSB-first), and optional serial clock output on
//   pin (target_pin + 1). Stalls the CPU core for the duration of a transfer
//   and overrides pin outputs via alt_sel/alt_out/alt_oe while shifting.
//
// Timing:
//   Each OUT_S / IN_S transfer takes (count * N + 2) clock cycles:
//     - 1 setup (arrival) cycle to load the shift register and assert stall
//     - (count * N) active cycles to shift/sample bits (sample & SCK high at
//       mid = floor(N / 2))
//     - 1 done cycle to release stall and commit rx_data for IN_S
// ============================================================================
module serial_unit (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        halt,
    input  wire        restart,

    // Rate configuration
    input  wire        is_rate,
    input  wire [15:0] rate_val,

    // Instruction decode & data inputs
    input  wire        is_out_s,
    input  wire        is_in_s,
    input  wire [2:0]  target_pin,
    input  wire [2:0]  bit_count,   // 3'b000 = 8 bits
    input  wire [1:0]  flags,       // flags[0]: MSB first, flags[1]: clock enable
    input  wire [7:0]  tx_data,
    input  wire [7:0]  pins,

    // Status, data, and pin override outputs
    output wire        stall,
    output wire        busy,
    output wire [15:0] rate_m1_o,   // N - 1, for the WAIT timeout prescaler (stall_unit.v)
    output wire [7:0]  rx_data,
    output reg  [7:0]  alt_sel,
    output reg  [7:0]  alt_out,
    output reg  [7:0]  alt_oe
);

    // Flag definitions
    wire msb_first = flags[0];
    wire clk_en    = flags[1];

    // Effective bit count (000 -> 8) and right/left alignment shift amount
    wire [3:0] eff_count  = (bit_count == 3'd0) ? 4'd8 : {1'b0, bit_count};
    wire [3:0] align_sh   = 4'd8 - eff_count;

    // State registers
    reg [15:0] rate_m1;     // N - 1 (reset 0 -> N = 1)
    reg [15:0] period_cnt;
    reg [3:0]  bits_left;
    reg [7:0]  tx_sh;
    reg [7:0]  rx_sh;
    reg        active;
    reg        done;

    // Midpoint calculation: floor(N / 2) = floor((rate_m1 + 1) / 2)
    // Using 17-bit addition prevents overflow when rate_m1 == 16'hFFFF (N = 65536 -> mid = 32768)
    wire [16:0] n_full = {1'b0, rate_m1} + 17'd1;
    wire [15:0] mid    = n_full[16:1];

    wire is_serial = is_out_s || is_in_s;

    // Sequential state machine
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rate_m1    <= 16'd0;
            period_cnt <= 16'd0;
            bits_left  <= 4'd0;
            tx_sh      <= 8'd0;
            rx_sh      <= 8'd0;
            active     <= 1'b0;
            done       <= 1'b0;
        end else if (restart) begin
            active     <= 1'b0;
            done       <= 1'b0;
        end else if (!halt) begin
            if (is_rate) begin
                rate_m1 <= rate_val - 16'd1;
            end else if (is_serial && !active && !done) begin
                // Arrival (setup) cycle
                active     <= 1'b1;
                period_cnt <= 16'd0;
                bits_left  <= eff_count;
                tx_sh      <= msb_first ? (tx_data << align_sh) : tx_data;
                rx_sh      <= 8'd0;
            end else if (active) begin
                // Sample at mid = floor(N / 2)
                if (period_cnt == mid) begin
                    if (msb_first)
                        rx_sh <= {rx_sh[6:0], pins[target_pin]};
                    else
                        rx_sh <= {pins[target_pin], rx_sh[7:1]};
                end

                // End of bit period (period_cnt == rate_m1)
                if (period_cnt == rate_m1) begin
                    period_cnt <= 16'd0;
                    tx_sh      <= msb_first ? {tx_sh[6:0], 1'b0} : {1'b0, tx_sh[7:1]};

                    if (bits_left == 4'd1) begin
                        active <= 1'b0;
                        done   <= 1'b1;
                    end else begin
                        bits_left <= bits_left - 4'd1;
                    end
                end else begin
                    period_cnt <= period_cnt + 16'd1;
                end
            end else if (done) begin
                // Done cycle: release stall and clear done
                done <= 1'b0;
            end
        end
    end

    // Status and received data outputs
    assign stall   = is_serial && !done;
    assign busy    = active;
    assign rate_m1_o = rate_m1;
    assign rx_data = msb_first ? rx_sh : (rx_sh >> align_sh);

    // Pin override outputs (active only during shift cycles)
    wire       data_bit = msb_first ? tx_sh[7] : tx_sh[0];
    wire       clk_bit  = (period_cnt >= mid);
    // OUT_S clocks the pin above the data pin, IN_S the pin below, so MOSI = p, SCK = p+1, MISO = p+2
	// share one clock pin (4-wire SPI, half duplex). Both wrap around 0..7.
	wire [2:0] clk_pin  = is_in_s ? target_pin - 3'd1 : target_pin + 3'd1;

    always @(*) begin
        alt_sel = 8'd0;
        alt_out = 8'd0;
        alt_oe  = 8'd0;

        if (active) begin
            if (is_out_s) begin
                alt_sel[target_pin] = 1'b1;
                alt_oe[target_pin]  = 1'b1;
                alt_out[target_pin] = data_bit;
            end

            if (clk_en) begin
                alt_sel[clk_pin] = 1'b1;
                alt_oe[clk_pin]  = 1'b1;
                alt_out[clk_pin] = clk_bit;
            end
        end
    end

endmodule
