// SPDX-License-Identifier: MIT

// The reader of the general .mlcd (docs/design/mlcd.md): a core asks for a sector by number and gets its 2,352 bytes.
// One clock. It knows nothing of any console. The file is read from a host that answers file reads with words, as the
// Analogue Pocket's APF does, and the memory is 128 KB of 16-bit words that the core provides.
//
// Host: rd_req is held with rd_offset and rd_length until rd_ack; the host then writes the words of the piece, one
// host_wr each with host_at, the word's number in the piece from 0, and host_data {first byte, ..., fourth byte}, and
// pulses rd_done once, with rd_err nonzero if the read failed. It cannot be held, so window words go through a FIFO.
// Offsets are multiples of 512 and lengths multiples of 512.
//
// Memory: mem_req is held until mem_ack, which is one clock with mem_rdata, and mem_req is low the clock after. A word
// holds the byte at the even address in bits 15:8. mem_addr[16] = 0 is the window, 64 KB that hold the file bytes whose
// offset is (address mod 64 KB); 1 is the last group decoded, as the decoded bytes in order.
//
// The window holds file offsets [wlo, whi). A piece needed that it does not hold is read in steps of 32 KB, or less at the
// file's end, which the reader works out from the header: the next 32 KB
// when the piece starts inside the window and within 32 KB of its end, else 32 KB from the piece's start rounded down to
// 512. A mount drops the window, the tables and the group.
//
// A request: the index word of lba (512 words kept at a time), then by kind nothing, the file's bytes, an audio block or
// a group. A group is decoded whole by millielz into the upper half and kept until another is decoded. For profile 1 the
// group's type and stored size come from the group table (512 words kept). A stream that takes more than SLACK bytes
// past its stored size, or an error of the decoder, ends the request with err.
//
// The file's fourth byte of the magic is the profile, 0 or 1; byte 16 is not read.
//
// Outputs: err is high from the end of a request that failed until the next req or the end of a mount; busy is low then.
// A request that fails gives no byte. is_data is 1 for a sector of kind 3 and, in profile 0, of the data track; the file
// holds no more. The check bytes of types 0 and 1 are zeros. A profile 0 sector of kind 3 has zeros in bytes 0 to 11.
module millielz_cd_apf #(
    parameter AUDIO   = 1,              // 1 includes millielz_audio
    parameter FIFO_AW = 5,              // the host words wait in a FIFO of 2^FIFO_AW
    parameter SLACK   = 8               // bytes a stream may take past its stored size
) (
    input             clk,
    input             reset,
    input             mount,            // one clock
    output reg        mounted = 0,
    output reg        refused = 0,
    output     [23:0] sectors,
    input             req,              // one clock, ignored unless mounted and not busy
    input      [23:0] lba,
    output            busy,
    output reg        err = 0,
    output reg        is_data = 0,
    output      [7:0] out_data,
    output            out_valid,
    input             out_ready,
    output            out_last,
    output reg        rd_req = 0,
    output reg [31:0] rd_offset = 0,
    output reg [31:0] rd_length = 0,
    input             rd_ack,
    input             rd_done,
    input       [2:0] rd_err,
    input             host_wr,
    input      [12:0] host_at,
    input      [31:0] host_data,
    output reg        mem_req = 0,
    output reg        mem_we = 0,
    output reg [16:1] mem_addr = 0,
    output reg [15:0] mem_wdata = 0,
    input             mem_ack,
    input      [15:0] mem_rdata
);

typedef enum logic [4:0] {
    S_IDLE, S_MNTW, S_IDX, S_IDXW, S_ENT0, S_ENT1, S_ENT, S_GT, S_GTW, S_GTE0, S_GTE1, S_GTE,
    S_WIN, S_WINW, S_DEC, S_OST, S_OUT, S_ABT
} st_t;
typedef enum logic [1:0] {M_ZERO, M_RAW, M_GRP, M_AUD} mode_t;
localparam [1:0] D_HDR = 0, D_IDX = 1, D_GT = 2, D_WIN = 3;
localparam [1:0] W_FIFO = 1, W_DEC = 2, W_SRC = 3;
localparam [31:0] CHUNK = 32'd32768;
localparam [15:0] P0_STREAM = 16'd24624, STREAM_MAX = 16'd37631, CODED_MAX = 16'd2272, SECTOR = 16'd2352;

st_t   st = S_IDLE;
mode_t mode = M_ZERO;
reg        prof = 0, mnt_pend = 0;
reg [23:0] n = 0, dd = 0, lba_r = 0;
reg [31:0] ix = 0, gx = 0, fend = 0;
assign sectors = n;
assign busy = st != S_IDLE && st != S_MNTW;

// ---- The host's reads ----
reg        h_busy = 0, h_run = 0, h_fin = 0, h_er = 0, h_ign = 0;
reg  [1:0] h_dst = 0;
reg [13:0] h_cnt = 0, h_words = 0;
reg [31:0] hw [0:5];

task automatic hstart(input [31:0] off, input [31:0] len, input [1:0] dst);
    rd_req <= 1; rd_offset <= off; rd_length <= len;
    h_dst <= dst; h_cnt <= 0; h_words <= 14'(len >> 2);
    h_busy <= 1; h_run <= 0; h_fin <= 0; h_er <= 0; h_ign <= 0;
endtask

// ---- Tables, the FIFO ----
(* ramstyle = "M10K, no_rw_check" *) reg [31:0] idx_ram [0:511];
(* ramstyle = "M10K, no_rw_check" *) reg [19:0] gt_ram [0:511];
reg [31:0] idx_q = 0;
reg [19:0] gt_q = 0;
wire       h_take = host_wr && h_run && !h_ign && host_at == h_cnt[12:0] && h_cnt < h_words;
wire       idx_we = h_take && h_dst == D_IDX;
wire       gt_we  = h_take && h_dst == D_GT;
always @(posedge clk) begin
    if (idx_we) idx_ram[h_cnt[8:0]] <= host_data;
    idx_q <= idx_ram[lba_r[8:0]];
    if (gt_we) gt_ram[h_cnt[8:0]] <= {host_data[31:28], host_data[15:0]};
    gt_q <= gt_ram[lba_r[12:4]];
end

reg [31:0] fifo [0:(1 << FIFO_AW) - 1];
reg [FIFO_AW:0] fw = 0, fr = 0;
wire        fempty = fw == fr;
wire        ffull  = fw - fr == (FIFO_AW + 1)'(1 << FIFO_AW);
wire [31:0] fhead  = fifo[fr[FIFO_AW-1:0]];
wire        f_push = h_take && h_dst == D_WIN && !ffull;
always @(posedge clk) if (f_push) fifo[fw[FIFO_AW-1:0]] <= host_data;

reg  [1:0] mem_who = 0;
reg        mem_cool = 0;

// ---- The window ----
reg        win_ok = 0, idx_ok = 0, gt_ok = 0, w_ext = 0;
reg [31:0] wlo = 0, whi = 0, w_o = 0, w_base = 0;
reg [15:0] w_len = 0;
reg [31:0] w_clen = 0;
reg        w_dec = 0;
reg [14:0] idx_page = 0;
reg [10:0] gt_page = 0;
reg [14:0] wp = 0;                      // the window's next word to write
reg        wh = 0;                      // 0: the first half of the FIFO's word
wire [31:0] w_end0  = w_o + {16'd0, w_len};
wire [31:0] w_end   = w_end0 > fend ? fend : w_end0;       // bytes past the file are never needed
wire        covered = win_ok && w_o >= wlo && w_end <= whi;
wire        extend  = win_ok && w_o >= wlo && w_o < whi && w_o + CHUNK >= whi;
wire [31:0] w_clen_n = (extend ? whi : {w_o[31:9], 9'd0}) + CHUNK > fend ? fend - (extend ? whi : {w_o[31:9], 9'd0}) : CHUNK;

// ---- The group ----
reg        cache_ok = 0;
reg [19:0] cache_g = 0;
reg  [1:0] cache_t = 0, typ = 0;
reg [15:0] stored = 0;
reg [16:0] lz_len = 0, taken = 0;
reg  [1:0] ekind = 0;
reg [29:0] eoff = 0;
function automatic [11:0] kept(input [1:0] t);
    case (t)
        2'd0: kept = 12'd2052;
        2'd1: kept = 12'd2060;
        2'd2: kept = 12'd2340;
        default: kept = 12'd2352;
    endcase
endfunction

// ---- The file's end, from the header: the tables and the 37,632 zero bytes ----
wire [23:0] hn      = hw[1][23:0];
wire [24:0] hg_n    = {1'b0, hn} + 25'd15;
wire [20:0] hg      = hg_n[24:4];
wire [15:0] hi_pg   = {1'b0, hn[23:9]} + {15'd0, |hn[8:0]};
wire [12:0] hg_pg   = {1'b0, hg[20:9]} + {12'd0, |hg[8:0]};
wire [31:0] h_idxe  = hw[2] + {5'd0, hi_pg, 11'd0};
wire [31:0] h_gte   = hw[5] + {8'd0, hg_pg, 11'd0};

// ---- The byte source: bytes at sa of the window (s_up 0) or of the group (1) ----
reg        s_up = 0, bv = 0, s_pend = 0, cwv = 0;
reg [15:0] sa = 0;
reg  [7:0] bd = 0;
reg [15:0] cw = 0;
reg [16:1] cwa = 0, s_addr = 0;
reg        sen = 0;
reg [16:0] sleft = 0;                   // bytes the source may still fetch
wire       cache_hit = cwv && cwa == {s_up, sa[15:1]};
reg        take;

// ---- Decoder ----
wire        lz_reset = st != S_DEC;
wire        lz_in_valid = st == S_DEC && (taken >= {1'b0, stored} || bv);
wire  [7:0] lz_in_data = taken >= {1'b0, stored} ? 8'd0 : bd;
wire        lz_in_ready, lz_out_valid, lz_done, lz_err;
wire  [7:0] lz_out_data;
reg         dw_pend = 0, dhalf = 0;
reg   [7:0] dhold = 0;
reg  [15:0] dw_data = 0;
reg  [14:0] dwa = 0;
wire        lz_fire = lz_in_valid && lz_in_ready;
millielz #(.LEN_W(17)) lz (
    .clk, .reset(lz_reset), .dec(1'b1), .length(lz_len),
    .in_data(lz_in_data), .in_valid(lz_in_valid), .in_ready(lz_in_ready), .in_end(1'b0),
    .out_data(lz_out_data), .out_valid(lz_out_valid), .out_ready(!dw_pend), .done(lz_done), .err(lz_err)
);

// ---- Audio ----
reg         awi_h = 0, awi_v = 0, aw_v = 0, ab = 0;
reg   [7:0] awi_lo = 0;
reg  [15:0] awi_word = 0, aw = 0;
wire        a_reset = !(st == S_OUT && mode == M_AUD);
wire        a_in_ready, a_out_valid, a_done;
wire [15:0] a_out_data;
generate if (AUDIO) begin : g_audio
    millielz_audio au (
        .clk, .reset(a_reset), .in_data(awi_word), .in_valid(awi_v), .in_ready(a_in_ready),
        .out_data(a_out_data), .out_valid(a_out_valid), .out_ready(!aw_v), .done(a_done)
    );
end else begin : g_none
    assign a_in_ready = 0, a_out_valid = 0, a_done = 0, a_out_data = 0;
end endgenerate

// ---- The output ----
reg  [7:0] od = 0;
reg        ov = 0, ol = 0;
reg [11:0] oi = 0;
assign out_data  = od;
assign out_valid = ov;
assign out_last  = ol;
wire [11:0] sync_n  = prof && typ == 2'd3 ? 12'd0 : 12'd12;
wire [11:0] src_end = sync_n + kept(typ);
wire        can_load = oi != 12'd2352 && (!ov || out_ready);
reg         o_avail, o_src;
reg   [7:0] o_val;
always_comb begin
    o_avail = 1; o_src = 0; o_val = 0;
    case (mode)
        M_RAW: begin o_avail = bv; o_src = 1; o_val = bd; end
        M_GRP:
            if (oi < sync_n) o_val = prof && oi != 0 && oi != 11 ? 8'hFF : 8'd0;
            else if (oi < src_end) begin o_avail = bv; o_src = 1; o_val = bd; end
        M_AUD: begin o_avail = aw_v; o_val = ab ? aw[15:8] : aw[7:0]; end
        default: ;
    endcase
end
wire o_load = st == S_OUT && can_load && o_avail;

always_comb begin
    take = 0;
    if (st == S_DEC) take = lz_fire && taken < {1'b0, stored};
    else if (st == S_OUT) begin
        if (mode == M_AUD) take = bv && !awi_v;
        else take = o_load && o_src;
    end
end

wire [16:0] sa_grp = 17'(lba_r[3:0]) * 17'(kept(typ));
wire        aborting = mnt_pend && st != S_IDLE && st != S_MNTW && st != S_ABT;

always @(posedge clk) begin
    // ---- the host's words ----
    if (host_wr) begin
        if (h_take) begin
            h_cnt <= h_cnt + 1'd1;
            if (h_dst == D_HDR && h_cnt < 6) hw[h_cnt[2:0]] <= host_data;
            if (h_dst == D_WIN) begin
                if (ffull) h_er <= 1;
                else fw <= fw + 1'd1;
            end
        end else if (!h_ign) h_er <= 1;     // out of its place, or with no read asked for
    end
    if (rd_req && rd_ack) begin rd_req <= 0; h_run <= 1; end
    if (h_run && rd_done) begin
        h_fin <= 1;
        if (rd_err != 0) h_er <= 1;
    end
    if (h_fin) begin
        if (h_cnt != h_words) h_er <= 1;
        if (h_dst != D_WIN || (fempty && !(mem_req && mem_we))) begin
            h_run <= 0; h_fin <= 0; h_busy <= 0;
        end
    end

    // ---- the memory: one access at a time ----
    if (mem_req) begin
        if (mem_ack) begin
            mem_req <= 0;
            if (mem_addr[16] == 0 && mem_we) cwv <= 0;
            case (mem_who)
                W_FIFO: begin
                    wp <= wp + 1'd1;
                    wh <= !wh;
                    if (wh) fr <= fr + 1'd1;
                end
                W_DEC: begin dw_pend <= 0; dwa <= dwa + 1'd1; end
                default: begin cw <= mem_rdata; cwa <= mem_addr; cwv <= 1; s_pend <= 0; end
            endcase
        end
    end else if (!fempty && !mem_cool) begin
        mem_req <= 1; mem_we <= 1; mem_addr <= {1'b0, wp}; mem_wdata <= wh ? fhead[15:0] : fhead[31:16];
        mem_who <= W_FIFO;
    end else if (dw_pend && !mem_cool) begin
        mem_req <= 1; mem_we <= 1; mem_addr <= {1'b1, dwa}; mem_wdata <= dw_data;
        mem_who <= W_DEC;
    end else if (s_pend && !mem_cool) begin
        mem_req <= 1; mem_we <= 0; mem_addr <= s_addr;
        mem_who <= W_SRC;
    end
    mem_cool <= mem_req && mem_ack;

    // ---- the byte source ----
    if (sen && !bv && !s_pend && sleft != 0) begin
        if (cache_hit) begin bd <= sa[0] ? cw[7:0] : cw[15:8]; bv <= 1; sleft <= sleft - 1'd1; end
        else begin s_pend <= 1; s_addr <= {s_up, sa[15:1]}; end
    end
    if (take) begin bv <= 0; sa <= sa + 1'd1; end

    // ---- the engine's output into the group ----
    if (st == S_DEC && lz_out_valid && !dw_pend) begin
        if (dhalf) begin dw_data <= {dhold, lz_out_data}; dw_pend <= 1; end
        else dhold <= lz_out_data;
        dhalf <= !dhalf;
    end
    if (lz_fire) taken <= taken + 1'd1;

    // ---- the output stage ----
    if (ov && out_ready) ov <= 0;
    if (o_load) begin
        od <= o_val; ov <= 1; ol <= oi == 12'd2351; oi <= oi + 1'd1;
        if (mode == M_AUD) begin
            if (ab) aw_v <= 0;
            ab <= !ab;
        end
    end
    // audio's words in and out
    if (st == S_OUT && mode == M_AUD) begin
        if (take) begin
            if (awi_h) begin awi_word <= {bd, awi_lo}; awi_v <= 1; end
            else awi_lo <= bd;
            awi_h <= !awi_h;
        end
        if (awi_v && a_in_ready) awi_v <= 0;
        if (a_out_valid && !aw_v) begin aw <= a_out_data; aw_v <= 1; ab <= 0; end
    end

    // ---- the sequence ----
    if (mount) mnt_pend <= 1;
    if (aborting) begin
        sen <= 0; ov <= 0; dw_pend <= 0;
        if (h_busy) begin h_ign <= 1; st <= S_ABT; end
        else begin err <= 1; st <= S_IDLE; end
    end else case (st)
        S_IDLE: begin
            sen <= 0;
            if (mnt_pend || mount) begin
                mnt_pend <= 0; mounted <= 0; refused <= 0;
                win_ok <= 0; idx_ok <= 0; gt_ok <= 0; cache_ok <= 0;
                hstart(32'd0, 32'd512, D_HDR);
                st <= S_MNTW;
            end else if (req && mounted) begin
                lba_r <= lba; err <= 0; is_data <= 0;
                ov <= 0;
                st <= lba >= n ? S_ABT : S_IDX;
            end
        end
        S_MNTW: if (!h_busy) begin
            mounted <= 0; refused <= 1; err <= 0;
            if (!h_er && hw[0][31:8] == 24'h4D4C5A && hw[0][7:1] == 0
                && hw[1] != 0 && hw[1][31:24] == 0 && hw[2] != 0 && hw[2][10:0] == 0 && hw[2][31:30] == 0
                && (hw[0][0] ? hw[3] == 0 && hw[5] != 0 && hw[5][10:0] == 0 && hw[5][31:30] == 0
                             : hw[3] != 0 && hw[3] <= hw[1])) begin
                mounted <= 1; refused <= 0;
                prof <= hw[0][0]; n <= hw[1][23:0]; ix <= hw[2]; dd <= hw[3][23:0]; gx <= hw[5];
                fend <= (hw[0][0] && h_gte > h_idxe ? h_gte : h_idxe) + 32'd37632;
            end
            st <= S_IDLE;
        end
        S_IDX: begin
            if (idx_ok && idx_page == lba_r[23:9]) st <= S_ENT0;
            else begin
                idx_ok <= 0;
                hstart(ix + {6'd0, lba_r[23:9], 11'd0}, 32'd2048, D_IDX);
                st <= S_IDXW;
            end
        end
        S_IDXW: if (!h_busy) begin
            if (h_er) begin err <= 1; st <= S_IDLE; end
            else begin idx_ok <= 1; idx_page <= lba_r[23:9]; st <= S_ENT0; end
        end
        S_ENT0: st <= S_ENT1;
        S_ENT1: st <= S_ENT;
        S_ENT: begin
            ekind <= idx_q[31:30]; eoff <= idx_q[29:0];
            is_data <= idx_q[31:30] == 2'd3 || (!prof && lba_r < dd);
            w_dec <= 0; typ <= 0; stored <= 0;
            case (idx_q[31:30])
                2'd0: begin mode <= M_ZERO; st <= S_OST; end
                2'd1: begin
                    mode <= M_RAW; w_len <= SECTOR; st <= S_WIN;
                    w_o <= {2'd0, idx_q[29:0]} + (!prof && lba_r < dd ? 32'(lba_r[3:0]) * 32'd2352 : 32'd0);
                end
                2'd2: begin
                    if (AUDIO) begin mode <= M_AUD; w_len <= CODED_MAX; w_o <= {2'd0, idx_q[29:0]}; st <= S_WIN; end
                    else begin err <= 1; st <= S_IDLE; end
                end
                default: begin
                    mode <= M_GRP; w_o <= {2'd0, idx_q[29:0]}; w_dec <= 1;
                    if (cache_ok && cache_g == lba_r[23:4]) begin typ <= cache_t; w_dec <= 0; st <= S_OST; end
                    else if (!prof) begin stored <= P0_STREAM; w_len <= P0_STREAM; lz_len <= 17'd32832; st <= S_WIN; end
                    else st <= S_GT;
                end
            endcase
        end
        S_GT: begin
            if (gt_ok && gt_page == lba_r[23:13]) st <= S_GTE0;
            else begin
                gt_ok <= 0;
                hstart(gx + {19'd0, lba_r[23:13], 11'd0}, 32'd2048, D_GT);
                st <= S_GTW;
            end
        end
        S_GTW: if (!h_busy) begin
            if (h_er) begin err <= 1; st <= S_IDLE; end
            else begin gt_ok <= 1; gt_page <= lba_r[23:13]; st <= S_GTE0; end
        end
        S_GTE0: st <= S_GTE1;
        S_GTE1: st <= S_GTE;
        S_GTE: begin
            if (gt_q[19:18] != 0 || gt_q[15:0] == 0 || gt_q[15:0] > STREAM_MAX) begin err <= 1; st <= S_IDLE; end
            else begin
                typ <= gt_q[17:16]; stored <= gt_q[15:0]; w_len <= gt_q[15:0];
                case (gt_q[17:16])
                    2'd0: lz_len <= 17'd32832;
                    2'd1: lz_len <= 17'd32960;
                    2'd2: lz_len <= 17'd37440;
                    default: lz_len <= 17'd37632;
                endcase
                st <= S_WIN;
            end
        end
        S_WIN: begin
            if (w_o >= fend) begin err <= 1; st <= S_IDLE; end
            else if (covered) st <= w_dec ? S_DEC : S_OST;
            else begin
                w_clen <= w_clen_n;
                w_ext <= extend;
                w_base <= extend ? whi : {w_o[31:9], 9'd0};
                wp <= extend ? whi[15:1] : {w_o[15:9], 8'd0};
                wh <= 0; fw <= 0; fr <= 0;
                win_ok <= 0;
                hstart(extend ? whi : {w_o[31:9], 9'd0}, w_clen_n, D_WIN);
                st <= S_WINW;
            end
        end
        S_WINW: if (!h_busy) begin
            if (h_er) begin err <= 1; st <= S_IDLE; end
            else begin
                win_ok <= 1;
                if (w_ext) begin
                    whi <= w_base + w_clen;
                    if (whi - wlo + w_clen > 32'd65536) wlo <= whi + w_clen - 32'd65536;
                end else begin
                    wlo <= w_base; whi <= w_base + w_clen;
                end
                st <= S_WIN;
            end
        end
        S_DEC: begin
            sen <= 1;
            if (!sen) begin
                sa <= w_o[15:0]; s_up <= 0; cwv <= 0; bv <= 0; taken <= 0; dwa <= 0; dhalf <= 0; dw_pend <= 0;
                cache_ok <= 0; cache_g <= lba_r[23:4]; cache_t <= typ; sleft <= {1'b0, stored};
            end else begin
                if (lz_fire && taken >= {1'b0, stored} + 17'(SLACK) || lz_err) begin
                    err <= 1; st <= S_IDLE; sen <= 0; dw_pend <= 0;
                end else if (lz_done && !dw_pend && !dhalf) begin
                    cache_ok <= 1; sen <= 0; st <= S_OST;
                end
            end
        end
        S_OST: begin
            oi <= 0; ov <= 0; ab <= 0; aw_v <= 0; awi_h <= 0; awi_v <= 0; cwv <= 0; bv <= 0;
            if (mode == M_GRP) begin sa <= sa_grp[15:0]; s_up <= 1; end
            else begin sa <= w_o[15:0]; s_up <= 0; end
            sen <= mode == M_RAW || mode == M_GRP || mode == M_AUD;
            sleft <= mode == M_RAW ? 17'd2352 : mode == M_GRP ? {5'd0, kept(typ)} : 17'(CODED_MAX);
            st <= S_OUT;
        end
        S_OUT: if (oi == 12'd2352 && ov && out_ready) begin sen <= 0; st <= S_IDLE; end
        S_ABT: if (!h_busy) begin err <= 1; st <= S_IDLE; end
        default: st <= S_IDLE;
    endcase
    if (reset) begin
        st <= S_IDLE; mounted <= 0; refused <= 0; mnt_pend <= 0; rd_req <= 0; h_busy <= 0; h_run <= 0; h_fin <= 0;
        mem_req <= 0; err <= 0; sen <= 0; ov <= 0; win_ok <= 0; idx_ok <= 0; gt_ok <= 0; cache_ok <= 0;
        s_pend <= 0; dw_pend <= 0; mem_cool <= 0; fw <= 0; fr <= 0;
    end
end

endmodule
