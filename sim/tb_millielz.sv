// SPDX-License-Identifier: MIT

// rtl/millielz.sv against model/millielz.py (vectors from prepare.py). Each vector runs a job: reset, then its
// input fed with in_valid low on a random quarter of the clocks and its output taken with out_ready low on another,
// both seeded. A decode past the stream's end is fed zeros; a code gets in_end once its last byte is in. kind 0
// compares every output byte and the count, 1 needs err, 2 only needs done. Every job must end within 4,000,000
// clocks. A vector with stall 0 runs with in_valid and out_ready always high and prints clocks per input byte.
`timescale 1ns/1ps
module tb_millielz;
    localparam int MAXB = 1 << 18;

    reg clk = 0;
    always #10 clk = ~clk;

    reg         reset = 1, dec = 1, in_valid = 0, in_end = 0, out_ready = 0;
    reg  [23:0] length = 0;
    reg   [7:0] in_data = 0;
    wire        in_ready, out_valid, done, err;
    wire  [7:0] out_data;

    millielz dut (.*);

    reg [7:0] src  [0:MAXB-1];
    reg [7:0] want [0:MAXB-1];

    int fd, nv = 0, checked = 0, fails = 0;
    int isdec, in_len, out_len, kind, stall, k, o, clks;
    string name;
    bit fire_in, fire_out;
    reg [7:0] saved;

    task automatic fail(input string what);
        $display("%%Error: %s: %s", name, what);
        fails++;
    endtask

    task automatic run_vector;
        $readmemh({name, "_in.hex"}, src);
        $readmemh({name, "_out.hex"}, want);
        reset = 1;
        dec = isdec[0];
        length = 24'(out_len);
        in_valid = 0;
        out_ready = 0;
        in_end = 0;
        repeat (3) @(negedge clk);
        reset = 0;
        k = 0;
        o = 0;
        clks = 0;
        fire_in = 0;
        fire_out = 0;
        forever begin
            @(negedge clk);
            if (fire_in) k++;
            if (fire_out) begin
                if (kind == 0) begin
                    if (o >= out_len) fail($sformatf("byte %0d past the end", o));
                    else if (saved !== want[o]) fail($sformatf("byte %0d is %02x, want %02x", o, saved, want[o]));
                    else checked++;
                end
                o++;
            end
            if (done || clks == 4000000) break;
            clks++;
            in_valid  = !stall || ($urandom % 4) != 0;
            in_data   = k < in_len ? src[k] : 8'd0;
            in_end    = !isdec[0] && k >= in_len;
            out_ready = !stall || ($urandom % 4) != 0;
            #1;
            fire_in  = in_valid && in_ready;
            fire_out = out_valid && out_ready;
            saved    = out_data;
        end
        if (!done) fail("no done");
        else if (kind == 1 && !err) fail("no err");
        else if (kind == 0 && err) fail("err");
        else if (kind == 0 && o != out_len) fail($sformatf("%0d bytes, want %0d", o, out_len));
        if (!stall && in_len != 0)
            $display("millielz: %s %s %0d bytes in %0d clocks, %0d.%02d clocks per input byte", name,
                     isdec[0] ? "decode" : "code", in_len, clks, clks / in_len, (clks % in_len) * 100 / in_len);
        nv++;
    endtask

    // +raw=FILE +stream=FILE: code FILE with no stalls, every output byte against the stream file, and print the clocks
    // per raw byte (paths from the repository root)
    task automatic run_file(input string raw, input string strm);
        int fr, fs, ch, n;
        fr = $fopen(raw, "rb");
        fs = $fopen(strm, "rb");
        if (fr == 0 || fs == 0) $fatal(1, "millielz: cannot open %s or %s", raw, strm);
        name = raw;
        reset = 1;
        dec = 0;
        in_end = 0;
        repeat (3) @(negedge clk);
        reset = 0;
        n = 0;
        clks = 0;
        ch = $fgetc(fr);
        forever begin
            @(negedge clk);
            if (fire_in) begin
                n++;
                ch = $fgetc(fr);
            end
            if (fire_out) begin
                if (saved !== 8'($fgetc(fs))) fail($sformatf("stream byte %0d differs", o));
                else checked++;
                o++;
            end
            if (done) break;
            clks++;
            in_valid  = ch >= 0;
            in_data   = 8'(ch);
            in_end    = ch < 0;
            out_ready = 1;
            #1;
            fire_in  = in_valid && in_ready;
            fire_out = out_valid && out_ready;
            saved    = out_data;
        end
        if ($fgetc(fs) >= 0) fail("the stream file is longer");
        $display("millielz: %s %0d bytes in %0d clocks, %0d.%02d clocks per raw byte, %0d stream bytes", raw, n, clks,
                 clks / n, (clks % n) * 100 / n, o);
        nv++;
    endtask

    initial begin
        string raw, strm;
        void'($urandom(1));
        if ($value$plusargs("raw=%s", raw) && $value$plusargs("stream=%s", strm)) begin
            o = 0;
            fire_in = 0;
            fire_out = 0;
            run_file(raw, strm);
            if (fails != 0 || checked == 0) $fatal(1, "millielz: %0d failures", fails);
            $finish;
        end
        fd = $fopen("vectors.txt", "r");
        if (fd == 0) $fatal(1, "no vectors.txt");
        while ($fscanf(fd, "%s %d %d %d %d %d\n", name, isdec, in_len, out_len, kind, stall) == 6) run_vector;
        $display("millielz: %0d vectors, %0d bytes checked", nv, checked);
        if (fails != 0 || nv == 0 || checked == 0) $fatal(1, "millielz: %0d failures", fails);
        $finish;
    end
endmodule
