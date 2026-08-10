// ============================================================================
// cpu_core.v —— LoongArch LA32R 六级流水线处理器核
//
//   IF1 -> IF2 -> ID -> EX -> MEM -> WB
//
// 流水寄存器组（5 组）:
//   PC(IF1) | IF1/IF2 | IF2/ID | ID/EX | EX/MEM | MEM/WB
//
// 关键设计:
//   * 指令/数据存储器均为异步读（组合读）、同步写, 使 IF、MEM 各为单拍访问,
//     IF2 作为缓冲级, 六级划分清晰且时序确定（FPGA 上映射为分布式 RAM/BRAM）。
//   * 全数据前递: EX/MEM、MEM/WB -> EX（forwarding.v）。
//   * load-use: 停顿一拍后由 WB 前递（hazard.v）; load 结果不从 MEM 级前递。
//   * 控制冒险: 分支/跳转在 EX 级判定, predict-not-taken, 误预测冲刷取指三级。
//   * 乘除: 多周期部件, 忙时冻结前段 + 保持 EX + 向 MEM 注气泡。
//   * 中断支持 (规范 §1-§6):
//       - csrrd/csrwr/csrxchg: ID 级组合读 CSR 作写回数据 (imm 通路 + ALU_COPYB);
//         csrwr/csrxchg 的 CSR 写数据在 WB 级组合生成, 与 GPR 写回同拍。
//       - ertn: EX 级判定 (分支一致性), 分支目标=ERA, 恢复 CRMD, 冲刷取指流水。
//       - 中断: WB 提交边界判定 (w_valid & intr_req & 乘除空闲), 同一沿完成
//         PRMD/IE/ERA/Ecode 保存与置 0、PC=EENTRY、冲刷全 5 级流水。
//       - 各级流水寄存器新增 valid 标志, WB 提交判定 = w_valid。
//
// 存储器接口对外暴露, 由 SoC/测试平台连接 ROM/RAM/MMIO。
// ============================================================================
`include "defines.vh"

module cpu_core (
    input               clk,
    input               rst_n,

    // 指令存储器（异步读）
    output [`XLEN-1:0]  inst_addr,
    input  [`XLEN-1:0]  inst_rdata,

    // 数据存储器（异步读, 同步写, 字节写使能）
    output [`XLEN-1:0]  data_addr,
    output [3:0]        data_we,      // 字节写使能
    output [`XLEN-1:0]  data_wdata,
    input  [`XLEN-1:0]  data_rdata,

    // 调试/验证: WB 级提交信息（testbench 用于追踪）
    output              dbg_wb_we,
    output [4:0]        dbg_wb_rd,
    output [`XLEN-1:0]  dbg_wb_data,
    output [`XLEN-1:0]  dbg_wb_pc,

    // 停机标志: EX 级出现“分支到自身”(如 b .) 即视为程序结束, 供仿真/上板判定
    output              dbg_halt,

    // ---- 中断支持新增接口 (规范 §6) ----
    input               ext_intr,        // 外部硬件中断线 (电平, 高有效)
    output              dbg_wb_valid      // WB 提交有效 (供 tb/统计)
);
    localparam [31:0] NOP = 32'h0000_0000;

    // ========================================================================
    // 冒险/前递 控制信号（前向声明）
    // ========================================================================
    wire stall_front, bubble_idex, hold_idex, bubble_exmem, flush_fetch;
    wire [1:0] fwd_a, fwd_b;
    wire branch_taken;
    wire [`XLEN-1:0] branch_target;

    // ---- 中断支持: 内部旁路信号 ----
    wire e_ertn, ertn_restore;   // EX 级 ertn 判定 / csr 恢复控制
    wire w_intr;                 // WB 级中断响应判定 (csr.exception_taken)

    // ========================================================================
    // IF1: PC 生成
    // ========================================================================
    reg  [`XLEN-1:0] pc;
    wire [`XLEN-1:0] pc_plus4 = pc + 32'd4;
    wire [`XLEN-1:0] pc_next  = flush_all  ? csr_eentry_out :
                               flush_fetch ? branch_target :
                               stall_front  ? pc :
                                              pc_plus4;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) pc <= `PC_RESET;
        else        pc <= pc_next;
    end

    assign inst_addr = pc;
    wire [31:0] if1_inst = inst_rdata;   // 异步读

    // ========================================================================
    // IF1/IF2 流水寄存器
    // ========================================================================
    reg [`XLEN-1:0] f2_pc;
    reg [31:0]      f2_inst;
    reg             f2_valid;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            f2_pc <= `PC_RESET; f2_inst <= NOP; f2_valid <= 1'b0;
        end else if (flush_all | flush_fetch) begin
            f2_pc <= `PC_RESET; f2_inst <= NOP; f2_valid <= 1'b0;   // 冲刷/中断
        end else if (stall_front) begin
            f2_pc <= f2_pc; f2_inst <= f2_inst; f2_valid <= f2_valid;  // 保持
        end else begin
            f2_pc <= pc; f2_inst <= if1_inst; f2_valid <= 1'b1;      // 始终放行一拍指令
        end
    end

    // ========================================================================
    // IF2/ID 流水寄存器
    // ========================================================================
    reg [`XLEN-1:0] d_pc;
    reg [31:0]      d_inst;
    reg             d_valid;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            d_pc <= `PC_RESET; d_inst <= NOP; d_valid <= 1'b0;
        end else if (flush_all | flush_fetch) begin
            d_pc <= `PC_RESET; d_inst <= NOP; d_valid <= 1'b0;
        end else if (stall_front) begin
            d_pc <= d_pc; d_inst <= d_inst; d_valid <= d_valid;
        end else begin
            d_pc <= f2_pc; d_inst <= f2_inst; d_valid <= f2_valid;
        end
    end

    // ========================================================================
    // ID: 译码 + 读寄存器堆
    // ========================================================================
    wire [4:0] id_ra1, id_ra2, id_rd;
    wire       id_re1, id_re2, id_reg_we;
    wire [`XLEN-1:0] id_imm;
    wire       id_alu_src_a_pc, id_alu_src_b_imm;
    wire [4:0] id_alu_op;
    wire       id_is_muldiv;
    wire [2:0] id_md_op;
    wire [3:0] id_mem_op;
    wire [3:0] id_br_op;
    wire [1:0] id_wb_sel;
    wire       id_illegal;

    // ---- CSR 扩展译码输出 ----
    wire [13:0] id_csr_num;
    wire        id_csr_rd, id_csr_wr, id_csr_xchg;

    decoder u_dec (
        .inst(d_inst),
        .ra1(id_ra1), .ra2(id_ra2), .re1(id_re1), .re2(id_re2),
        .rd(id_rd), .reg_we(id_reg_we),
        .imm(id_imm),
        .alu_src_a_pc(id_alu_src_a_pc), .alu_src_b_imm(id_alu_src_b_imm),
        .alu_op(id_alu_op),
        .is_muldiv(id_is_muldiv), .md_op(id_md_op),
        .mem_op(id_mem_op), .br_op(id_br_op), .wb_sel(id_wb_sel),
        .csr_num(id_csr_num), .csr_rd(id_csr_rd),
        .csr_wr(id_csr_wr), .csr_xchg(id_csr_xchg),
        .illegal(id_illegal)
    );

    wire [`XLEN-1:0] id_rj_val, id_rd_val;
    // 写回信号（WB 级）
    wire             w_reg_we;
    wire [4:0]       w_rd;
    wire [`XLEN-1:0] w_wb_data;

    // ---- CSR 读值 (ID 级组合): csrrd/csrwr/csrxchg 的写回数据 ----
    wire [`XLEN-1:0] id_csr_rdata;
    wire [`XLEN-1:0] csr_era_out, csr_eentry_out;
    wire             csr_intr_req;
    // WB 级 CSR 写端口 (供 csr.v; 宽度在 WB 段组合算好, 此处先声明避免推断为 1 位)
    wire             w_csr_wen;
    wire [13:0]      w_csr_num;
    wire [`XLEN-1:0] w_csr_wdata, w_pc8;

    regfile u_rf (
        .clk(clk), .rst_n(rst_n),
        .raddr1(id_ra1), .rdata1(id_rj_val),
        .raddr2(id_ra2), .rdata2(id_rd_val),
        .we(w_reg_we), .waddr(w_rd), .wdata(w_wb_data)
    );

    // ---- CSR 控制状态寄存器 (中断/例外) ----
    csr u_csr (
        .clk(clk), .rst_n(rst_n),
        .r_addr(id_csr_num), .rdata(id_csr_rdata),
        .w_wen(w_csr_wen), .w_addr(w_csr_num),
        .w_wdata(w_csr_wdata),
        .ext_intr(ext_intr),
        .exception_taken(w_intr), .era_val(w_pc8),
        .ertn_restore(ertn_restore),
        .era_out(csr_era_out), .eentry_out(csr_eentry_out),
        .intr_req(csr_intr_req)
    );

    // ========================================================================
    // ID/EX 流水寄存器
    // ========================================================================
    reg [`XLEN-1:0] e_pc, e_imm, e_rj_val, e_rd_val;
    reg [4:0]       e_alu_op;
    reg             e_alu_src_a_pc, e_alu_src_b_imm;
    reg             e_is_muldiv;
    reg [2:0]       e_md_op;
    reg [3:0]       e_mem_op;
    reg [3:0]       e_br_op;
    reg [1:0]       e_wb_sel;
    reg             e_reg_we;
    reg [4:0]       e_rd, e_ra1, e_ra2;
    reg             e_re1, e_re2;
    reg             e_valid;
    // CSR 流水携带: 写控制/编号/读旧值 (供 WB 写 CSR 与 ertn/响应判定)
    reg             e_csr_wr, e_csr_xchg;
    reg [13:0]      e_csr_num;
    reg [`XLEN-1:0] e_csr_rdata;

    // ID/EX 交界: CSR 读回指令的 imm 取 CSR 组合读值 (规范 §5)
    wire id_csr_op   = id_csr_rd | id_csr_wr | id_csr_xchg;
    wire [`XLEN-1:0] id_imm_final = id_csr_op ? id_csr_rdata : id_imm;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            e_pc<=0; e_imm<=0; e_rj_val<=0; e_rd_val<=0;
            e_alu_op<=`ALU_NOP; e_alu_src_a_pc<=0; e_alu_src_b_imm<=0;
            e_is_muldiv<=0; e_md_op<=0; e_mem_op<=`MEM_NONE; e_br_op<=`BR_NONE;
            e_wb_sel<=`WB_ALU; e_reg_we<=0; e_rd<=0; e_ra1<=0; e_ra2<=0;
            e_re1<=0; e_re2<=0; e_valid<=0;
            e_csr_wr<=0; e_csr_xchg<=0; e_csr_num<=0; e_csr_rdata<=0;
        end else if (hold_idex) begin
            // 乘除忙: 保持 EX 内容不变（未赋值的寄存器自动保持原值）
            e_pc <= e_pc;
        end else if (flush_all | flush_fetch | bubble_idex) begin
            // 注气泡/冲刷: 只需清除会产生副作用的控制位, 其余为无关值
            e_reg_we <= 1'b0; e_mem_op <= `MEM_NONE; e_br_op <= `BR_NONE;
            e_is_muldiv <= 1'b0; e_re1 <= 1'b0; e_re2 <= 1'b0;
            e_rd <= 5'd0; e_wb_sel <= `WB_ALU; e_alu_op <= `ALU_NOP;
            e_valid <= 1'b0; e_csr_wr <= 1'b0; e_csr_xchg <= 1'b0;
            e_csr_num <= 14'd0; e_csr_rdata <= 32'd0; e_br_op <= `BR_NONE;
        end else begin
            e_valid     <= d_valid;
            e_pc        <= d_pc;
            e_imm       <= id_imm_final;
            e_rj_val    <= id_rj_val;
            e_rd_val    <= id_rd_val;
            e_alu_op    <= id_alu_op;
            e_alu_src_a_pc  <= id_alu_src_a_pc;
            e_alu_src_b_imm <= id_alu_src_b_imm;
            e_is_muldiv <= id_is_muldiv;
            e_md_op     <= id_md_op;
            e_mem_op    <= id_mem_op;
            e_br_op     <= id_br_op;
            e_wb_sel    <= id_wb_sel;
            e_reg_we    <= id_reg_we;
            e_rd        <= id_rd;
            e_ra1       <= id_ra1;
            e_ra2       <= id_ra2;
            e_re1       <= id_re1;
            e_re2       <= id_re2;
            e_csr_wr     <= id_csr_wr;
            e_csr_xchg   <= id_csr_xchg;
            e_csr_num    <= id_csr_num;
            e_csr_rdata  <= id_csr_rdata;
        end
    end

    // ========================================================================
    // EX: 前递选择 + ALU + 乘除 + 分支判定
    // ========================================================================
    wire [`XLEN-1:0] m_result;   // EX/MEM 前递源（前向声明）
    wire [`XLEN-1:0] fwd_val_a =
        (fwd_a == 2'd1) ? m_result :
        (fwd_a == 2'd2) ? w_wb_data :
                          e_rj_val;
    wire [`XLEN-1:0] fwd_val_b =
        (fwd_b == 2'd1) ? m_result :
        (fwd_b == 2'd2) ? w_wb_data :
                          e_rd_val;

    wire [`XLEN-1:0] alu_a = e_alu_src_a_pc  ? e_pc  : fwd_val_a;
    wire [`XLEN-1:0] alu_b = e_alu_src_b_imm ? e_imm : fwd_val_b;
    wire [`XLEN-1:0] alu_result;

    alu u_alu (
        .alu_op(e_alu_op), .a(alu_a), .b(alu_b), .pc(e_pc), .result(alu_result)
    );

    // 乘除部件
    reg  md_inflight;
    wire mdu_busy, mdu_done;
    wire [`XLEN-1:0] mdu_result;
    wire md_start = e_is_muldiv & ~md_inflight & ~mdu_busy & ~mdu_done;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)          md_inflight <= 1'b0;
        else if (md_start)   md_inflight <= 1'b1;
        else if (mdu_done)   md_inflight <= 1'b0;
    end

    mul_div_unit u_md (
        .clk(clk), .rst_n(rst_n),
        .start(md_start), .md_op(e_md_op),
        .a(fwd_val_a), .b(fwd_val_b),
        .busy(mdu_busy), .done(mdu_done), .result(mdu_result)
    );

    // EX 写回值（load 时为地址, 由 MEM 级替换）
    wire [`XLEN-1:0] e_pc4 = e_pc + 32'd4;
    wire [`XLEN-1:0] ex_result =
        (e_wb_sel == `WB_MULDIV) ? mdu_result :
        (e_wb_sel == `WB_PC4)    ? e_pc4 :
                                   alu_result;

    // 分支判定
    wire signed [`XLEN-1:0] va_s = fwd_val_a;
    wire signed [`XLEN-1:0] vb_s = fwd_val_b;
    reg  cond;
    always @(*) begin
        case (e_br_op)
            `BR_EQ:     cond = (fwd_val_a == fwd_val_b);
            `BR_NE:     cond = (fwd_val_a != fwd_val_b);
            `BR_LT:     cond = (va_s < vb_s);
            `BR_GE:     cond = (va_s >= vb_s);
            `BR_LTU:    cond = (fwd_val_a < fwd_val_b);
            `BR_GEU:    cond = (fwd_val_a >= fwd_val_b);
            `BR_ALWAYS: cond = 1'b1;
            `BR_JIRL:   cond = 1'b1;
            `BR_ERTN:   cond = 1'b1;   // ertn: EX 级判定, 跳 ERA
            default:    cond = 1'b0;
        endcase
    end
    assign e_ertn         = (e_br_op == `BR_ERTN);
    assign branch_taken   = (e_br_op != `BR_NONE) & cond;
    wire [`XLEN-1:0] br_pcrel = e_pc + e_imm;
    wire [`XLEN-1:0] br_jirl  = fwd_val_a + e_imm;
    assign branch_target  = (e_br_op == `BR_JIRL) ? br_jirl :
                            e_ertn               ? csr_era_out : br_pcrel;

    // 本指令的"实际后继 PC"（用于中断 ERA 保存，规范 §4）：
    //   taken 分支/跳转/ertn -> 取分支目标；否则 -> PC+4。
    // 与黄金模型 (isa_sim.py 的 next_pc) 一致：被中断指令若是 taken 分支，
    //   ERA 应为其分支目标而非 PC+4，否则主循环/函数返回在分支处被截断。
    wire [`XLEN-1:0] ex_succ_pc = branch_taken ? branch_target : (e_pc + 32'd4);

    // ertn CRMD 恢复控制 (规范 §4, csr.v 完成 CRMD<-PRMD)
    assign ertn_restore = e_ertn & ~stall_front;

    // 停机: 无条件分支 (b/bl) 目标 == 自身 PC（如 "b ."）。偏移为 0 即自旋。
    assign dbg_halt = (e_br_op == `BR_ALWAYS) & (e_imm == 32'd0);

    // EX 级 load 标志
    wire ex_is_load = (e_mem_op >= `MEM_LDB) && (e_mem_op <= `MEM_LDHU);

    // ========================================================================
    // EX/MEM 流水寄存器
    // ========================================================================
    reg [`XLEN-1:0] m_result_r, m_store_data;
    reg [3:0]       m_mem_op;
    reg [1:0]       m_wb_sel;
    reg             m_reg_we;
    reg [4:0]       m_rd;
    reg [`XLEN-1:0] m_pc;   // 调试
    reg [`XLEN-1:0] m_succ_pc;   // 本指令实际后继 PC（中断 ERA 用）
    reg             m_valid;
    // CSR 流水携带 (写控制/编号/读旧值 / csrxchg 的 rj 掩码)
    reg             m_csr_wr, m_csr_xchg;
    reg [13:0]      m_csr_num;
    reg [`XLEN-1:0] m_csr_rdata, m_csr_mask;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            m_result_r<=0; m_store_data<=0; m_mem_op<=`MEM_NONE;
            m_wb_sel<=`WB_ALU; m_reg_we<=0; m_rd<=0; m_pc<=0; m_valid<=0;
            m_succ_pc<=0;
            m_csr_wr<=0; m_csr_xchg<=0; m_csr_num<=0;
            m_csr_rdata<=0; m_csr_mask<=0;
        end else if (flush_all | bubble_exmem) begin
            // 中断冲刷 / 乘除忙注气泡
            m_result_r<=0; m_store_data<=0; m_mem_op<=`MEM_NONE;
            m_wb_sel<=`WB_ALU; m_reg_we<=0; m_rd<=0; m_pc<=0; m_valid<=0;
            m_succ_pc<=0;
            m_csr_wr<=0; m_csr_xchg<=0; m_csr_num<=0;
            m_csr_rdata<=0; m_csr_mask<=0;
        end else begin
            m_result_r   <= ex_result;
            m_store_data <= fwd_val_b;
            m_mem_op     <= e_mem_op;
            m_wb_sel     <= e_wb_sel;
            m_reg_we     <= e_reg_we;
            m_rd         <= e_rd;
            m_pc         <= e_pc;
            m_succ_pc    <= ex_succ_pc;
            m_valid      <= e_valid;
            m_csr_wr     <= e_csr_wr;
            m_csr_xchg   <= e_csr_xchg;
            m_csr_num    <= e_csr_num;
            m_csr_rdata  <= e_csr_rdata;
            m_csr_mask   <= fwd_val_a;   // csrxchg 的 rj 掩码 (带前递)
        end
    end
    assign m_result = m_result_r;

    // ========================================================================
    // MEM: 数据存储器访问 + load 扩展 + store 对齐
    // ========================================================================
    wire [1:0] baddr = m_result_r[1:0];
    assign data_addr = m_result_r;

    // store 数据对齐与字节使能
    reg [3:0]  dwe;
    reg [`XLEN-1:0] dwdata;
    always @(*) begin
        dwe = 4'b0000;
        dwdata = m_store_data;
        case (m_mem_op)
            `MEM_STB: begin
                dwdata = {4{m_store_data[7:0]}};
                case (baddr)
                    2'd0: dwe = 4'b0001;
                    2'd1: dwe = 4'b0010;
                    2'd2: dwe = 4'b0100;
                    2'd3: dwe = 4'b1000;
                endcase
            end
            `MEM_STH: begin
                dwdata = {2{m_store_data[15:0]}};
                dwe = baddr[1] ? 4'b1100 : 4'b0011;
            end
            `MEM_STW: begin
                dwdata = m_store_data;
                dwe = 4'b1111;
            end
            default: begin dwe = 4'b0000; end
        endcase
    end
    assign data_we    = dwe;
    assign data_wdata = dwdata;

    // load 扩展
    wire [7:0]  ld_byte = (baddr==2'd0) ? data_rdata[7:0]   :
                          (baddr==2'd1) ? data_rdata[15:8]  :
                          (baddr==2'd2) ? data_rdata[23:16] :
                                          data_rdata[31:24];
    wire [15:0] ld_half = baddr[1] ? data_rdata[31:16] : data_rdata[15:0];
    reg  [`XLEN-1:0] load_ext;
    always @(*) begin
        case (m_mem_op)
            `MEM_LDB:  load_ext = {{24{ld_byte[7]}},  ld_byte};
            `MEM_LDBU: load_ext = {24'd0,             ld_byte};
            `MEM_LDH:  load_ext = {{16{ld_half[15]}}, ld_half};
            `MEM_LDHU: load_ext = {16'd0,             ld_half};
            `MEM_LDW:  load_ext = data_rdata;
            default:   load_ext = data_rdata;
        endcase
    end

    wire [`XLEN-1:0] mem_wb_data = (m_wb_sel == `WB_MEM) ? load_ext : m_result_r;
    wire mem_is_load = (m_mem_op >= `MEM_LDB) && (m_mem_op <= `MEM_LDHU);

    // ========================================================================
    // MEM/WB 流水寄存器
    // ========================================================================
    reg             w_reg_we_r;
    reg [4:0]       w_rd_r;
    reg [`XLEN-1:0] w_wb_data_r, w_pc_r;
    reg [`XLEN-1:0] w_succ_pc;   // 被中断指令的实际后继 PC（ERA 保存目标，规范 §4）
    reg             w_valid;
    // CSR 流水携带 (写控制/编号/读旧值 / rj 掩码)
    reg             w_csr_wr, w_csr_xchg;
    reg [13:0]      w_csr_num_r;
    reg [`XLEN-1:0] w_csr_rdata, w_csr_mask;
    reg [`XLEN-1:0] w_store_data;    // csrwr/csrxchg 的 rd 旧值 (来自 fwd_val_b)

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            w_reg_we_r<=0; w_rd_r<=0; w_wb_data_r<=0; w_pc_r<=0; w_valid<=0;
            w_succ_pc<=0;
            w_csr_wr<=0; w_csr_xchg<=0; w_csr_num_r<=0;
            w_csr_rdata<=0; w_csr_mask<=0; w_store_data<=0;
        end else if (flush_all) begin
            // 中断响应: 本拍 WB 指令已提交写回, 下一拍清为气泡
            w_reg_we_r<=0; w_rd_r<=0; w_wb_data_r<=0; w_pc_r<=0; w_valid<=0;
            w_succ_pc<=0;
            w_csr_wr<=0; w_csr_xchg<=0; w_csr_num_r<=0;
            w_csr_rdata<=0; w_csr_mask<=0; w_store_data<=0;
        end else begin
            w_reg_we_r  <= m_reg_we;
            w_rd_r      <= m_rd;
            w_wb_data_r <= mem_wb_data;
            w_pc_r      <= m_pc;
            w_succ_pc   <= m_succ_pc;   // 实际后继 PC（taken 分支为分支目标）
            w_valid     <= m_valid;
            w_csr_wr    <= m_csr_wr;
            w_csr_xchg  <= m_csr_xchg;
            w_csr_num_r <= m_csr_num;
            w_csr_rdata <= m_csr_rdata;
            w_csr_mask  <= m_csr_mask;
            w_store_data <= m_store_data;  // rd 旧值经前递后
        end
    end
    assign w_reg_we  = w_reg_we_r;
    assign w_rd      = w_rd_r;
    assign w_wb_data = w_wb_data_r;

    // ---- WB 级 CSR 写数据组合生成 (规范 §5), 与 GPR 写回同拍 ----
    //   csrwr  : rd 旧值 (w_store_data, 即 EX fwd_val_b)
    //   csrxchg: (csr_old & ~rj_mask) | (rd_val & rj_mask)
    assign w_csr_num  = w_csr_num_r;
    assign w_csr_wen  = w_csr_wr | w_csr_xchg;
    assign w_csr_wdata =
        w_csr_xchg ? ((w_csr_rdata & ~w_csr_mask) | (w_store_data & w_csr_mask))
                   : w_store_data;

    // 中断保存返回地址: 提交指令的实际后继 PC（taken 分支为分支目标）
    assign w_pc8 = w_succ_pc;

    // 调试输出
    assign dbg_wb_we   = w_reg_we_r;
    assign dbg_wb_rd   = w_rd_r;
    assign dbg_wb_data = w_wb_data_r;
    assign dbg_wb_pc   = w_pc_r;
    assign dbg_wb_valid = w_valid;

    // ========================================================================
    // 中断响应 (规范 §4): WB 提交边界判定, 乘除空载
    //   响应动作: csr.v 完成 PRMD/IE/ERA/Ecode, 本核完成 PC=EENTRY + 冲刷全流水
    // ========================================================================
    wire intr_pending = w_valid & csr_intr_req & ~mdu_busy & ~md_inflight;
    assign w_intr = intr_pending;   // 驱动 csr.exception_taken

    // 全流水冲刷 (中断响应): 清 IF2/ID/EX/MEM/WB 全部 5 级
    wire flush_all = intr_pending;

    // ========================================================================
    // 前递单元
    // ========================================================================
    forwarding u_fwd (
        .ex_ra1(e_ra1), .ex_ra2(e_ra2), .ex_re1(e_re1), .ex_re2(e_re2),
        .mem_reg_we(m_reg_we), .mem_rd(m_rd), .mem_is_load(mem_is_load),
        .wb_reg_we(w_reg_we), .wb_rd(w_rd),
        .fwd_a(fwd_a), .fwd_b(fwd_b)
    );

    // ========================================================================
    // 冒险单元
    // ========================================================================
    hazard u_hz (
        .id_re1(id_re1), .id_ra1(id_ra1), .id_re2(id_re2), .id_ra2(id_ra2),
        .ex_is_load(ex_is_load), .ex_rd(e_rd),
        .ex_is_muldiv(e_is_muldiv), .md_done(mdu_done),
        .branch_taken(branch_taken),
        .stall_front(stall_front), .bubble_idex(bubble_idex),
        .hold_idex(hold_idex), .bubble_exmem(bubble_exmem),
        .flush_fetch(flush_fetch)
    );
endmodule
