// SPDX-License-Identifier: MIT

// examples/load_bar.sv: for a set of progress values, a whole frame is counted: its pixels, its lines, and the bar's
// filled and empty parts, row by row.
`timescale 1ns/1ps
module tb_load_bar;
    reg clk = 0;
    always #10 clk = ~clk;
    reg  [7:0] progress = 0;
    wire       ce_pix, hs, vs, hblank, vblank;
    wire [7:0] r, g, b;
    int fails = 0, frames = 0;

    load_bar dut (.*);

    task automatic pixel();
        do @(posedge clk); while (!ce_pix);
        #1;
    endtask

    task automatic frame(input [7:0] p, input int want);
        int shown = 0, lines = 0, total = 0, rows = 0, was_h = 1, hs_n = 0, vs_n = 0;
        progress = p;
        repeat (2) begin                    // the value is taken at the end of a frame
            while (!vblank) pixel();
            while (vblank) pixel();
        end
        while (!vblank) begin
            int fill = 0, track = 0;
            bit gap = 0;
            lines++;
            while (!hblank) begin
                if ({r, g, b} == 24'hFFFFFF) begin
                    fill++;
                    if (gap) fails++;       // the fill is one run from the left
                end
                else if ({r, g, b} == 24'h303030) begin track++; gap = 1; end
                else if ({r, g, b} != 0) fails++;
                shown++;
                pixel();
            end
            while (hblank) begin
                if ({r, g, b} != 0 && !vblank) fails++;
                hs_n += int'(hs);
                pixel();
            end
            if (fill + track != 0) begin
                rows++;
                if (fill + track != 200 || fill != want) begin
                    $display("%%Error: progress %0d: %0d filled and %0d empty, want %0d filled", p, fill, track, want);
                    fails++;
                end
            end
        end
        if (shown != 320 * 224 || lines != 224 || rows != 6 || hs_n != 28 * 224) begin
            $display("%%Error: %0d pixels, %0d lines, %0d rows of bar, %0d pixels of hs", shown, lines, rows, hs_n);
            fails++;
        end
        while (vblank) begin
            vs_n += int'(vs);
            total++;
            pixel();
        end
        if (total != 40 * 384 || vs_n != 8 * 384) begin
            $display("%%Error: %0d pixels of vblank, %0d of vs", total, vs_n);
            fails++;
        end
        frames++;
    endtask

    initial begin
        frame(0, 0);
        frame(1, 0);
        frame(64, 50);
        frame(128, 100);
        frame(254, 198);
        frame(255, 200);
        $display("load_bar: %0d frames counted", frames);
        if (fails != 0 || frames != 6) $fatal(1, "load_bar: %0d failures", fails);
        $finish;
    end
endmodule
