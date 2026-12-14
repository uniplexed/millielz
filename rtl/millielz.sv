// SPDX-License-Identifier: MIT

// MillieLZ, an LZMA coder and decoder for small FPGAs: raw LZMA1 with lc = lp = pb = 0 and a 4 KB dictionary, no end
// mark, as Python's lzma and model/millielz.py (its reference) read and write it. One job at a time, set by dec while reset is high and
// started when reset falls: a decode makes length bytes from a stream; a code turns bytes into a stream, ending once
// in_end is high and every byte is in.
//
// One sequencer walks LZMA's bit model in both directions. Each step is one bit: decoding, the range coder gives it;
// coding, the token being coded does (obit), and the coder spends it. Either way the sequencer moves on that bit, so the
// two directions share every state of the walk. Decoding, a bit takes 3 clocks: the probability is read (RD),
// multiplied with the range (MUL), then the range, the code and the probability are updated (UPD). Coding it takes 2:
// the bit is known beforehand, so the walk moves on while it is multiplied and the next probability is read during the
// update (no two bits in a row share one). Before a bit, a range under 2^24 is normalised: decoding takes one input
// byte; coding shifts low out (SH, RUN).
//
// The probabilities, 11 bits from 1,024 with shift 5, in one M10K table of 2,048 (cleared after reset, 2,048 clocks):
//   0x000-0x2FF  literal: m (1-255); after a match, while the bits follow the byte at the last distance, 0x100 +
//                0x100 * that byte's bit + m
//   0x300-0x3FF  distance slot: 0x300 + 64 * min(length - 2, 3) + m (1-63)
//   0x400-0x5FF  match length, 0x600-0x7FF repeat length: +0 choice, +1 choice 2, +8 + m low (1-7), +16 + m middle
//                (1-7), +256 + m high (1-255)
//   0x421-0x492  distance bits of slots 4 to 13: 0x420 + ((2 | slot & 1) << fb) - slot + m, fb = slot / 2 - 1
//   0x4A0-0x4AF  distance align bits: 0x4A0 + m (1-15)
//   0x620-0x67B  0x620 + 16 * kind + state: kind 0 is match, 1 is repeat, 2 repeat 0, 3 repeat 1, 4 repeat 2, 5 repeat
//                0 long
// The window, 4,096 bytes in M10K, holds the output (decoding) or the input (coding).
//
// A decode ends with err, and makes no more bytes, at a distance past the bytes made so far or past the dictionary.
//
// Coding gives model/millielz.py's encode() byte for byte. Its tokens come from a small match finder: a hash of
// the next 3 bytes into 1,024 entries of 12-bit positions (cleared after reset), one candidate compared byte by byte,
// greedy, LOOK bytes ahead at most; then the last distance is compared too, and wins with 2 bytes or more when it is at
// most one byte shorter. A token is a match from 3 bytes, or 2 at the last distance. Literals, matches and long repeats
// of the last distance are all the coder sends. The finder is its own state machine (f): it looks for the next token
// while the walk codes the last one, and hands it over once the walk is idle. Coding, rep0 is the finder's.
module millielz #(
    parameter LEN_W = 24            // bits of length: 17 reaches 128 KB, 27 reaches 128 MB
) (
    input             clk,
    input             reset,        // high between jobs; a job starts when it falls
    input             dec,          // 1 decode, 0 code; steady from reset's fall to done
    input [LEN_W-1:0] length,       // decode: bytes to produce
    input       [7:0] in_data,
    input             in_valid,
    output            in_ready,
    input             in_end,       // code: no more input; held until done
    output      [7:0] out_data,
    output            out_valid,
    input             out_ready,
    output            done,         // stays high until reset
    output            err           // decode: bad distance; stays high until reset, done rises with it
);

typedef enum logic [5:0] {
    Q_CLR, Q_INIT, Q_TOP, Q_LOUT, Q_CR, Q_CW, Q_DONE, Q_ERR, Q_IDLE, Q_FLUSH,
    PH_ISM, PH_ISREP, PH_G0, PH_R0L, PH_G1, PH_G2, PH_LC, PH_LC2, PH_LT, PH_LIT, PH_SLOT, PH_SPEC, PH_DIR, PH_ALIGN
} q_t;
typedef enum logic [2:0] {BE_RD, BE_MUL, BE_UPD, BE_SH, BE_RUN} be_t;
// The finder, coding only: it looks for the next token while the walk codes the last one
typedef enum logic [3:0] {F_WAIT, F_H1, F_H2, F_H3, F_H4, F_CA, F_CB, F_RS, F_TOK, F_END} f_t;

localparam logic [10:0] A_SLOT = 11'h300, A_ML = 11'h400, A_RL = 11'h600, A_SPEC = 11'h420, A_ALIGN = 11'h4A0,
                        A_ST = 11'h620;
localparam logic  [6:0] LOOK = 7'd64;
localparam logic [11:0] MAXD = 12'd4018;    // 4,096 - LOOK - 14: a candidate's bytes are never under the lookahead

q_t  q = Q_CLR;
be_t be = BE_RD;
f_t  f = F_WAIT;
wire bitph = q >= PH_ISM;

// Range coder. cl is the code (decoding, bits 31:0) or low (coding, 33 bits)
reg  [31:0] range = 0, bound = 0;
reg  [32:0] cl = 0;
reg  [10:0] p = 0;
reg  [10:0] clr = 0;
reg   [2:0] icnt = 0;

// The walk
reg   [3:0] st = 0;                 // LZMA's state, 0 to 11
reg  [12:0] rep0 = 0, rep1 = 0, rep2 = 0, rep3 = 0;
reg   [8:0] m = 0;                  // tree node
reg   [3:0] i = 0;                  // bit of a tree
reg   [7:0] tv = 0;                 // decoding: the literal made
reg   [7:0] mb = 0;                 // the byte at the last distance, for a literal after a match
reg         offs = 0;               // that byte's bits still followed
reg         lsel = 0;               // 0 match length, 1 repeat length
reg   [1:0] lk = 0;                 // length tree: 0 low, 1 middle, 2 high
reg   [1:0] ls = 0;                 // length state for the slot, min(length - 2, 3)
reg   [8:0] len = 0;
reg   [3:0] fb = 0;                 // a slot's distance bits under its top two
reg   [3:0] idx = 0;                // distance bit
reg   [6:0] spec_off = 0;
reg  [11:0] d = 0;                  // distance - 1

// The output (decoding)
reg  [11:0] wp = 0;
reg [LEN_W-1:0] left = 0;           // bytes still to make
reg  [12:0] mk = 0;                 // bytes made, held at 4,096: a distance must be at most this

// Coding: the coder's byte out
reg   [7:0] cache = 0;
reg  [23:0] pend = 0;               // cache and the 0xFF bytes behind it, waiting for a carry
reg         shr = 0;                // the shift normalises: the range moves too
reg   [2:0] fl = 0;                 // shifts of the flush

// Coding: the finder. rep0 is the last distance
reg  [11:0] pos = 0, wr = 0;
reg         full = 0;                           // MAXD bytes coded: candidates as far as MAXD
reg   [6:0] av = 0;                             // bytes ahead at the token
reg   [7:0] b0 = 0, b1 = 0, ca = 0;
reg   [9:0] hreg = 0;
reg  [11:0] c = 0, backh = 0;
reg   [7:0] fmb = 0;
reg  [10:0] ctx_w = 0;
reg         b_w = 0, dir_w = 0, tok_rep = 0;
reg   [6:0] cm = 0, mh = 0, r = 0;
reg         first = 0, cmp_rep = 0, tok_match = 0;
wire [11:0] avail = wr - pos;

// ---- Probabilities ----
reg [10:0] ctx;
wire [10:0] a_len = lsel ? A_RL : A_ML;
always_comb
    case (q)
        Q_IDLE, PH_ISM: ctx = A_ST + 11'(st);
        PH_ISREP: ctx = A_ST + 11'd16 + 11'(st);
        PH_G0:    ctx = A_ST + 11'd32 + 11'(st);
        PH_G1:    ctx = A_ST + 11'd48 + 11'(st);
        PH_G2:    ctx = A_ST + 11'd64 + 11'(st);
        PH_R0L:   ctx = A_ST + 11'd80 + 11'(st);
        PH_LIT:   ctx = offs ? {1'b0, mb[7], ~mb[7], m[7:0]} : {3'd0, m[7:0]};
        PH_LC:    ctx = a_len;
        PH_LC2:   ctx = a_len + 11'd1;
        PH_LT:    ctx = a_len + (lk == 2'd2 ? 11'd256 : lk == 2'd1 ? 11'd16 : 11'd8) + 11'(m);
        PH_SLOT:  ctx = {A_SLOT[10:8], ls, m[5:0]};
        PH_SPEC:  ctx = A_SPEC + 11'(spec_off) + 11'(m[4:0]);
        default:  ctx = A_ALIGN + 11'(m[3:0]);
    endcase

// Coding: the bit the token gives at each step
function automatic [5:0] slot_of(input [11:0] x);
    int n;
    n = 0;
    for (int k = 0; k < 12; k++) if (x[k]) n = k;
    return x < 12'd4 ? 6'(x) : 6'(2 * n) + 6'(x[n - 1]);
endfunction

// Where a slot's distance-bit probabilities start, ((2 | slot & 1) << fb) - slot, slots 4 to 13
function automatic [6:0] spec_of(input [3:0] s);
    case (s)
        4'd4:  return 7'd0;
        4'd5:  return 7'd1;
        4'd6:  return 7'd2;
        4'd7:  return 7'd5;
        4'd8:  return 7'd8;
        4'd9:  return 7'd15;
        4'd10: return 7'd22;
        4'd11: return 7'd37;
        4'd12: return 7'd52;
        default: return 7'd83;
    endcase
endfunction

reg obit;
always_comb
    case (q)
        PH_ISM:                    obit = tok_match;
        PH_ISREP:                  obit = tok_rep;
        PH_R0L:                    obit = 1'b1;
        PH_G0, PH_G1, PH_G2:       obit = 1'b0;
        PH_LC:                     obit = len >= 9'd10;
        PH_LC2:                    obit = len >= 9'd18;
        PH_LIT, PH_LT, PH_SLOT:    obit = tv[7];
        default:                   obit = d[idx];
    endcase

wire [32:0] as    = cl + ({1'b0, bound} ^ {33{dec}}) + 33'(dec);    // decoding code - bound, coding low + bound
wire        ge    = !as[32];
wire        b     = dec ? ge : obit;                    // the walk's bit
wire        bu    = dec ? ge : b_w;                     // the update's: coding, the walk has moved on by then
wire        diru  = dec ? q == PH_DIR : dir_w;
wire [10:0] p_new = bu ? p - (p >> 5) : p + 11'((12'd2048 - {1'b0, p}) >> 5);
wire        p_we  = q == Q_CLR || (be == BE_UPD && !diru);
wire [31:0] rn    = diru || !bu ? bound : range - bound;

(* ramstyle = "M10K, no_rw_check" *) reg [10:0] probs [0:2047];
always @(posedge clk) begin
    if (p_we) probs[q == Q_CLR ? clr : dec ? ctx : ctx_w] <= q == Q_CLR ? 11'd1024 : p_new;
    p <= probs[ctx];
end

wire [31:0] mul = range[31:11] * p;

// ---- Window ----
reg   [7:0] win_q;
reg  [11:0] w_rb, w_ro;
wire [11:0] w_ra = w_rb + w_ro;
wire        take = !dec && !reset && q != Q_CLR && !in_end && avail < 12'(LOOK);    // coding: an input byte
wire        w_we = dec ? (q == Q_LOUT || q == Q_CW) && out_ready : in_valid && take;
wire  [7:0] w_wd = !dec ? in_data : q == Q_LOUT ? tv : win_q;
always_comb begin
    w_rb = dec ? wp : f == F_CA ? c : pos;
    w_ro = -rep0[11:0];
    if (!dec)
        case (f)
            F_WAIT:     w_ro = 0;
            F_H1:       w_ro = 12'd1;
            F_H2:       w_ro = 12'd2;
            F_CA, F_CB: w_ro = 12'(cm) + 12'(f == F_CA && !first);
            default:    ;
        endcase
end

(* ramstyle = "M10K, no_rw_check" *) reg [7:0] win [0:4095];
always @(posedge clk) begin
    if (w_we) win[dec ? wp : wr] <= w_wd;
    win_q <= win[w_ra];
end

// ---- Hash (coding) ----
reg  [11:0] head_q;
wire  [9:0] hash = {b0, 2'b00} ^ {1'b0, b1, 1'b0} ^ {2'b00, win_q};
(* ramstyle = "M10K, no_rw_check" *) reg [11:0] head [0:1023];
always @(posedge clk) begin
    if (q == Q_CLR) head[clr[9:0]] <= 0;
    else if (!dec && f == F_H4) head[hreg] <= pos;
    head_q <= head[hash];
end

// ---- Ports ----
wire emit = !dec && ((be == BE_SH && (cl[32] || cl[31:24] != 8'hFF)) || be == BE_RUN);
assign in_ready  = dec ? !reset && (q == Q_INIT || (bitph && be == BE_RD && range[31:24] == 0)) : take;
assign out_valid = dec ? q == Q_LOUT || q == Q_CW : emit;
assign out_data  = !dec ? (be == BE_SH ? cache : 8'hFF) + 8'(cl[32]) : q == Q_LOUT ? tv : win_q;
assign done      = q == Q_DONE || q == Q_ERR;
assign err       = q == Q_ERR;

// ---- Values at the end of a walk ----
wire  [5:0] sv   = {m[4:0], b};                         // slot
wire  [3:0] sfb  = 4'(sv[5:1]) - 4'd1;
wire [11:0] sbase = 12'({1'b1, sv[0]}) << sfb;
wire  [8:0] lnew = 9'd2 + (lk == 2'd2 ? 9'd16 + 9'({m[6:0], b}) : lk == 2'd1 ? 9'd8 + 9'({m[1:0], b}) : 9'({m[1:0], b}));
wire [11:0] dn   = d | (12'(b) << idx);
wire [11:0] dfin = q == PH_SLOT ? 12'(sv) : dn;
wire [12:0] rdist = 13'(dfin) + 13'd1;

// Coding: the token from the two compares
wire        use_rep = r >= 7'd2 && 8'(r) + 8'd1 >= 8'(mh);
wire  [6:0] tm      = use_rep ? r : mh;
wire [11:0] tb      = use_rep ? rep0[11:0] : backh;
wire        tmatch  = tm >= 7'd3 || (tm == 7'd2 && 13'(tb) == rep0);
wire [11:0] dcand   = pos - head_q;
wire        cmp_end = win_q != ca || cm + 7'd1 == av;      // Q_CA: the compare stops here
wire  [6:0] cm_len  = win_q != ca ? cm : cm + 7'd1;

always @(posedge clk) begin
    // Coding: the coder's shifts out of low, for a normalisation or the flush
    if (be == BE_SH) begin
        if (cl[32] || cl[31:24] != 8'hFF) begin
            if (out_ready) begin
                if (pend == 24'd1) begin
                    cache <= cl[31:24];
                    cl    <= {1'b0, cl[23:0], 8'd0};
                    if (shr) range <= range << 8;
                    be    <= BE_RD;
                end else be <= BE_RUN;
            end
        end else begin
            pend <= pend + 1'd1;
            cl   <= {1'b0, cl[23:0], 8'd0};
            if (shr) range <= range << 8;
            be   <= BE_RD;
        end
    end else if (be == BE_RUN && out_ready) begin
        pend <= pend - 1'd1;
        if (pend == 24'd2) begin
            cache <= cl[31:24];
            cl    <= {1'b0, cl[23:0], 8'd0};
            if (shr) range <= range << 8;
            be    <= BE_RD;
        end
    end
    if (w_we && !dec) wr <= wr + 1'd1;

    // A bit's update. Coding normalises here, so that the next bit needs no clock to find out
    if (be == BE_UPD) begin
        be    <= BE_RD;
        range <= rn;
        if (bu) cl <= dec ? {1'b0, as[31:0]} : as;
        if (!dec && rn[31:24] == 0) begin
            be  <= BE_SH;
            shr <= 1;
        end
    end

    case (q)
        Q_CLR: begin
            clr <= clr + 1'd1;
            if (clr == 11'd2047) q <= dec ? Q_INIT : Q_IDLE;
        end

        // Coding: the walk waits for a token (the finder's F_TOK starts it), then for the end
        Q_IDLE: if (f == F_END && be == BE_RD) q <= Q_FLUSH;

        // Normalise, then 5 shifts
        Q_FLUSH:
            if (be == BE_RD) begin
                if (range[31:24] == 0) begin
                    be  <= BE_SH;
                    shr <= 1;
                end else if (fl != 3'd5) begin
                    be  <= BE_SH;
                    shr <= 0;
                    fl  <= fl + 1'd1;
                end else q <= Q_DONE;
            end

        // The first byte is always 0; the next four are the code
        Q_INIT: if (in_valid) begin
            cl   <= {1'b0, cl[23:0], in_data};
            icnt <= icnt + 1'd1;
            if (icnt == 3'd4) q <= Q_TOP;
        end

        Q_TOP: q <= left == 0 ? Q_DONE : PH_ISM;

        Q_LOUT: if (out_ready) begin
            wp   <= wp + 1'd1;
            left <= left - 1'd1;
            if (!mk[12]) mk <= mk + 1'd1;
            q    <= Q_TOP;
        end

        Q_CR: q <= Q_CW;
        Q_CW: if (out_ready) begin
            wp   <= wp + 1'd1;
            left <= left - 1'd1;
            if (!mk[12]) mk <= mk + 1'd1;
            len  <= len - 1'd1;
            q    <= len == 9'd1 || left == LEN_W'(1) ? Q_TOP : Q_CR;
        end

        Q_DONE, Q_ERR: ;

        default: begin  // a bit
            case (be)
                BE_RD:
                    if (range[31:24] == 0) begin
                        if (!dec) begin
                            be  <= BE_SH;
                            shr <= 1;
                        end else if (in_valid) begin
                            range <= range << 8;
                            cl    <= {1'b0, cl[23:0], in_data};
                        end
                    end else if (dec) be <= BE_MUL;
                    else begin          // coding: the probability was read while the last bit was updated
                        bound <= q == PH_DIR ? range >> 1 : mul;
                        ctx_w <= ctx;
                        b_w   <= obit;
                        dir_w <= q == PH_DIR;
                        be    <= BE_UPD;
                    end

                BE_MUL: begin
                    bound <= q == PH_DIR ? range >> 1 : mul;
                    be    <= BE_UPD;
                end

                default: ;      // BE_UPD, BE_SH, BE_RUN: above
            endcase

            // The walk moves on the bit: decoding, once it is known (UPD); coding, as it is multiplied
            if (dec ? be == BE_UPD : be == BE_RD && range[31:24] != 0) begin
                m  <= {m[7:0], b};
                i  <= i + 1'd1;
                tv <= tv << 1;
                case (q)
                    PH_ISM:
                        if (!b) begin
                            q    <= PH_LIT;
                            m    <= 9'd1;
                            i    <= 0;
                            offs <= st >= 4'd7;
                            if (dec) mb <= win_q;       // coding: both came with the token
                            tv <= tv;                   // not shifted: it holds the literal (the finder's, from the handoff)
                        end else q <= PH_ISREP;

                    PH_LIT: begin
                        if (offs && mb[7] != b) offs <= 0;
                        mb <= mb << 1;
                        if (i == 4'd7) begin
                            tv  <= {m[6:0], b};
                            st  <= st < 4'd4 ? 4'd0 : st < 4'd10 ? st - 4'd3 : st - 4'd6;
                            len <= 9'd1;
                            q   <= dec ? Q_LOUT : Q_IDLE;
                        end
                    end

                    PH_ISREP:
                        if (!b) begin
                            q    <= PH_LC;
                            lsel <= 0;
                        end else q <= PH_G0;

                    PH_G0: q <= b ? PH_G1 : PH_R0L;

                    PH_R0L:
                        if (!b) begin           // a short repeat: one byte at the last distance
                            st  <= st < 4'd7 ? 4'd9 : 4'd11;
                            len <= 9'd1;
                            q   <= rep0 > mk ? Q_ERR : Q_CR;
                        end else begin
                            q    <= PH_LC;
                            lsel <= 1;
                        end

                    PH_G1:
                        if (!b) begin
                            rep0 <= rep1;
                            rep1 <= rep0;
                            q    <= PH_LC;
                            lsel <= 1;
                        end else q <= PH_G2;

                    PH_G2: begin
                        rep0 <= b ? rep3 : rep2;
                        rep1 <= rep0;
                        rep2 <= rep1;
                        if (b) rep3 <= rep2;
                        q    <= PH_LC;
                        lsel <= 1;
                    end

                    PH_LC:
                        if (!b) begin
                            q  <= PH_LT;
                            lk <= 0;
                            m  <= 9'd1;
                            i  <= 0;
                            tv <= {len[2:0] - 3'd2, 5'd0};
                        end else q <= PH_LC2;

                    PH_LC2: begin
                        q  <= PH_LT;
                        lk <= b ? 2'd2 : 2'd1;
                        m  <= 9'd1;
                        i  <= 0;
                        tv <= b ? 8'(len - 9'd18) : {len[2:0] - 3'd2, 5'd0};
                    end

                    PH_LT:
                        if (lk == 2'd2 ? i == 4'd7 : i == 4'd2) begin
                            len <= lnew;
                            if (!lsel) begin
                                q  <= PH_SLOT;
                                ls <= lnew >= 9'd5 ? 2'd3 : 2'(lnew - 9'd2);
                                m  <= 9'd1;
                                i  <= 0;
                                tv <= {slot_of(d), 2'b00};
                            end else begin
                                st <= st < 4'd7 ? 4'd8 : 4'd11;
                                q  <= !dec ? Q_IDLE : rep0 > mk ? Q_ERR : Q_CR;
                            end
                        end

                    PH_SLOT:
                        if (i == 4'd5) begin
                            if (sv >= 6'd4) begin
                                fb <= sfb;
                                if (dec) d <= sbase;        // coding: d already holds the distance
                            end
                            if (sv >= 6'd24) q <= Q_ERR;            // past the dictionary
                            else if (sv >= 6'd14) begin
                                q   <= PH_DIR;
                                idx <= sfb - 4'd1;
                            end else if (sv >= 6'd4) begin
                                q        <= PH_SPEC;
                                idx      <= 0;
                                m        <= 9'd1;
                                spec_off <= spec_of(sv[3:0]);
                            end
                        end

                    PH_SPEC: begin
                        d   <= dn;
                        idx <= idx + 1'd1;
                    end

                    PH_DIR: begin
                        d   <= dn;
                        idx <= idx - 1'd1;
                        if (idx == 4'd4) begin
                            q   <= PH_ALIGN;
                            idx <= 0;
                            m   <= 9'd1;
                        end
                    end

                    default: begin  // PH_ALIGN
                        d   <= dn;
                        idx <= idx + 1'd1;
                    end
                endcase

                // A distance complete: slot under 4, the last bit of a slot's distance bits, or the last align bit
                if ((q == PH_SLOT && i == 4'd5 && sv < 6'd4) || (q == PH_SPEC && idx == fb - 4'd1) ||
                    (q == PH_ALIGN && idx == 4'd3)) begin
                    d    <= dfin;
                    st   <= st < 4'd7 ? 4'd7 : 4'd10;
                    if (dec) begin              // coding: the finder keeps the last distance in rep0
                        rep0 <= rdist;
                        rep1 <= rep0;
                        rep2 <= rep1;
                        rep3 <= rep2;
                    end
                    q    <= !dec ? Q_IDLE : rdist > mk ? Q_ERR : Q_CR;
                end
            end
        end
    endcase

    // Coding: the finder
    if (!dec && q != Q_CLR)
        case (f)
            F_WAIT:
                if (avail >= 12'(LOOK) || (in_end && avail != 0)) begin
                    av <= 7'(avail);
                    f  <= F_H1;
                end else if (in_end) f <= F_END;
            F_H1: begin
                b0 <= win_q;
                f  <= F_H2;
            end
            F_H2: begin
                b1 <= win_q;
                f  <= F_H3;
            end
            F_H3: begin
                hreg <= hash;
                f    <= F_H4;
            end
            F_H4: begin
                fmb   <= win_q;         // the byte at the last distance
                mh    <= 0;
                r     <= 0;
                backh <= 0;
                if (av < 7'd3) f <= F_TOK;
                else if (dcand != 0 && dcand <= (full ? MAXD : pos)) begin
                    c       <= head_q;
                    backh   <= dcand;
                    cm      <= 0;
                    first   <= 1;
                    cmp_rep <= 0;
                    f       <= F_CA;
                end else f <= F_RS;
            end

            // A compare, 2 clocks a byte: F_CA asks for the candidate's byte and checks the last pair, F_CB asks for ours
            F_CA:
                if (first) begin
                    first <= 0;
                    f     <= F_CB;
                end else if (cmp_end) begin
                    if (cmp_rep) begin
                        r <= cm_len;
                        f <= F_TOK;
                    end else begin
                        mh <= cm_len;
                        f  <= F_RS;
                    end
                end else begin
                    cm <= cm + 1'd1;
                    f  <= F_CB;
                end
            F_CB: begin
                ca <= win_q;
                f  <= F_CA;
            end

            // The last distance: the candidate's own when they are the same
            F_RS:
                if (rep0 == 0) f <= F_TOK;
                else if (13'(backh) == rep0) begin
                    r <= mh;
                    f <= F_TOK;
                end else begin
                    c       <= w_ra;            // pos - rep0
                    cm      <= 0;
                    first   <= 1;
                    cmp_rep <= 1;
                    f       <= F_CA;
                end

            // The token goes to the walk once the last one is coded; the finder moves on
            F_TOK: if (q == Q_IDLE) begin
                tok_match <= tmatch;
                tok_rep   <= 13'(tb) == rep0;
                len       <= tmatch ? 9'(tm) : 9'd1;
                d         <= tb - 12'd1;
                tv        <= b0;
                mb        <= fmb;
                if (tmatch) rep0 <= 13'(tb);
                pos       <= pos + (tmatch ? 12'(tm) : 12'd1);
                if (pos + (tmatch ? 12'(tm) : 12'd1) >= MAXD) full <= 1;
                q         <= PH_ISM;
                f         <= F_WAIT;
            end

            default: ;      // F_END
        endcase

    if (reset) begin
        q     <= Q_CLR;
        be    <= BE_RD;
        f     <= F_WAIT;
        clr   <= 0;
        icnt  <= 0;
        range <= 32'hFFFF_FFFF;
        cl    <= 0;
        st    <= 0;
        rep0  <= dec ? 13'd1 : 13'd0;       // coding: no last distance yet
        rep1  <= 13'd1;
        rep2  <= 13'd1;
        rep3  <= 13'd1;
        wp    <= 0;
        left  <= length;
        mk    <= 0;
        cache <= 0;
        pend  <= 24'd1;
        fl    <= 0;
        pos   <= 0;
        wr    <= 0;
        full  <= 0;
    end
end

endmodule
