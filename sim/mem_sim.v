// ============================================================================
// mem_sim.v —— 仿真用指令/数据存储器模型（异步读, 同步写）+ 简单 MMIO
//
// 与 CPU 核的存储接口匹配:
//   指令存储器: 组合读, 由 $readmemh 从 test.hex 预加载
//   数据存储器: 组合读、同步写、字节写使能, 供 testbench dump
//
// 扩展（配合中断自测, 行为与 soc_top 一致）:
//   数据存储器加入一块"按键 MMIO 寄存器"：
//     地址 0xFFFF_F00C（读）: 返回按键电平（0x1=按下）, 本次读即软件清锁存。
//   mmio_read 输出在"MMIO 读命中"当拍为高, testbench 据其拉低 ext_intr
//   （电平型外部中断线, 模拟 soc_top 的"读按键后清锁存"行为）。
//
// 两者均为字寻址内部数组, 地址按字节地址右移 2 取字下标。
// 数据存储器容量覆盖 0..(2^DMEM_AW+2)-1 字节, 足够测试程序使用。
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
    // 地址取字下标：取 addr[AW+1:2]（AW 位）即天然落在 [0, 2^AW)，无需再钳位。
    // 注意：原实现用 addr[AW+1] 判越界钳位到 {AW{1'b1}} 是错的——addr[AW+1] 是对齐后
    //      有效字节地址的高位（如 AW=13 时字节范围 0x0~0x7FFF，bit14 是合法地址位），
    //      会误把 0x4000+ 的合法指令/数据钳到最后一个字，导致 pass(0x4000)/ISR(0x2000+) 读错。
    wire [AW-1:0] widx = addr[AW+1:2];
    assign rdata = mem[widx];
endmodule


module data_mem #(
    parameter AW = 12                   // 字地址位宽
) (
    input         clk,
    input  [31:0] addr,
    input  [3:0]  we,                   // 字节写使能
    input  [31:0] wdata,
    output [31:0] rdata,

    // ---- MMIO 按键寄存器 ----
    input  [7:0]  mmio_key,             // 按键电平值(读 0xFFFF_F00C 返回)
    output        mmio_read             // 组合: 本次为 MMIO 读命中(软件清按键锁存)
);
    localparam DEPTH = (1 << AW);
    reg [31:0] mem [0:DEPTH-1];
    integer i;
    initial for (i = 0; i < DEPTH; i = i + 1) mem[i] = 32'h0;

    // MMIO 地址判定: 键值寄存器（读）。
    // 规范 §8 记为 0xFFFF_F00C；但由于 loongarch 的 lu12i.w/csi计算，test.S ISR 用
    // `lu12i.w t,0xFFFFF; ori t,t,0xF0C` 实际得到 0xFFFF_FF0C（高 12 位重叠）。
    // 与黄金模型 (isa_sim.py KEY_MMIO/KEY_MMIO_ALT) 一致，两个地址都视为按键 MMIO。
    localparam [31:0] KEY_ADDR0  = 32'hFFFF_F00C;
    localparam [31:0] KEY_ADDR1  = 32'hFFFF_FF0C;
    wire              mmio_hit  = (addr == KEY_ADDR0) || (addr == KEY_ADDR1);
    wire              is_read   = ~(|we);
    assign            mmio_read = mmio_hit & is_read;

    wire [AW-1:0] widx = addr[AW+1:2];

    // 读数据: MMIO 读返回按键值(0x1 按下); 否则返回 RAM
    assign rdata = mmio_read ? {24'h0, mmio_key} : mem[widx];

    always @(posedge clk) begin
        // MMIO 写(按键寄存器只读)或写指令本身命中 MMIO 时不得回写 RAM
        if (!mmio_hit) begin
            if (we[0]) mem[widx][7:0]   <= wdata[7:0];
            if (we[1]) mem[widx][15:8]  <= wdata[15:8];
            if (we[2]) mem[widx][23:16] <= wdata[23:16];
            if (we[3]) mem[widx][31:24] <= wdata[31:24];
        end
    end

    // 供 testbench 读取单个字（层次化引用 dut.u_dmem.read_word）
    function [31:0] read_word;
        input [31:0] byte_addr;
        begin
            read_word = byte_addr[AW+1] ? 32'h0 : mem[byte_addr[AW+1:2]];
        end
    endfunction
endmodule
