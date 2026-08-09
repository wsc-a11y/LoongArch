// ============================================================================
// soc_top.v —— FPGA 顶层（CPU 核 + ROM + RAM + 内存映射外设）
//
// 地址映射:
//   0x0000_0000 .. 0x0000_0FFF   指令 ROM（取指）
//   0x0000_0000 .. 0x0000_0FFF   数据 RAM（load/store 的普通地址空间）
//   0xFFFF_F000  (读)            拨码开关 sw
//   0xFFFF_F004  (写)            LED
//   0xFFFF_F008  (写)            七段数码管数据寄存器
//
// 说明: 指令与数据地址空间相互独立（哈佛结构）, 二者都从 0 起址互不冲突。
//       MMIO 位于高地址 0xFFFF_Fxxx, 由数据侧地址译码区分。
//
// 板上交互:
//   - sw[1:0] 选择数码管显示内容:
//       00: CPU 写入的数码管寄存器值（程序结果）
//       01: PASS 标志所在内存字 mem[0xFC]
//       10: 当前 PC
//       11: LED 寄存器值
//   - LED[15:0] 低 16 位显示 CPU 写入的 LED 寄存器;
//       led[15] 额外用作 HALT 指示（程序到达 b . 时点亮）
//   - btn_rst_n: 复位（低有效, 建议接开发板中间按钮, 约束里可调）
//
// 时钟: 直接使用板载 100MHz。数码管扫描内部再分频。
// ============================================================================
`include "defines.vh"

module soc_top #(
    parameter INIT_FILE = "test.hex",
    parameter IROM_AW = 10,
    parameter DRAM_AW = 10
) (
    input         clk,             // 100 MHz
    input         btn_rst_n,       // 复位按钮, 低有效
    input  [15:0] sw,              // 拨码开关
    output [15:0] led,             // LED
    output [7:0]  seg,             // 数码管段
    output [7:0]  an               // 数码管位选
);
    // ---- 复位同步 ----
    reg [1:0] rst_sync;
    wire rst_n = rst_sync[1];
    always @(posedge clk or negedge btn_rst_n) begin
        if (!btn_rst_n) rst_sync <= 2'b00;
        else            rst_sync <= {rst_sync[0], 1'b1};
    end

    // ---- CPU 核 <-> 存储/外设 ----
    wire [31:0] inst_addr, inst_rdata;
    wire [31:0] data_addr, data_wdata, cpu_data_rdata;
    wire [3:0]  data_we;
    wire        dbg_wb_we, dbg_halt;
    wire [4:0]  dbg_wb_rd;
    wire [31:0] dbg_wb_data, dbg_wb_pc;

    cpu_core u_cpu (
        .clk(clk), .rst_n(rst_n),
        .inst_addr(inst_addr), .inst_rdata(inst_rdata),
        .data_addr(data_addr), .data_we(data_we),
        .data_wdata(data_wdata), .data_rdata(cpu_data_rdata),
        .dbg_wb_we(dbg_wb_we), .dbg_wb_rd(dbg_wb_rd),
        .dbg_wb_data(dbg_wb_data), .dbg_wb_pc(dbg_wb_pc),
        .dbg_halt(dbg_halt)
    );

    // ---- 指令 ROM ----
    inst_rom #(.AW(IROM_AW), .INIT_FILE(INIT_FILE)) u_irom (
        .addr(inst_addr), .rdata(inst_rdata)
    );

    // ---- 地址译码 ----
    wire is_mmio = (data_addr[31:12] == 20'hFFFFF);   // 0xFFFF_Fxxx
    wire [3:0] ram_we = is_mmio ? 4'b0000 : data_we;  // MMIO 不写 RAM

    // ---- 数据 RAM ----
    wire [31:0] ram_rdata;
    data_ram #(.AW(DRAM_AW)) u_dram (
        .clk(clk), .addr(data_addr), .we(ram_we),
        .wdata(data_wdata), .rdata(ram_rdata)
    );

    // ---- MMIO 写寄存器 ----
    reg [31:0] led_reg;
    reg [31:0] seg_reg;
    wire mmio_wr = is_mmio & (|data_we);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            led_reg <= 32'd0; seg_reg <= 32'd0;
        end else if (mmio_wr) begin
            case (data_addr[7:0])
                8'h04: led_reg <= data_wdata;   // 0xFFFF_F004
                8'h08: seg_reg <= data_wdata;   // 0xFFFF_F008
                default: ;
            endcase
        end
    end

    // ---- MMIO 读 (拨码开关) + RAM 读 复用回 CPU ----
    reg [31:0] mmio_rdata;
    always @(*) begin
        case (data_addr[7:0])
            8'h00:   mmio_rdata = {16'd0, sw};  // 0xFFFF_F000
            8'h04:   mmio_rdata = led_reg;
            8'h08:   mmio_rdata = seg_reg;
            default: mmio_rdata = 32'd0;
        endcase
    end
    assign cpu_data_rdata = is_mmio ? mmio_rdata : ram_rdata;

    // ---- HALT 锁存 ----
    reg halted;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)         halted <= 1'b0;
        else if (dbg_halt)  halted <= 1'b1;
    end

    // 读取 mem[0xFC]（PASS 标志）用于显示。data_ram 内部数组层次引用。
    wire [31:0] pass_word = u_dram.ram[32'h0FC >> 2];

    // ---- 显示选择 ----
    reg [31:0] disp_value;
    always @(*) begin
        case (sw[1:0])
            2'b00: disp_value = seg_reg;      // 程序写的数码管值
            2'b01: disp_value = pass_word;    // PASS 标志字
            2'b10: disp_value = dbg_wb_pc;    // 当前提交 PC
            2'b11: disp_value = led_reg;      // LED 寄存器
        endcase
    end

    seg7_scan #(.CLK_HZ(100_000_000)) u_seg (
        .clk(clk), .rst_n(rst_n), .value(disp_value),
        .seg(seg), .an(an)
    );

    // ---- LED: 低 16 位来自程序; 最高位复用为 HALT 指示 ----
    assign led = {halted, led_reg[14:0]};
endmodule
