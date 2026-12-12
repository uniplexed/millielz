// SPDX-License-Identifier: MIT

// Size and speed trial of rtl/millielz_cd_apf.sv with its decoders, every port a virtual pin
module millielz_cd_fit (
    input         clk, reset, mount, req, out_ready, rd_ack, rd_done, host_wr, mem_ack,
    input  [23:0] lba,
    input   [2:0] rd_err,
    input  [12:0] host_at,
    input  [31:0] host_data,
    input  [15:0] mem_rdata,
    output        mounted, refused, busy, err, is_data, out_valid, out_last, rd_req, mem_req, mem_we,
    output [23:0] sectors,
    output  [7:0] out_data,
    output [31:0] rd_offset, rd_length,
    output [16:1] mem_addr,
    output [15:0] mem_wdata
);
    millielz_cd_apf dut (.*);
endmodule
