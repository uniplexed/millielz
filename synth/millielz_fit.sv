// SPDX-License-Identifier: MIT

// Size and speed trial of rtl/millielz.sv alone, every port a virtual pin
module millielz_fit (
    input         clk,
    input         reset, dec, in_valid, in_end, out_ready,
    input  [23:0] length,
    input   [7:0] in_data,
    output        in_ready, out_valid, done, err,
    output  [7:0] out_data
);
    millielz dut (.*);
endmodule
