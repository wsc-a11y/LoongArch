// ============================================================================
// soc_top.v —— FPGA 顶层（CPU 核 + ROM + RAM + 内存映射外设）
//
// 中断扩展（见中断设计规范 §2/§3/§8 与 docs/06）:
//   - btn_c 按钮输入（Nexys A7 btnC，N17，高有效压按）→ 去抖（20 位计数器
//     @100MHz ≈ 10ms 稳定窗口）→ 上升沿检测 → 锁存 int_btn_flag → ext_intr 拉高
//     送入 cpu_core（IS[2] / HWI0 按键中断源）。
//   - 软件读 0xFFFF_F00C 自动清按键锁存 → ext_intr 拉低（与规范 §8 一致）。
//   - 0xFFFF_F010（写）为可选「中断计数显示寄存器」，demo 程序写它供数码管观察。
//
// 地址映射:
//   0x0000_0000 .. 0x0000_0FFF   指令 ROM（取指）
//   0x0000_0000 .. 0x0000_0FFF   数据 RAM（load/store 的普通地址空间）
//   0xFFFF_F000  (读)            拨码开关 sw
//   0xFFFF_F004  (写)            LED
//   0xFFFF_F008  (写)            七段数码管数据寄存器
//   0xFFFF_F00C  (读)            按键数据寄存器 {16'h0, 去抖后按键值};
//                                读操作自动清除按键中断锁存（ext_intr 拉低）
//   0xFFFF_F010  (写)            中断计数显示寄存器（可选，demo 程序写）
//
// 说明: 指令与数据地址空间相互独立（哈佛结构）, 二者都从 0 起址互不冲突。
//       MMIO 位于高地址 0xFFFF_Fxxx, 由数据侧地址译码区分。
//
// 板上交互:
//   - sw[2:0] 选择数码管显示内容:
//       000: CPU 写入的数码管寄存器值（程序结果）
//       001: PASS 标志所在内存字 mem[0xFC]
//       010: 当前 PC
//       011: LED 寄存器值
//       100: 中断计数显示寄存器（0xFFFF_F010）
//   - btn_c: 按键中断演示按钮（去抖 + 上升沿锁存 ext_intr）
//   - btn_rst_n: 复位（低有效, CPU RESET 按钮 C12）
//   - LED 位分配:
//       led[15]    HALT 指示（程序到达 b . 时点亮）
//       led[14]    保留（恒 0）
//       led[13]    按键中断活动标志（ext_intr 生效时点亮）
//       led[12]    定时器中断标志（预留, 由 cpu_core 引出中断标志后接, 当前恒 0）
//       led[11:0]  CPU 写入的 LED 寄存器低 12 位
//
// 时钟: 直接使用板载 100MHz。数码管扫描内部再分频；按键去抖计数 @100MHz。
// ============================================================================
`include "defines.vh"

module soc_top #(
    parameter INIT_FILE = "test.hex",
    parameter IROM_AW = 10,
    parameter DRAM_AW = 10
) (
    input         clk,             // 100 MHz
    input         btn_rst_n,       // 复位按钮, 低有效
    input         btn_c,           // 按键（btnC），高有效压按，按键中断源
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
    wire        ext_intr;          // 外部硬件中断线（按键, 电平高有效, 见规范 §6）

    cpu_core u_cpu (
        .clk(clk), .rst_n(rst_n),
        .ext_intr(ext_intr),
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

    // ========================================================================
    // 按键中断源: 去抖 -> 上升沿 -> 锁存 -> ext_intr
    // ========================================================================
    // 去抖计数器（20 位 @100MHz ≈ 10ms 稳定窗口）。经典"电平变化重新计数、
    // 连续稳定满窗口后接受新电平"去抖器：
    //   btn_dbc[0] == btn_c  （电平相同/已稳定） -> 计数器继续累加直至饱和后保持
    //   btn_dbc[0] != btn_c （电平正在变化）      -> 计数满窗口则接受 btn_c 为新记入电平
    reg [19:0] dbc_cnt;            // 20 位去抖计数
    reg [15:0] btn_dbc;            // 去抖后按键值（bit[0] 由 btn_c 驱动, 其余恒 0）
    wire       btn_stable = (btn_c == btn_dbc[0]);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            dbc_cnt  <= 20'd0;
            btn_dbc  <= 16'd0;
        end else if (btn_stable) begin
            // 已与该层稳定一致: 计数到饱和即保持（不反复翻转）
            if (dbc_cnt != 20'hFFFFF) dbc_cnt <= dbc_cnt + 1'b1;
            // btn_dbc 不变
        end else begin
            // 电平不一致: 重启计数; 满窗口则接受新电平
            if (dbc_cnt == 20'hFFFFF) btn_dbc[0] <= btn_c;
            else                      dbc_cnt  <= dbc_cnt + 1'b1;
        end
    end

    // 上升沿检测（去抖后电平）
    reg  btn_dbc_prev;
    wire btn_rise = btn_dbc[0] & ~btn_dbc_prev;

    // 读 0xFFFF_F00C 的清锁存脉冲（读周期出现即清, 下一拍生效）
    wire btn_read     = is_mmio & (data_addr[31:0] == 32'hFFFF_F00C);
    reg  btn_read_prev;
    wire btn_read_clear = btn_read & ~btn_read_prev;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) btn_read_prev <= 1'b0;
        else        btn_read_prev <= btn_read;
    end

    // 锁存: 上升沿置 1; 软件读按键 MMIO 后清 0; 复位清 0
    reg int_btn_flag;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            int_btn_flag <= 1'b0;
            btn_dbc_prev <= 1'b0;
        end else begin
            btn_dbc_prev <= btn_dbc[0];
            if (btn_rise)          int_btn_flag <= 1'b1;   // 上升沿锁存
            else if (btn_read_clear) int_btn_flag <= 1'b0; // 读按键 MMIO 清锁存
        end
    end
    assign ext_intr = int_btn_flag;   // 送入 cpu_core 的外部硬件中断线（电平, 高有效）

    // ---- MMIO 写寄存器 ----
    reg [31:0] led_reg;
    reg [31:0] seg_reg;
    reg [31:0] intcnt_reg;       // 可选: 中断计数显示寄存器 0xFFFF_F010
    wire mmio_wr = is_mmio & (|data_we);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            led_reg <= 32'd0; seg_reg <= 32'd0; intcnt_reg <= 32'd0;
        end else if (mmio_wr) begin
            case (data_addr[7:0])
                8'h04: led_reg <= data_wdata;      // 0xFFFF_F004
                8'h08: seg_reg <= data_wdata;      // 0xFFFF_F008
                8'h10: intcnt_reg <= data_wdata;   // 0xFFFF_F010 中断计数显示
                default: ;
            endcase
        end
    end

    // ---- MMIO 读 (拨码开关/按键) + RAM 读 复用回 CPU ----
    reg [31:0] mmio_rdata;
    always @(*) begin
        case (data_addr[7:0])
            8'h00:   mmio_rdata = {16'd0, sw};        // 0xFFFF_F000
            8'h04:   mmio_rdata = led_reg;            // 0xFFFF_F004
            8'h08:   mmio_rdata = seg_reg;            // 0xFFFF_F008
            8'h0C:   mmio_rdata = {16'd0, btn_dbc};   // 0xFFFF_F00C 去抖后按键值
            8'h10:   mmio_rdata = intcnt_reg;         // 0xFFFF_F010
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

    // ---- 显示选择（sw[2:0], 兼容原 sw[1:0] 前 4 项）----
    reg [31:0] disp_value;
    always @(*) begin
        case (sw[2:0])
            3'b000: disp_value = seg_reg;       // 程序写的数码管值
            3'b001: disp_value = pass_word;     // PASS 标志字
            3'b010: disp_value = dbg_wb_pc;     // 当前提交 PC
            3'b011: disp_value = led_reg;       // LED 寄存器
            3'b100: disp_value = intcnt_reg;    // 中断计数显示寄存器
            default: disp_value = 32'd0;
        endcase
    end

    seg7_scan #(.CLK_HZ(100_000_000)) u_seg (
        .clk(clk), .rst_n(rst_n), .value(disp_value),
        .seg(seg), .an(an)
    );

    // ---- LED: 中断标志 + 程序低 12 位 + HALT 指示 ----
    //   led[15]=HALT, led[14]=0, led[13]=按键中断活动标志,
    //   led[12]=0（定时器预留, cpu_core 引出中断标志后接入）, led[11:0]=led_reg[11:0]
    assign led = {halted, 1'b0, int_btn_flag, 1'b0, led_reg[11:0]};
endmodule
