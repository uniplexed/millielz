// SPDX-License-Identifier: MIT
//
// MillieLZ's decoder for CD audio, one sector of 2,352 bytes at a time. The format is model/millielz_audio.py's
// encode(), for a coded sector only (silence and raw sectors are the caller's): a stream
// of 16-bit words, bits LSB first. 2 bits of stereo mode (0 left/right, 1 left/side, 2 side/right, side = left - right);
// per channel 2 bits of order, 4 bits of k and the first sample; then for the other 587 frames, channel 0 then 1, a
// residual as Rice(k) (ones, a zero, k low bits LSB first) or CAP ones and 16 bits. Its zigzag decodes to a residual
// that enters integrator stage min(order, i + 1) and runs down to stage 0, the sample.
//
// Everything is bit serial: one bit a clock, one 16-bit adder for the integrators and one add/subtract for the stereo
// mode. out_data is a sample word, left then right per frame, 1,176 words; done stays high once the last is taken.

module millielz_audio (
	input             clk,
	input             reset,			// high between sectors
	input      [15:0] in_data,
	input             in_valid,
	output            in_ready,
	output reg [15:0] out_data,
	output reg        out_valid,
	input             out_ready,
	output            done
);
	localparam [4:0] CAP = 24;

	reg [15:0] sh;					// input word, next bit in [0]
	reg  [4:0] have;				// bits left in sh
	reg [15:0] r, qs;				// bits read LSB first; Rice quotient shifted left once per low bit
	reg  [3:0] j, n;				// bit index of a field, its width - 1
	reg  [4:0] q;					// ones counted
	reg  [2:0] field;				// header field
	reg  [1:0] mode, ord[2], warm, t;
	reg  [3:0] k[2];
	reg [15:0] s[2][3];				// integrator stages per channel
	reg [15:0] res;					// residual of the current sample, then the stage above the one updated
	reg        ch, w;				// channel being decoded; output word of the frame
	reg  [9:0] frame;

	typedef enum logic [2:0] {S_HDR, S_ONES, S_BITS, S_INT, S_OUT, S_DONE} state_t;
	state_t st;

	assign in_ready = !reset && have == 0;
	wire   bit_ok   = have != 0;
	wire   b        = sh[0];
	wire   eat      = bit_ok && (st == S_HDR || st == S_ONES || st == S_BITS);
	assign done     = st == S_DONE && !out_valid;

	wire [1:0]  top  = ord[ch] < warm ? ord[ch] : warm;
	wire [15:0] sum  = s[ch][t] + res;
	wire [15:0] c0   = s[0][0], c1 = s[1][0];
	wire [15:0] word = !w ? (mode == 2 ? c0 + c1 : c0) : (mode == 1 ? c0 - c1 : c1);
	wire [15:0] u    = q == CAP ? r : qs | r;

	// the bit of r that this clock reads
	wire [15:0] r_next = r | (16'(b) << j);

	always @(posedge clk) begin
		if (in_valid && in_ready) begin
			sh <= in_data;
			have <= 5'd16;
		end else if (eat) begin
			sh <= sh >> 1;
			have <= have - 5'd1;
		end
		if (out_valid && out_ready) out_valid <= 0;

		case (st)
			// mode, then per channel order, k, first sample: fields of 2, 2, 4, 16, 2, 4, 16 bits
			S_HDR: if (bit_ok) begin
				r <= r_next;
				j <= j + 4'd1;
				if (j == n) begin
					r <= 0;
					j <= 0;
					field <= field + 3'd1;
					case (field)
						0: mode <= r_next[1:0];
						1: ord[0] <= r_next[1:0];
						2: k[0] <= r_next[3:0];
						3: s[0][0] <= r_next;
						4: ord[1] <= r_next[1:0];
						5: k[1] <= r_next[3:0];
						default: s[1][0] <= r_next;
					endcase
					case (field)
						0, 3: n <= 4'd1;
						1, 4: n <= 4'd3;
						default: n <= 4'd15;
					endcase
					if (field == 6) begin
						st <= S_OUT;
						w <= 0;
					end
				end
			end
			S_ONES: if (bit_ok) begin
				if (b && q != CAP - 1) q <= q + 5'd1;
				else begin
					if (b) q <= CAP;
					qs <= 16'(q);
					n <= b ? 4'd15 : k[ch] - 4'd1;
					if (!b && k[ch] == 0) begin
						res <= {1'b0, q[4:1]} ^ {16{q[0]}};
						t <= top == 0 ? 2'd0 : top - 2'd1;
						st <= S_INT;
					end else st <= S_BITS;
				end
			end
			S_BITS: if (bit_ok) begin
				r <= r_next;
				j <= j + 4'd1;
				if (q != CAP) qs <= qs << 1;
				if (j == n) begin
					res <= ((q == CAP ? r_next : (qs << 1) | r_next) >> 1) ^ {16{r_next[0]}};
					t <= top == 0 ? 2'd0 : top - 2'd1;
					st <= S_INT;
				end
			end
			// stage top - 1 takes the residual, each lower stage the new value of the one above it; order 0 sets stage 0
			S_INT: begin
				s[ch][t] <= top == 0 ? res : sum;
				res <= sum;					// the stage just updated feeds the one below
				if (t == 0 || top == 0) begin
					r <= 0;
					j <= 0;
					q <= 0;
					ch <= !ch;
					if (ch) begin
						w <= 0;
						st <= S_OUT;
						if (warm != 3) warm <= warm + 2'd1;
					end else st <= S_ONES;
				end else t <= t - 2'd1;
			end
			S_OUT: if (!out_valid || out_ready) begin
				out_data <= word;
				out_valid <= 1;
				w <= !w;
				if (w) begin
					frame <= frame + 10'd1;
					st <= frame == 587 ? S_DONE : S_ONES;
				end
			end
			default: ;
		endcase

		if (reset) begin
			st <= S_HDR;
			have <= 0;
			out_valid <= 0;
			r <= 0;
			j <= 0;
			n <= 4'd1;
			q <= 0;
			field <= 0;
			ch <= 0;
			frame <= 0;
			warm <= 2'd2;
			for (int c = 0; c < 2; c++) begin
				s[c][1] <= 0;
				s[c][2] <= 0;
			end
		end
	end
endmodule
