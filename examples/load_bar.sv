// SPDX-License-Identifier: MIT

// An example, not part of the engine: the picture of a progress bar, for the time a core spends reading its own file.
// The Analogue Pocket draws a bar only for files it sends by itself. This makes a whole video signal, so it works while
// the machine is held in reset; switch your video output from it to the machine's when the load ends.
//
// One pixel every CLKS_PER_PIXEL clocks. hblank and vblank are low for the picture. progress is 0 to 255, and may come
// from another clock: it is taken once a frame, after two flops, and a frame with a mixed value only misplaces the bar's
// end by some pixels.
module load_bar #(
    parameter int CLKS_PER_PIXEL = 8,
    parameter int WIDTH = 320,  H_TOTAL = 384,
    parameter int HEIGHT = 224, V_TOTAL = 264,
    parameter int BAR_X = 60, BAR_Y = 109, BAR_H = 6,   // the bar is 200 pixels wide: BAR_X = (WIDTH - 200) / 2
    parameter logic [23:0] BACK = 24'h000000, TRACK = 24'h303030, FILL = 24'hFFFFFF
) (
    input             clk,
    input       [7:0] progress,
    output reg        ce_pix = 0,       // one clock a pixel; the rest is steady between two of them
    output reg  [7:0] r = 0, g = 0, b = 0,
    output reg        hs = 0, vs = 0,   // positive
    output reg        hblank = 1, vblank = 1
);

localparam int BAR_W = 200;

reg [$clog2(CLKS_PER_PIXEL)-1:0] n = 0;
reg [$clog2(H_TOTAL)-1:0]        x = 0;
reg [$clog2(V_TOTAL)-1:0]        y = 0;
reg  [7:0] p1 = 0, p2 = 0;
reg [15:0] len = 0;             // progress * 200 / 256, in pixels: bits 15:8

wire last_x = int'(x) == H_TOTAL - 1;
wire in_y   = int'(y) >= BAR_Y && int'(y) < BAR_Y + BAR_H;
wire in_x   = int'(x) >= BAR_X && int'(x) < BAR_X + BAR_W;
wire full   = int'(x) < BAR_X + int'(len[15:8]) + (p2 == 8'hFF ? 1 : 0);     // 255 fills it

always @(posedge clk) begin
    p1     <= progress;
    ce_pix <= 0;
    n      <= int'(n) == CLKS_PER_PIXEL - 1 ? '0 : n + 1'd1;
    if (n == 0) begin
        ce_pix <= 1;
        x      <= last_x ? '0 : x + 1'd1;
        if (last_x) begin
            y <= int'(y) == V_TOTAL - 1 ? '0 : y + 1'd1;
            if (int'(y) == V_TOTAL - 1) begin
                p2  <= p1;
                len <= 16'(p1) * 8'(BAR_W);
            end
        end
        hblank <= int'(x) >= WIDTH;
        vblank <= int'(y) >= HEIGHT;
        hs     <= int'(x) >= WIDTH + 16 && int'(x) < WIDTH + 44;
        vs     <= int'(y) >= HEIGHT + 16 && int'(y) < HEIGHT + 24;
        {r, g, b} <= in_y && in_x ? (full ? FILL : TRACK) : BACK;
    end
end

endmodule
