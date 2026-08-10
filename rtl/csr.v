// ============================================================================
// csr.v —— 例外/中断控制状态寄存器（CSR）堆 + 核外中断请求
//
// 覆盖规范 §2/§3/§4 中 RTL 侧的全部 CSR 语义, 纯寄存器/组合逻辑, 严格可综合。
//
// 组合读端口 (ID 级):  r_addr -> rdata
//   供 csrrd/csrwr/csrxchg 的"写回 GPR"数据 (imm 通路, ALU_COPYB)。
//
// 同步写端口 (WB 级):  w_wen + w_addr[13:0] + w_wdata
//   写数据已在 cpu_core 组合算好 (csrwr -> rd旧值; csrxchg -> xchg 公式)。
//   与 GPR 写回同一拍 (规范 §5)。
//
// 例外响应 (WB 提交边界, 规范 §4):
//   exception_taken=1 时同一时钟沿: PRMD.PIE<-CRMD.IE, CRMD.IE<-0,
//   ERA<-era_val, ESTAT.Ecode<-0。cpu_core 另负责 PC<-EENTRY、冲刷流水。
//
// ertn 恢复 (EX 级, 规范 §4):  ertn_restore=1 时 CRMD<-PRMD (IE<-PIE)。
//
// 定时器 (规范 §2):  TCFG.En=1 每拍 TVAL 减 2, 初值={TCFG[31:2],2'b0};
//   减至 0 -> IS[11] 置位; Periodic=1 重装载; 写 TICLR[0] 清 IS[11]。
// 外部中断:  ext_intr 每拍采样到 IS[2]。
// 中断请求:  intr_req = CRMD.IE & (|(ESTAT.IS & ECFG.LIE))   (纯或归约, 无优先级比较)
//
// 复位: 全部 CSR 为 0。未实现 CSR 读 0 / 写忽略 (手册 7.2.2)。
// ============================================================================
`include "defines.vh"

module csr (
    input                     clk,
    input                     rst_n,

    // ---- 组合读端口 (ID 级) ----
    input  [13:0]             r_addr,
    output reg [`XLEN-1:0]    rdata,

    // ---- 同步写端口 (WB 级) ----
    input                     w_wen,
    input  [13:0]             w_addr,
    input  [`XLEN-1:0]        w_wdata,

    // ---- 外部中断输入 (电平, 高有效) ----
    input                     ext_intr,

    // ---- 例外/中断响应 (WB 提交边界, cpu_core 给出) ----
    input                     exception_taken,
    input  [`XLEN-1:0]        era_val,

    // ---- ertn 恢复 (EX 级) ----
    input                     ertn_restore,

    // ---- 供 cpu_core 使用的组合输出 ----
    output [`XLEN-1:0]        era_out,     // 当前 ERA (ertn 分支目标)
    output [`XLEN-1:0]        eentry_out,  // 当前 EENTRY (中断入口)
    output                    intr_req     // 中断请求 (组合)
);

    // ------------------------------------------------------------------
    // CSR 寄存器堆 (按手册 §2 位布局)
    // ------------------------------------------------------------------
    reg [`XLEN-1:0] crmd;    // 0x0  [0]IE [1]PIE
    reg [`XLEN-1:0] prmd;    // 0x1  [0]PIE
    reg [`XLEN-1:0] ecfg;    // 0x4  [2]LIE2 [11]LIE11
    reg [`XLEN-1:0] estat;   // 0x5  [2]IS2 [11]IS11 [21:16]Ecode
    reg [`XLEN-1:0] era;     // 0x6  例外返回地址
    reg [`XLEN-1:0] eentry;  // 0xC  [31:6] VA, 低 6 位恒 0
    reg [`XLEN-1:0] save0, save1, save2, save3;
    reg [`XLEN-1:0] tcfg;    // 0x41 [0]En [1]Periodic [31:2]InitVal
    reg [`XLEN-1:0] tval;    // 0x42 只读计数值
    // 0x44 TICLR: [0]CLR, 读恒 0 (无存储)

    // ---- 组合读: 未实现 CSR 返回 0 ----
    always @(*) begin
        case (r_addr)
            14'h0000: rdata = crmd;
            14'h0001: rdata = prmd;
            14'h0004: rdata = ecfg;
            14'h0005: rdata = estat;
            14'h0006: rdata = era;
            14'h000C: rdata = eentry;
            14'h0030: rdata = save0;
            14'h0031: rdata = save1;
            14'h0032: rdata = save2;
            14'h0033: rdata = save3;
            14'h0041: rdata = tcfg;
            14'h0042: rdata = tval;
            14'h0044: rdata = 32'd0;    // TICLR 读恒 0
            default:  rdata = 32'd0;    // 未实现
        endcase
    end

    // ---- 组合读输出供 cpu_core ----
    assign era_out    = era;
    assign eentry_out = eentry;

    // ---- 中断请求: 纯或归约, 无优先级比较 (规范 §3) ----
    assign intr_req = crmd[0] & (|(estat & ecfg));

    // 写目标 CSR 的写掩码/清零 (对只读/恒0 位的处理)
    // w_wdata 已在 cpu_core 组合算好; 此处仅做位宽约束掩码即可 (如 EENTRY 低6位写忽略)。

    // ------------------------------------------------------------------
    // 主状态更新 (posedge): 复位 / 定时器 / 外部中断 / 写端口 / 响应 / ertn
    // ------------------------------------------------------------------
    integer i;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            crmd   <= 32'd0;
            prmd   <= 32'd0;
            ecfg   <= 32'd0;
            estat  <= 32'd0;
            era    <= 32'd0;
            eentry <= 32'd0;
            save0  <= 32'd0; save1 <= 32'd0;
            save2  <= 32'd0; save3 <= 32'd0;
            tcfg   <= 32'd0;
            tval   <= 32'd0;
        end else begin
            // ---- 外部中断: 电平型每拍采样到 IS[2] (规范 §3: 线中断逐拍采样) ----
            // 注意: 输入为电平(ext_intr)，IS[2] 应跟随采样——高置位、低清除，
            //       否则读按键 MMIO 清 ext_intr 后 IS[2] 仍滞留导致 ISR 无限重入。
            estat[2] <= ext_intr ? 1'b1 : 1'b0;

            // ---- 定时器: TCFG.En=1 且 TVAL!=0 时递减 (规范 §2) ----
            if (tcfg[0]) begin
                if (tval != 32'd0) begin
                    if (tval <= 32'd2) begin
                        // 减至 0: 置 IS[11]; Periodic=1 重装载, 否则停 (TVAL=0)
                        estat[11] <= 1'b1;
                        tval      <= tcfg[1] ? {tcfg[31:2], 2'b00} : 32'd0;
                    end else begin
                        tval <= tval - 32'd2;
                    end
                end
            end

            // ---- TICLR[0] 写 1 清定时器中断 ----
            if (w_wen && (w_addr == 14'h0044) && w_wdata[0])
                estat[11] <= 1'b0;

            // ---- 正常 CSR 写端口 (WB 级) ----
            if (w_wen) begin
                case (w_addr)
                    14'h0000: crmd   <= w_wdata;
                    14'h0001: prmd   <= w_wdata;
                    14'h0004: ecfg   <= w_wdata;
                    14'h0005: estat  <= w_wdata;
                    14'h0006: era    <= w_wdata;
                    14'h000C: eentry <= {w_wdata[31:6], 6'b000000};  // 低6位写忽略恒0
                    14'h0030: save0  <= w_wdata;
                    14'h0031: save1  <= w_wdata;
                    14'h0032: save2  <= w_wdata;
                    14'h0033: save3  <= w_wdata;
                    14'h0041: begin
                        tcfg <= w_wdata;   // TCFG: [0]En [1]Periodic [31:2]InitVal
                        // 写 TCFG 时装载 TVAL 初值（规范§2：TVAL 初值={TCFG[31:2],2'b0}）。
                        // 若 En=1，则自下一周期起按每周期减 2 递减、减至 0 置 IS[11]。
                        tval <= {w_wdata[31:2], 2'b00};
                    end
                    // 0x42 TVAL 只读, 0x44 TICLR 只写(已在上面处理), 写忽略
                    default: ;
                endcase
            end

            // ---- 例外/中断响应 (规范 §4, 优先级最高) ----
            if (exception_taken) begin
                prmd[0]       <= crmd[0];   // PRMD.PIE <- CRMD.IE
                crmd[0]       <= 1'b0;      // CRMD.IE <- 0 (自动屏蔽)
                era           <= era_val;    // ERA <- 提交指令的实际后继 PC
                estat[21:16]  <= 6'd0;       // Ecode <- 0
            end

            // ---- ertn 恢复: CRMD <- PRMD (IE <- PIE) ----
            if (ertn_restore)
                crmd[1:0] <= prmd[1:0];
        end
    end
endmodule
