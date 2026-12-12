// SPDX-License-Identifier: MIT
//
// rtl/millielz_audio.sv against model/millielz_audio.py: every coded sector of blocks.bin (prepare_audio.py) through the decoder with random
// back-pressure on both sides, each of its 1,176 words compared with pcm.bin. Prints the clocks per sector.

`timescale 1ns/1ps

module tb_millielz_audio;
	localparam int MAX = 1 << 24;

	bit clk = 0;
	always #5 clk = ~clk;

	byte unsigned blk[MAX], pcm[MAX];
	int nblk, npcm, bp, pp, len, wi, got, sectors;
	longint clocks, worst;

	logic        reset = 1, in_valid = 0, out_ready = 0;
	logic [15:0] in_data = 0;
	wire         in_ready, out_valid, done;
	wire  [15:0] out_data;

	millielz_audio dut(.clk, .reset, .in_data, .in_valid, .in_ready, .out_data, .out_valid, .out_ready, .done);

	always @(negedge clk) begin
		in_valid  <= !reset && wi < len / 2 && $urandom % 8 != 0;
		in_data   <= {blk[bp + 2 + 2 * wi + 1], blk[bp + 2 + 2 * wi]};
		out_ready <= $urandom % 4 != 0;
	end

	always @(posedge clk) begin
		if (in_valid && in_ready) wi <= wi + 1;
		if (!reset && out_valid && out_ready) begin
			if (out_data !== {pcm[pp + 2 * got + 1], pcm[pp + 2 * got]})
				$fatal(1, "sector %0d word %0d: got %04x, want %02x%02x", sectors, got, out_data,
					pcm[pp + 2 * got + 1], pcm[pp + 2 * got]);
			got <= got + 1;
		end
	end

	task automatic load(string name, ref byte unsigned mem[MAX], output int n);
		int f = $fopen(name, "rb");
		if (f == 0) $fatal(1, "cannot open %s", name);
		n = $fread(mem, f);
		$fclose(f);
	endtask

	initial begin
		longint t0;
		load("blocks.bin", blk, nblk);
		load("pcm.bin", pcm, npcm);
		while (bp < nblk) begin
			len = {blk[bp + 1], blk[bp]};
			wi = 0;
			got = 0;
			reset = 1;
			repeat (2) @(posedge clk);
			reset = 0;
			t0 = clocks;
			wait (done);
			@(posedge clk);
			if (got != 1176) $fatal(1, "sector %0d: %0d words", sectors, got);
			if (clocks - t0 > worst) worst = clocks - t0;
			bp += 2 + len;
			pp += 2352;
			sectors++;
		end
		if (pp != npcm) $fatal(1, "%0d of %0d PCM bytes compared", pp, npcm);
		$display("%0d sectors ok, worst %0d clocks a sector with back-pressure", sectors, worst);
		$finish;
	end

	always @(posedge clk) clocks++;

	initial begin
		#20s $fatal(1, "timeout at sector %0d word %0d", sectors, got);
	end
endmodule
