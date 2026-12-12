// SPDX-License-Identifier: MIT

// millielz_apf with the real engine. The host writes the pieces as bridge words, one every wclk clocks (88 on the Pocket),
// after a latency; a slow 16-bit memory answers the ring after 0 to mlat clocks; the sink takes the output at random
// (excl: one byte in 6). Every output byte is compared. Checkers: the memory's handshake (req held
// to the ack, low the clock after), no word read that was not written, none overwritten before it was read, with excl
// no access while the output is not drained or runs, and the FIFO's peak. vectors.txt is made by prepare.py.
`timescale 1ns/1ps
module tb_millielz_apf #(parameter PIECE_LW = 19, RING_LW = 21, LEN_W = 27);
    localparam int MAXF = 5_100_000;
    localparam int RW   = 1 << (RING_LW - 1);
    localparam bit TINY = RING_LW < 20;

    reg clk = 0;
    always #6.734 clk = ~clk;

    reg         start = 0, abort = 0, excl = 0, hold = 0, rd_ack = 0, rd_done = 0, host_wr = 0, mem_ack = 0, out_ready = 0;
    reg  [31:0] offset = 0, stored = 0, host_data = 0;
    reg  [LEN_W-1:0] length = 0;
    reg   [2:0] rd_err = 0;
    reg  [RING_LW-1:2] host_at = 0;
    reg  [15:0] mem_rdata = 0;
    reg         drained = 1;
    wire        busy, done, err, rd_req, rd_wait, mem_req, mem_we, out_valid;
    wire [31:0] rd_offset, rd_length;
    wire [RING_LW-1:0] rd_at;
    wire [RING_LW-1:1] mem_addr;
    wire [15:0] mem_wdata;
    wire  [7:0] out_data;
    wire [7:0]  fifo_peak;

    millielz_apf #(.PIECE_LW(PIECE_LW), .RING_LW(RING_LW), .LEN_W(LEN_W)) dut (.*, .fifo_peak(fifo_peak[7:0]));

    reg [7:0] fb [0:MAXF-1];
    reg [7:0] eb [0:MAXF-1];
    int fsize, name_n = 0;
    string name, kind;
    int vexcl, wclk, hlat, mlat, voff, vstored, vlen;
    int checked = 0, fails = 0, nv = 0, reads = 0, fail_nth = 0, peak = 0, maxover = 0;
    string cfg;

    task automatic fail(input string what);
        $display("%%Error: %s: %s", name, what);
        fails++;
    endtask

    // ---- The host ----
    int off, len, at;
    initial forever begin
        @(posedge clk);
        if (rd_req) begin
            off = int'(rd_offset); len = int'(rd_length); at = int'(rd_at);
            rd_ack <= 1;
            @(posedge clk);
            rd_ack <= 0;
            reads++;
            repeat ($urandom % (hlat + 1)) @(posedge clk);
            if (reads == fail_nth) begin
                rd_err <= 1;
            end else if (off + len > fsize) begin
                rd_err <= 2;
            end else begin
                for (int i = 0; i < len; i += 4) begin
                    host_wr   <= 1;
                    host_at   <= (RING_LW-2)'((at + i) >> 2);
                    host_data <= {fb[off + i], fb[off + i + 1], fb[off + i + 2], fb[off + i + 3]};
                    @(posedge clk);
                    host_wr <= 0;
                    repeat (wclk - 1) @(posedge clk);
                end
            end
            rd_done <= 1;
            @(posedge clk);
            rd_done <= 0;
            rd_err  <= 0;
        end
    end

    // ---- The memory ----
    reg [15:0] mem [0:RW-1];
    bit written [0:RW-1];
    bit unread  [0:RW-1];
    int m_cnt = 0, m_gap = 0;
    bit m_busy = 0;
    int accesses = 0;
    always @(posedge clk) begin
        mem_ack <= 0;
        if (m_gap > 0) begin
            m_gap--;
            if (m_gap == 0 && mem_req) fail("mem_req still high the second clock after the ack");
        end else if (m_busy) begin
            if (!mem_req) begin fail("mem_req dropped before the ack"); m_busy = 0; end
            else if (m_cnt == 0) begin
                accesses++;
                if (mem_we) begin
                    if (unread[mem_addr]) fail($sformatf("ring word %0d overwritten before it was read", mem_addr));
                    mem[mem_addr] = mem_wdata;
                    written[mem_addr] = 1;
                    unread[mem_addr] = 1;
                end else begin
                    if (!written[mem_addr]) fail($sformatf("ring word %0d read before it was written", mem_addr));
                    unread[mem_addr] = 0;
                    mem_rdata <= mem[mem_addr];
                end
                mem_ack <= 1;
                m_busy = 0;
                m_gap = 2;
            end else m_cnt--;
        end else if (mem_req) begin
            m_busy = 1;
            m_cnt = mlat == 0 ? 0 : $urandom % (mlat + 1);
        end
    end

    // ---- The sink and the checkers ----
    int outn = 0, since = 0, pace = 0;
    bit fire;
    always @(posedge clk) begin
        fire = out_valid && out_ready;
        if (fire) begin
            if (kind == "zero") begin
                if (out_data !== 8'd0) fail($sformatf("byte %0d is %02x, want 0", outn, out_data));
                else checked++;
            end else if (kind == "ok") begin
                if (outn >= vlen) fail($sformatf("byte %0d past the end", outn));
                else if (out_data !== eb[outn]) fail($sformatf("byte %0d is %02x, want %02x", outn, out_data, eb[outn]));
                else checked++;
            end
            outn++;
            since <= 0;
        end else if (since < 100000) since <= since + 1;
        drained <= since >= 256 && !fire;
        pace <= pace == 5 ? 0 : pace + 1;
        out_ready <= vexcl ? pace == 0 : ($urandom % 4) != 0;
        if (vexcl && mem_req) begin
            if (!drained) fail("a memory access while the output was not drained");
            if (fire) fail("output taken during a memory access");
        end
        if (fifo_peak > peak) peak = fifo_peak;
    end

    task automatic run_vector;
        int fd, clks, limit, rest;
        string path;
        longint t0;
        begin
            fd = $fopen({name, ".bin"}, "rb");
            fsize = $fread(fb, fd);
            $fclose(fd);
            if (kind == "ok") begin
                fd = $fopen({name, ".exp"}, "rb");
                void'($fread(eb, fd));
                $fclose(fd);
            end
            for (int i = 0; i < RW; i++) begin written[i] = 0; unread[i] = 0; end
            outn = 0; reads = 0; since = 0;
            fail_nth = name.substr(0, 5) == "failrd" ? 2 : 0;
            excl = vexcl[0];
            offset = voff; stored = vstored; length = LEN_W'(vlen);
            repeat (4) @(posedge clk);
            start <= 1;
            @(posedge clk);
            start <= 0;
            repeat (3) @(posedge clk);
            clks = 3;
            limit = 40 * (vstored / 4 + 1) * wclk / 10 + vlen * 60 + 3_000_000 + 40 * hlat;
            while (!done && clks < limit) begin @(posedge clk); clks++; end
            if (!done) fail($sformatf("no done in %0d clocks", clks));
            // an error must stop everything: nothing more asked for, no memory use, busy low
            rest = accesses;
            repeat (3000) @(posedge clk);
            if (busy) fail("busy after done");
            if (rd_req || mem_req || accesses != rest) fail("activity after done");
            if (kind == "err") begin
                if (!err) fail("no err");
            end else begin
                if (err) fail("err");
                if (outn != vlen) fail($sformatf("%0d bytes, want %0d", outn, vlen));
            end
            if (kind != "err" && vlen > 0 && vexcl[0] == 0 && mem_req) fail("mem busy");
            if (kind != "err" && int'(dut.taken) - vstored > maxover) maxover = int'(dut.taken) - vstored;
            nv++;
            $display("millielz_apf: %-8s excl %0d: %9d stored, %9d out, %10d clocks%s, %0d host reads, %0d memory accesses",
                     name, vexcl, vstored, outn, clks, kind == "err" ? " (err)" : "", reads, accesses);
        end
    endtask

    int vfd;
    initial begin
        void'($urandom(7));
        vfd = $fopen("vectors.txt", "r");
        if (vfd == 0) $fatal(1, "no vectors.txt");
        while ($fscanf(vfd, "%s %s %d %d %d %d %d %d %d %s\n", name, cfg, vexcl, wclk, hlat, mlat, voff, vstored, vlen, kind) == 10) begin
            if (cfg == "B" || (cfg == "T" && TINY) || (cfg == "D" && !TINY)) run_vector;
            accesses = 0;
        end
        $display("millielz_apf: %0d vectors, %0d bytes compared, FIFO peak %0d of %0d words, the engine took at most %0d bytes past the stored size",
                 nv, checked, peak, 128, maxover);
        if (fails != 0 || nv == 0 || checked == 0) $fatal(1, "millielz_apf: %0d failures", fails);
        if (peak >= 128) $fatal(1, "millielz_apf: the FIFO filled");
        $finish;
    end
endmodule
