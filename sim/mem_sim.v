// ============================================================================
// mem_sim.v —— 仿真用指令/数据存储器模型（异步读, 同步写）
//
// 与 CPU 核的存储接口匹配:
//   指令存储器: 组合读, 由 $readmemh 从 test.hex 预加载
//   数据存储器: 组合读、同步写、字节写使能, 供 testbench dump
//
// 两者均为字寻址内部数组, 地址按字节地址右移 2 取字下标。
// 数据存储器容量覆盖 0..(2^DMEM_AW+2)-1 字节, 足够测试程序使用。
// MMIO 在纯 CPU 仿真里当作普通 RAM（testbench 直接读该数组核对）。
// ============================================================================
`timescale 1ns/1ps

module inst_mem #(
    parameter AW = 12,                 // 字地址位宽 -> 4KB/4 = 1024 字 (AW=10) 起
    parameter INIT_FILE = "test.hex"
) (
    input  [31:0] addr,
    output [31:0] rdata
);
    localparam DEPTH = (1 << AW);
    reg [31:0] mem [0:DEPTH-1];
    integer i;
    initial begin
        for (i = 0; i < DEPTH; i = i + 1) mem[i] = 32'h0;
        $readmemh(INIT_FILE, mem);
    end
    assign rdata = mem[addr[AW+1:2]];
endmodule


module data_mem #(
    parameter AW = 12                  // 字地址位宽
) (
    input         clk,
    input  [31:0] addr,
    input  [3:0]  we,                  // 字节写使能
    input  [31:0] wdata,
    output [31:0] rdata
);
    localparam DEPTH = (1 << AW);
    reg [31:0] mem [0:DEPTH-1];
    integer i;
    initial for (i = 0; i < DEPTH; i = i + 1) mem[i] = 32'h0;

    wire [AW-1:0] widx = addr[AW+1:2];
    assign rdata = mem[widx];

    always @(posedge clk) begin
        if (we[0]) mem[widx][7:0]   <= wdata[7:0];
        if (we[1]) mem[widx][15:8]  <= wdata[15:8];
        if (we[2]) mem[widx][23:16] <= wdata[23:16];
        if (we[3]) mem[widx][31:24] <= wdata[31:24];
    end

    // 供 testbench 读取单个字（层次化引用 dut.u_dmem.read_word）
    function [31:0] read_word;
        input [31:0] byte_addr;
        begin
            read_word = mem[byte_addr[AW+1:2]];
        end
    endfunction
endmodule
