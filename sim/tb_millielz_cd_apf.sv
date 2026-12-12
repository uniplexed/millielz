// SPDX-License-Identifier: MIT

// rtl/millielz_cd_apf.sv against model/mlcd.py (sim/prepare_cd.py makes the files). The host answers file reads with
// words, one every wclk clocks after a latency of 0 to hlat; the memory answers after 0 to mlat clocks and checks the
// handshake and that no host word lands outside the window or off the file's bytes; the sink takes the output at
// random. Every byte is compared; reports the clocks of a sector by kind, host time left out.
`timescale 1ns/1ps
module tb_millielz_cd_apf;
    localparam int MAXF = 1 << 24;
    localparam int S = 2352;

    reg clk = 0;
    always #10.4166 clk = ~clk;                         // 48 MHz

    reg         reset = 1, mount = 0, req = 0, out_ready = 0, rd_ack = 0, rd_done = 0, host_wr = 0, mem_ack = 0;
    reg  [23:0] lba = 0;
    reg   [2:0] rd_err = 0;
    reg  [12:0] host_at = 0;
    reg  [31:0] host_data = 0;
    reg  [15:0] mem_rdata = 0;
    wire        mounted, refused, busy, err, is_data, out_valid, out_last, rd_req, mem_req, mem_we;
    wire [23:0] sectors;
    wire  [7:0] out_data;
    wire [31:0] rd_offset, rd_length;
    wire [16:1] mem_addr;
    wire [15:0] mem_wdata;

    millielz_cd_apf dut (.*);

    byte unsigned fdata [0:MAXF-1];
    byte unsigned ex [0:MAXF-1];
    int foff [0:63], fsz [0:63];
    int nfiles = 0, cur = 0;
    int fails = 0, checked = 0, nreads = 0, host_total = 0;
    int wclk, hlat, mlat, opt;
    string sname;
    bit minute = 0;

    task automatic fail(input string what);
        $display("%%Error: %s: file %0d: %s", sname, cur, what);
        fails++;
        if (fails > 5) $fatal(1, "too many failures");
    endtask

    // ---- The host ----
    int  host_n = 0, fail_at = 0;
    bit  inflight = 0;
    int  w_off = 0, w_len = 0, w_file = 0;
    int  off, len, sf;
    initial forever begin
        @(posedge clk);
        if (rd_req && !inflight) begin
            off = int'(rd_offset); len = int'(rd_length); sf = cur;
            host_n++; host_total++;
            inflight = 1;
            w_off = off; w_len = len; w_file = sf;
            rd_ack <= 1;
            @(posedge clk);
            rd_ack <= 0;
            repeat ($urandom % (hlat + 1)) @(posedge clk);
            if (host_n == fail_at) begin
                rd_err <= 1;
            end else if (off < 0 || off + len > fsz[sf]) begin
                rd_err <= 2;
            end else begin
                for (int i = 0; i < len; i += 4) begin
                    host_wr   <= 1;
                    host_at   <= 13'(i >> 2);
                    host_data <= {fdata[foff[sf] + off + i], fdata[foff[sf] + off + i + 1],
                                  fdata[foff[sf] + off + i + 2], fdata[foff[sf] + off + i + 3]};
                    @(posedge clk);
                    host_wr <= 0;
                    repeat (wclk - 1) @(posedge clk);
                end
            end
            rd_done <= 1;
            @(posedge clk);
            rd_done <= 0;
            rd_err  <= 0;
            inflight = 0;
        end
    end

    // ---- The memory ----
    reg [15:0] mem [0:65535];
    bit written [0:65535];
    int m_cnt = 0, m_gap = 0;
    bit m_busy = 0;
    int wi;
    always @(posedge clk) begin
        mem_ack <= 0;
        if (m_gap > 0) begin
            m_gap--;
            if (m_gap == 0 && mem_req) fail("mem_req still high the second clock after the ack");
        end else if (m_busy) begin
            if (!mem_req) begin fail("mem_req dropped before the ack"); m_busy = 0; end
            else if (m_cnt == 0) begin
                if (mem_we) begin
                    if (dut.h_busy && dut.h_dst == 2'd3) begin
                        // a window word: in the piece, in the lower half, and the file's bytes
                        wi = ((int'(mem_addr[15:1]) - (w_off >> 1)) & 32767);
                        if (mem_addr[16]) fail($sformatf("host word written to the upper half, word %0d", mem_addr));
                        else if (wi >= 16384 || wi < 0) fail($sformatf("host word outside the piece: word %0d, piece at %0d", mem_addr, w_off));
                        else if (mem_wdata !== {fdata[foff[w_file] + w_off + 2 * wi], fdata[foff[w_file] + w_off + 2 * wi + 1]})
                            fail($sformatf("window word %0d is %04x, not the file's", mem_addr, mem_wdata));
                    end
                    else if (!mem_addr[16]) fail($sformatf("window word %0d written with no window read going on", mem_addr));
                    mem[mem_addr] = mem_wdata;
                    written[mem_addr] = 1;
                end else begin
                    if (!written[mem_addr]) fail($sformatf("word %0d read before it was written since the mount", mem_addr));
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

    // ---- The sink ----
    int  outn = 0, expp = 0, err_ok = 0;
    bit  exp_valid = 0, in_mount = 0;
    always @(posedge clk) begin
        out_ready <= ($urandom % 4) != 0;
        if (out_valid && out_ready) begin
            if (!busy) fail("a byte while not busy");
            else if (outn >= S) fail("more than 2,352 bytes");
            else begin
                if (exp_valid && out_data !== ex[expp + outn]) begin
                    fail($sformatf("byte %0d is %02x, want %02x (read %0d, lba %0d)", outn, out_data, ex[expp + outn], nreads, lba));
                    exp_valid = 0;
                end else checked++;
                if (out_last !== (outn == S - 1)) fail($sformatf("out_last wrong at byte %0d", outn));
            end
            outn++;
        end
        if (in_mount && busy) fail("busy during a mount");
    end

    // ---- Clocks ----
    longint clocks = 0, hclk = 0;
    always @(posedge clk) begin
        clocks++;
        if (rd_req || inflight) hclk++;
    end
    int  kc [0:15];
    longint ksum [0:15], kmax [0:15];

    // ---- The operations ----
    task automatic tick(input int n);
        repeat (n) @(posedge clk);
    endtask

    task automatic pulse_req(input [23:0] l);
        lba <= l; req <= 1;
        @(posedge clk);
        req <= 0;
    endtask

    task automatic do_mount(input int f, input int e);
        int t;
        in_mount = 0;
        cur = f;
        for (int i = 0; i < 65536; i++) written[i] = 0;
        mount <= 1;
        @(posedge clk);
        mount <= 0;
        tick(3);
        pulse_req(24'd7);                               // a request during a mount is ignored
        in_mount = 1;
        t = 0;
        while (!mounted && !refused && t < 6000000) begin @(posedge clk); t++; end
        in_mount = 0;
        if (t >= 6000000) fail("no answer to the mount");
        else if (e == 1 && !mounted) fail("mount refused");
        else if (e == 2 && !refused) fail("mount not refused");
        else if (e == 1 && sectors !== 24'(int'({fdata[foff[f] + 4], fdata[foff[f] + 5], fdata[foff[f] + 6], fdata[foff[f] + 7]})))
            fail("sectors");
        if (mounted && refused) fail("mounted and refused");
        tick(5);
    endtask

    // Waits for a read to end; extra requests while it runs must change nothing
    task automatic wait_end(input int limit);
        int t = 0;
        while (busy && t < limit) begin
            @(posedge clk);
            t++;
            if ($urandom % 400 == 0 && dut.st == 5'd16 && dut.oi < 2000) begin lba <= lba ^ 24'h555; req <= 1; @(posedge clk); req <= 0; t++; end
        end
        if (busy) fail($sformatf("read still busy after %0d clocks", limit));
    endtask

    task automatic do_read(input int l, input int e, input int k, input int d);
        longint t0, h0, dt;
        outn = 0; exp_valid = !e; nreads++;
        t0 = clocks; h0 = hclk;
        pulse_req(24'(l));
        tick(2);
        if (!busy && !e) fail("busy did not rise");
        wait_end(3 * (8192 * wclk + hlat) * 4 + 20000000);
        tick(2);
        if (e && !err) fail($sformatf("no err on lba %0d", l));
        if (!e && err) fail($sformatf("err on lba %0d", l));
        if (e && outn != 0) fail("bytes from a failed read");
        if (!e) begin
            if (outn != S) fail($sformatf("%0d bytes, want %0d (lba %0d)", outn, S, l));
            if (is_data !== d[0]) fail($sformatf("is_data %0d on lba %0d", is_data, l));
            expp += S;
            dt = clocks - t0 - 4 - (hclk - h0);
            kc[k]++; ksum[k] += dt;
            if (dt > kmax[k]) kmax[k] = dt;
        end
        exp_valid = 0;
    endtask

    task automatic do_mntbusy(input int l, input int f, input int e, input int x);
        outn = 0; exp_valid = 1; nreads++;
        pulse_req(24'(l));
        tick(x);
        if (!busy) fail($sformatf("the read of %0d was over before the mount at %0d clocks", l, x));
        cur = f;
        for (int i = 0; i < 65536; i++) written[i] = 0;
        mount <= 1;
        @(posedge clk);
        mount <= 0;
        tick(3);
        if (busy) begin
            // the host's read in flight has to end first
            wait_end(6000000);
        end
        if (!err) fail("a mount during a read did not end it with err");
        in_mount = 0;
        begin
            int t = 0;
            while (mounted && t < 100) begin @(posedge clk); t++; end       // the mount starts
            t = 0;
            while (!mounted && !refused && t < 6000000) begin @(posedge clk); t++; end
            if (e == 1 && !mounted) fail("remount refused");
        end
        expp += S;
        exp_valid = 0;
        tick(5);
    endtask

    task automatic run_script(input string name);
        int fd, nbytes, a, b, c, d;
        string op;
        sname = name;
        fd = $fopen({name, ".exp"}, "rb");
        void'($fread(ex, fd));
        $fclose(fd);
        expp = 0; host_n = 0; fail_at = 0;
        fd = $fopen({name, ".txt"}, "r");
        if (fd == 0) $fatal(1, "no %s.txt", name);
        while ($fscanf(fd, "%s %d %d %d %d\n", op, a, b, c, d) == 5 && op != "end") begin
            case (op)
                "mount":    do_mount(a, b);
                "read":     do_read(a, b, c, d);
                "mntbusy":  do_mntbusy(a, b, c, d);
                "failnext": begin host_n = 0; fail_at = a; end
                default:    $fatal(1, "script op %s", op);
            endcase
            if (op != "failnext" && fail_at != 0 && host_n >= fail_at) fail_at = 0;
        end
        $fclose(fd);
    endtask

    task automatic load_files;
        int fd, ff, got, at = 0;
        string name;
        fd = $fopen("files.txt", "r");
        while ($fscanf(fd, "%s\n", name) == 1) begin
            ff = $fopen(name, "rb");
            got = $fread(fdata, ff, at);
            $fclose(ff);
            foff[nfiles] = at; fsz[nfiles] = got;
            at += got; nfiles++;
        end
        $fclose(fd);
    endtask

    initial begin
        int vfd, nv = 0;
        string script, only;
        longint t0, h0;
        void'($urandom(7));
        minute = $test$plusargs("minute");
        load_files();
        repeat (10) @(posedge clk);
        reset = 0;
        repeat (10) @(posedge clk);
        vfd = $fopen("vectors.txt", "r");
        while ($fscanf(vfd, "%s %d %d %d %d\n", script, wclk, hlat, mlat, opt) == 5) begin
            if (opt == 1 && !minute) continue;
            if ($value$plusargs("script=%s", only) && only != script) continue;
            t0 = clocks; h0 = host_total;
            run_script(script);
            nv++;
            $display("cdapf: %-8s wclk %0d hlat %0d mlat %0d: %0d clocks, %0d host requests", script, wclk, hlat, mlat,
                     clocks - t0, host_total - h0);
        end
        $display("cdapf: %0d scripts, %0d reads, %0d bytes compared", nv, nreads, checked);
        for (int k = 0; k < 16; k++)
            if (kc[k]) $display("cdapf: kind %0d type %0d: %0d sectors, %0d clocks on average, %0d at most (host time left out)",
                                k / 4, k % 4, kc[k], ksum[k] / kc[k], kmax[k]);
        if (fails != 0 || nreads == 0 || checked == 0) $fatal(1, "cdapf: %0d failures", fails);
        $finish;
    end
endmodule
