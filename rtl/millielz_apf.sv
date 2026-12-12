// SPDX-License-Identifier: MIT

// Reads a MillieLZ stream from an APF data slot and gives the data it decodes to. Knows nothing of the Neo Geo: the top
// gives the slot, the file offset, the stored size and the data size, and a memory of 2^RING_LW bytes, and gets bytes
// with a valid and ready handshake, then done, or err.
//
// The host is asked for the stream in pieces of 2^PIECE_LW bytes, each into the ring: rd_req goes high with rd_offset (the
// file offset), rd_length and rd_at (where in the ring the piece lands); the top takes it with rd_ack, and the host writes the piece as
// bridge words, which the top gives as host_wr, host_at (the word's place in the ring) and host_data {b0, b1, b2, b3};
// rd_done pulses when the host answers, with rd_err. The host cannot be held, so each word goes into a FIFO, from which it is
// written to the ring, two 16-bit words each. A piece asked for is a multiple of 512 bytes, so a stream that is not one
// is read up to its padding (the file has zeros there) and the engine gets zeros past the stored size. rd_wait is high
// from rd_req until the piece is read and all its words are in the ring: the top counts it as a command in flight.
//
// The engine (millielz, decoding only) takes its bytes from a buffer of 256 16-bit words, filled from the ring 128 words
// at a time as soon as it is half empty, and only from words already written. A piece is asked for when the ring has room:
// the bytes asked for less the bytes taken out of the ring are at most the ring.
//
// mem_*: the ring's 16-bit memory. mem_req is held until mem_ack, which is one clock with mem_rdata, and is low the clock
// after, so the top may use a handshake whose acknowledge comes late. mem_addr is the word address in the ring.
//
// excl: the memory is also the output's (its words are written by the loader to the same chip), and the loader and the mux
// do not take a second user in the middle of an access. Then the module alternates, with the output stopped whenever
// it uses the memory and drained high (what was given has been written): it fills the ring, up to what fits, with no
// piece in flight while the engine runs; the engine runs while the buffer is read in 256 words at a time, each of them
// with the output stopped and drained. hold stops every memory access that does not belong to a piece in flight.
//
// err: the engine's err, a read the host fails, a host word out of its place or a FIFO that overflowed, a piece that
// is not all there when the host answers, or an engine that takes more than SLACK bytes past the stored size. After an
// error no more is asked for, a piece in flight is waited for, and done rises. abort drops the job at once, which the top
// may do only between two commands of the host.
module millielz_apf #(
    parameter PIECE_LW = 19,            // 512 KB
    parameter RING_LW  = 21,            // 2 MB
    parameter LEN_W    = 27,
    parameter FIFO_AW  = 7,
    parameter SLACK    = 8              // bytes the engine may take past the stored size
) (
    input                 clk,
    input                 start,        // one clock; the parameters are held until done
    input                 abort,        // one clock: forget the job; only with no piece in flight
    input                 excl,         // the memory is the output's too: never use it while the output runs
    input          [31:0] offset, stored,   // where the stream is in the slot, and its bytes
    input     [LEN_W-1:0] length,       // bytes it decodes to
    output                busy, done, err,
    // data slot reads
    output reg            rd_req = 0,
    output reg     [31:0] rd_offset = 0, rd_length = 0,
    output reg [RING_LW-1:0] rd_at = 0,
    input                 rd_ack, rd_done,
    input           [2:0] rd_err,
    output                rd_wait,
    input                 host_wr,
    input   [RING_LW-1:2] host_at,
    input          [31:0] host_data,
    // 16-bit memory
    output reg            mem_req = 0,
    output reg            mem_we = 0,
    output reg [RING_LW-1:1] mem_addr = 0,
    output reg     [15:0] mem_wdata = 0,
    input                 mem_ack,
    input          [15:0] mem_rdata,
    input                 hold,
    input                 drained,
    output          [7:0] out_data,
    output                out_valid,
    input                 out_ready,
    output reg     [FIFO_AW:0] fifo_peak = 0    // for the bench: the most words the FIFO held
);

localparam [31:0] RING  = 32'd1 << RING_LW;
localparam [31:0] PIECE = 32'd1 << PIECE_LW;

reg run = 0, fin = 0, er = 0, xmode = 0;
reg [3:0] erst = 0;
wire eng_rst = !run || erst != 0 || er;
assign busy = run;
assign done = fin;
assign err  = er;

// ---- The engine and its input, from the buffer ----

wire        e_in_ready, e_out_valid, e_done, e_err;
wire  [7:0] e_in_data;
wire        e_in_valid;
reg         gate_n = 0;                 // the output is stopped (excl)
wire        gate = !gate_n;

millielz #(.LEN_W(LEN_W)) lz (
    .clk, .reset(eng_rst), .dec(1'b1), .length,
    .in_data(e_in_data), .in_valid(e_in_valid), .in_ready(e_in_ready), .in_end(1'b0),
    .out_data, .out_valid(e_out_valid), .out_ready(out_ready & gate), .done(e_done), .err(e_err)
);
assign out_valid = e_out_valid & gate;

(* ramstyle = "M10K, no_rw_check" *) reg [15:0] buf_ram [0:255];
reg   [8:0] wp_b = 0;                   // words written to the buffer
reg   [9:0] rp = 0;                     // bytes taken from it
reg  [15:0] q = 0;
reg         avail_q = 0, fresh = 0;
reg  [31:0] taken = 0;                  // bytes the engine took, the zeros past the stream too
wire  [8:0] used_w = wp_b - rp[9:1];
wire        avail  = used_w != 0;
wire        past   = taken >= stored;
wire        take   = e_in_valid & e_in_ready;
assign e_in_valid = past | (avail_q & fresh);
assign e_in_data  = past ? 8'd0 : rp[0] ? q[7:0] : q[15:8];

reg         mop = 0, mop_rd = 0;
always @(posedge clk) begin
    if (mem_ack && mop && mop_rd) buf_ram[wp_b[7:0]] <= mem_rdata;      // avail rises with wp_b, a clock after this write
    q       <= buf_ram[rp[8:1]];
    avail_q <= avail;
    fresh   <= !take;
end

// ---- The host's words: the FIFO ----

reg [31:0] fifo [0:(1 << FIFO_AW) - 1];
reg [FIFO_AW:0] fw = 0, fr = 0;
wire        fempty = fw == fr;
wire        ffull  = fw - fr == (FIFO_AW + 1)'(1 << FIFO_AW);
wire [31:0] fhead  = fifo[fr[FIFO_AW-1:0]];
reg  [31:0] hrcv = 0;                   // words the host has written
reg         inflight = 0, pd = 0;

always @(posedge clk) if (host_wr) fifo[fw[FIFO_AW-1:0]] <= host_data;

// ---- The pieces ----

reg  [31:0] asked = 0;                  // bytes asked for
reg  [31:0] wptr = 0;                   // 16-bit words written to the ring
reg  [31:0] rrd = 0;                    // 16-bit words read from it
reg         wh = 0;
reg  [8:0]  rf_left = 0;                // words left of the buffer's refill
reg         cl = 0;                     // excl: the engine's input is being refilled
reg         dec_ph = 0;                 // excl: the engine runs (0: the ring is being filled)
reg   [2:0] cage = 0;

wire [31:0] t_total  = (stored + 32'd511) & ~32'd511;
wire [31:0] left_ask = t_total - asked;
wire [31:0] plen     = left_ask < PIECE ? left_ask : PIECE;
wire [31:0] rem      = ((stored + 32'd1) >> 1) - rrd;
wire        room     = asked + plen - {rrd[30:0], 1'b0} <= RING;
wire        can_ask  = run && !er && !fin && !e_done && left_ask != 0 && !rd_req && !inflight && room && !(xmode && dec_ph);

wire  [8:0] nmax     = xmode ? 9'd256 : 9'd128;
wire  [8:0] nreq     = rem >= 32'(nmax) ? nmax : rem[8:0];
wire  [8:0] free_w   = 9'd256 - used_w;
wire        want_rf  = run && !er && rem != 0 && rf_left == 0 && !mop && free_w >= nreq && wptr - rrd >= 32'(nreq)
                       && (!xmode || dec_ph);
wire        mem_go   = run && (!hold || inflight) && (!xmode || (gate_n && cage[2] && drained));

assign rd_wait = rd_req | inflight;

always @(posedge clk) begin
    if (fw - fr > fifo_peak) fifo_peak <= fw - fr;
    if (host_wr) begin
        fw   <= fw + 1'd1;
        hrcv <= hrcv + 1'd1;
        if (!inflight || ffull || host_at != hrcv[RING_LW-3:0]) er <= 1;
    end
    if (!gate_n) cage <= 0;
    else if (!cage[2]) cage <= cage + 1'd1;
    gate_n <= xmode && (!dec_ph || cl);
    if (erst != 0) erst <= erst - 1'd1;

    // The engine's bytes
    if (take) begin
        taken <= taken + 1'd1;
        if (!past) rp <= rp + 1'd1;
        if (taken >= stored + 32'(SLACK)) er <= 1;
    end

    // The host's reads
    if (can_ask) begin
        rd_req    <= 1;
        rd_offset <= offset + asked;
        rd_length <= plen;
        rd_at     <= asked[RING_LW-1:0];
    end
    if (rd_req && rd_ack) begin
        rd_req   <= 0;
        inflight <= 1;
        pd       <= 0;
        asked    <= asked + rd_length;
    end
    if (rd_done && inflight) begin
        pd <= 1;
        if (rd_err != 0) er <= 1;
    end
    if (inflight && pd && fempty && !mop && !wh) begin
        inflight <= 0;
        pd       <= 0;
        if ({hrcv[29:0], 2'b00} != asked) er <= 1;
    end

    // The ring and the buffer: one access at a time, the host's words first
    if (mop) begin
        if (mem_ack) begin
            mem_req <= 0;
            mop     <= 0;
            if (mop_rd) begin
                wp_b   <= wp_b + 1'd1;
                rrd    <= rrd + 1'd1;
                rf_left <= rf_left - 1'd1;
                if (rf_left == 9'd1) cl <= 0;
            end else begin
                wptr <= wptr + 1'd1;
                wh   <= !wh;
                if (wh) fr <= fr + 1'd1;
            end
        end
    end else if (mem_go && !mem_req) begin
        if (!fempty) begin
            mop       <= 1;
            mop_rd    <= 0;
            mem_req   <= 1;
            mem_we    <= 1;
            mem_addr  <= wptr[RING_LW-2:0];
            mem_wdata <= wh ? fhead[15:0] : fhead[31:16];
        end else if (rf_left != 0) begin
            mop      <= 1;
            mop_rd   <= 1;
            mem_req  <= 1;
            mem_we   <= 0;
            mem_addr <= rrd[RING_LW-2:0];
        end
    end
    if (want_rf) begin
        rf_left <= nreq;
        cl      <= xmode;
    end

    // excl's phases
    if (xmode) begin
        if (!dec_ph && !inflight && !rd_req && fempty && !mop && !wh && !(left_ask != 0 && room)) dec_ph <= 1;
        if (dec_ph && used_w == 0 && {rrd[30:0], 1'b0} >= asked && left_ask != 0 && rf_left == 0 && !mop && !cl)
            dec_ph <= 0;
    end

    // The end
    if (run && !fin && (e_done || er) && !rd_req && !inflight && !mop) begin
        fin <= 1;
        run <= 0;
        if (e_err) er <= 1;
    end
    if (ffull && host_wr) er <= 1;

    if (abort) begin
        run <= 0; fin <= 0; er <= 0; inflight <= 0; pd <= 0; rd_req <= 0; mop <= 0; mem_req <= 0;
    end
    if (start) begin
        run <= 1; fin <= 0; er <= 0; xmode <= excl; erst <= 4'd8;
        asked <= 0; wptr <= 0; rrd <= 0; hrcv <= 0; fw <= 0; fr <= 0; wh <= 0;
        wp_b <= 0; rp <= 0; taken <= 0; rf_left <= 0; cl <= 0; dec_ph <= 0;
        inflight <= 0; pd <= 0; rd_req <= 0; mop <= 0; mem_req <= 0; fifo_peak <= 0;
    end
end

endmodule
