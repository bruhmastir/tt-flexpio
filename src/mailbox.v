`default_nettype none

// Mailboxes between cores (step 7, docs/design-notes.md "Mailboxes: detailed design").
//
// box[to][from] is a FIFO queue of MBOX_DEPTH (1 or 2) W-bit messages (v3: 16-bit), written only by core
// `from` (SEND) and read only by core `to` (RECV). Each core has one inbox from every other core,
// so two cores never write the same queue.
//
// Every stall and every "ok" looks only at the registered counts, so there is no combinational path
// from one core's instruction to the other core's stall. A queue can take a SEND and a RECV in the
// same cycle (count 1 with depth 2): both complete and the count stays the same.
//
// An invalid core number (the core itself, or >= NUM_CORES) makes SEND and RECV a 1-cycle NOP:
// no stall, no queue change, and RECV does not write its register (recv_wr = 0).
//
// Per-core ports are packed: core i uses bits [i*W +: W].
module mailbox #(
	parameter NUM_CORES  = 2,     // 2..8
	parameter MBOX_DEPTH = 2,     // 1 or 2
	parameter W          = 16     // message width (v3: 16-bit registers)
) (
	input  wire                   clk,
	input  wire                   rst_n,
	input  wire [NUM_CORES-1:0]   clear,       // restart of core i: empty every queue to and from i
	input  wire [NUM_CORES-1:0]   send_req,    // SEND in execute (core not halted)
	input  wire [NUM_CORES-1:0]   recv_req,    // RECV in execute (core not halted)
	input  wire [NUM_CORES*3-1:0] core_sel,    // the other core named by SEND / RECV
	input  wire [NUM_CORES*W-1:0] send_data,
	output wire [NUM_CORES-1:0]   send_stall,  // SEND waits: queue to core_sel is full
	output wire [NUM_CORES-1:0]   recv_stall,  // RECV waits: queue from core_sel is empty
	output wire [NUM_CORES-1:0]   recv_wr,     // RECV may write its register (core_sel is valid)
	output wire [NUM_CORES*W-1:0] recv_data,   // oldest message from core_sel
	output wire [NUM_CORES*8-1:0] mbox_in,     // bit k: at least one message from core k waiting
	output wire [NUM_CORES*8-1:0] mbox_out,    // bit k: my queue to core k is full
	output wire [NUM_CORES*2-1:0] in_cnt,      // status page 1 (2 cores): messages from the other core
	output wire [NUM_CORES*2-1:0] out_cnt      // status page 1 (2 cores): messages in my queue to it
`ifdef FORMAL
	,
	output wire [NUM_CORES*NUM_CORES*2-1:0] f_cnt,    // formal only (formal/mailbox_fv.sv): every
	output wire [NUM_CORES*NUM_CORES*W-1:0] f_head,   // box's count, oldest and newer message
	output wire [NUM_CORES*NUM_CORES*W-1:0] f_tail
`endif
);

	localparam NB = NUM_CORES * NUM_CORES;   // box index b = to * NUM_CORES + from (b with to == from unused)

	// Flattened per-box state: count and oldest message (box b at [b*2 +: 2] and [b*8 +: 8])
	wire [NB*2-1:0] cnt;
	wire [NB*W-1:0] head;
	wire [NB*W-1:0] tail;
`ifdef FORMAL
	assign f_cnt  = cnt;
	assign f_head = head;
	assign f_tail = tail;
`endif

	// Per-core decode of the named core
	wire [NUM_CORES-1:0] sel_ok;
	genvar i, t, f, k;
	generate
		for (i = 0; i < NUM_CORES; i = i + 1) begin : gen_sel
			wire [2:0] n = core_sel[i*3 +: 3];
			assign sel_ok[i] = (n < NUM_CORES) && (n != i);
		end
	endgenerate

	// Each box: pushed by core f when it SENDs to t, popped by core t when it RECVs from f
	generate
		for (t = 0; t < NUM_CORES; t = t + 1) begin : gen_to
			for (f = 0; f < NUM_CORES; f = f + 1) begin : gen_from
				localparam B = t * NUM_CORES + f;
				if (t == f) begin : gen_none
					assign cnt[B*2 +: 2]  = 2'd0;
					assign head[B*W +: W] = {W{1'b0}};
					assign tail[B*W +: W] = {W{1'b0}};
				end else begin : gen_box
					reg  [1:0] c;
					reg  [W-1:0] d0;  // oldest message
					reg  [W-1:0] d1;  // newer message (depth 2 only)
					wire full  = (c == MBOX_DEPTH);
					wire empty = (c == 2'd0);
					wire push  = send_req[f] && (core_sel[f*3 +: 3] == t) && !full;
					wire pop   = recv_req[t] && (core_sel[t*3 +: 3] == f) && !empty;
					wire [W-1:0] din = send_data[f*W +: W];
					// Slot the new message goes into, after this cycle's pop has moved the queue up
					wire [1:0] wslot = c - pop;

					always @(posedge clk or negedge rst_n) begin
						if (!rst_n) begin
							c  <= 2'd0;
							d0 <= {W{1'b0}};
							d1 <= {W{1'b0}};
						end else if (clear[t] || clear[f]) begin
							c  <= 2'd0;
						end else begin
							c <= c + push - pop;
							if (pop) d0 <= d1;
							if (push) begin
								if (wslot == 2'd0) d0 <= din;
								else               d1 <= din;
							end
						end
					end
					assign cnt[B*2 +: 2]  = c;
					assign head[B*W +: W] = d0;
					assign tail[B*W +: W] = d1;
				end
			end
		end
	endgenerate

	// Per-core outputs
	generate
		for (i = 0; i < NUM_CORES; i = i + 1) begin : gen_core
			wire [2:0] n   = core_sel[i*3 +: 3];
			// Queue to n (I send) and from n (I receive); an invalid n reads as box i -> i (count 0)
			wire [7:0] bto   = sel_ok[i] ? (n * NUM_CORES + i) : (i * NUM_CORES + i);
			wire [7:0] bfrom = sel_ok[i] ? (i * NUM_CORES + n) : (i * NUM_CORES + i);

			assign send_stall[i] = send_req[i] && sel_ok[i] && (cnt[bto*2 +: 2] == MBOX_DEPTH);
			assign recv_stall[i] = recv_req[i] && sel_ok[i] && (cnt[bfrom*2 +: 2] == 2'd0);
			assign recv_wr[i]    = sel_ok[i];
			assign recv_data[i*W +: W] = head[bfrom*W +: W];

			for (k = 0; k < 8; k = k + 1) begin : gen_bits
				if (k < NUM_CORES && k != i) begin : gen_real
					assign mbox_in[i*8 + k]  = (cnt[(i * NUM_CORES + k)*2 +: 2] != 2'd0);
					assign mbox_out[i*8 + k] = (cnt[(k * NUM_CORES + i)*2 +: 2] == MBOX_DEPTH);
				end else begin : gen_zero
					assign mbox_in[i*8 + k]  = 1'b0;
					assign mbox_out[i*8 + k] = 1'b0;
				end
			end

			// Status page 1 counts with "the other core" = i ^ 1 (only meaningful with 2 cores)
			localparam O = (i ^ 1) < NUM_CORES ? (i ^ 1) : i;
			assign in_cnt[i*2 +: 2]  = cnt[(i * NUM_CORES + O)*2 +: 2];
			assign out_cnt[i*2 +: 2] = cnt[(O * NUM_CORES + i)*2 +: 2];
		end
	endgenerate

endmodule
