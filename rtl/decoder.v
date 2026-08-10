// ============================================================================
// decoder.v —— 指令译码 + 控制信号生成（ID 级, 纯组合）
//
// 输入 32 位指令, 输出:
//   - 两个源寄存器地址 ra1/ra2 及读使能 re1/re2（供前递/冒险单元）
//   - 目的寄存器 rd 及写回使能 reg_we
//   - 立即数（已完成符号/零扩展; lu12i/pcaddu12i 的 imm 已左移 12）
//   - ALU/乘除/访存/分支/写回 控制编码
//   - 合法指令标志 illegal
//
// 源寄存器约定（关键）:
//   ra1 恒为 rj 字段。
//   ra2 = 3R/乘除 -> rk 字段;  store/分支 -> rd 字段（作为数据源/比较源）。
//   store 的数据来自 reg[rd]（即 ra2 端口读出值）, 分支比较 reg[rj] 与 reg[rd]。
//
// 主操作码对照 tools/isa_defs.py（务必保持一致）。
// ============================================================================
`include "defines.vh"

module decoder (
    input  [31:0]           inst,

    // 源/目的寄存器
    output reg [4:0]        ra1,         // 源1 寄存器地址
    output reg [4:0]        ra2,         // 源2 寄存器地址
    output reg              re1,         // 读源1
    output reg              re2,         // 读源2
    output reg [4:0]        rd,          // 目的寄存器
    output reg              reg_we,      // 写回使能

    // 立即数
    output reg [`XLEN-1:0]  imm,

    // 操作数选择
    output reg              alu_src_a_pc,   // A 取 PC（pcaddu12i）
    output reg              alu_src_b_imm,  // B 取 imm（否则取 ra2 值）
    output reg [4:0]        alu_op,

    // 乘除
    output reg              is_muldiv,
    output reg [2:0]        md_op,

    // 访存
    output reg [3:0]        mem_op,

    // 分支/跳转
    output reg [3:0]        br_op,

    // 写回来源
    output reg [1:0]        wb_sel,

    // ---- CSR 扩展 (中断/例外设计规范 §1/§5) ----
    output reg [13:0]       csr_num,    // CSR 编号 (取自 [21:10], 高位 2 位为子操作, 恒 0)
    output reg              csr_rd,     // csrrd: 读 CSR -> 写回 GPR
    output reg              csr_wr,     // csrwr: rd 旧值 -> 写 CSR
    output reg              csr_xchg,   // csrxchg: 按 rj 掩码交换 rd 与 CSR

    output reg              illegal
);
    // 字段切分
    wire [4:0]  f_rd = inst[4:0];
    wire [4:0]  f_rj = inst[9:5];
    wire [4:0]  f_rk = inst[14:10];
    wire [11:0] f_i12 = inst[21:10];
    wire [4:0]  f_ui5 = inst[14:10];
    wire [19:0] f_i20 = inst[24:5];
    wire [15:0] f_i16 = inst[25:10];
    wire [25:0] f_i26 = {inst[9:0], inst[25:10]}; // hi10, lo16

    // 立即数扩展
    wire [`XLEN-1:0] se_i12 = {{20{f_i12[11]}}, f_i12};
    wire [`XLEN-1:0] ze_i12 = {20'd0, f_i12};
    wire [`XLEN-1:0] ze_ui5 = {27'd0, f_ui5};
    wire [`XLEN-1:0] i20_sh = {f_i20, 12'd0};                 // lu12i/pcaddu12i
    wire [`XLEN-1:0] se_i16 = {{14{f_i16[15]}}, f_i16, 2'd0}; // 分支字节偏移
    wire [`XLEN-1:0] se_i26 = {{4{f_i26[25]}}, f_i26, 2'd0};  // 跳转字节偏移

    // 通用: 设置 3R 型（ra1=rj, ra2=rk, dst=rd）
    task set_3r; begin
        ra1=f_rj; ra2=f_rk; re1=1; re2=1; rd=f_rd; reg_we=1;
    end endtask
    // 通用: 设置 2RI 型（ra1=rj, imm, dst=rd）
    task set_2ri; begin
        ra1=f_rj; re1=1; rd=f_rd; reg_we=1; alu_src_b_imm=1;
    end endtask

    always @(*) begin
        // 默认值
        ra1=5'd0; ra2=5'd0; re1=1'b0; re2=1'b0;
        rd=5'd0; reg_we=1'b0;
        imm=32'd0;
        alu_src_a_pc=1'b0; alu_src_b_imm=1'b0; alu_op=`ALU_NOP;
        is_muldiv=1'b0; md_op=3'd0;
        mem_op=`MEM_NONE; br_op=`BR_NONE; wb_sel=`WB_ALU;
        csr_num=14'd0; csr_rd=1'b0; csr_wr=1'b0; csr_xchg=1'b0;
        illegal=1'b0;

        casez (inst)
            // ---------------- 3R 算术/逻辑 ----------------
            32'b00000000000100000???????????????: begin set_3r; alu_op=`ALU_ADD;  end // add.w
            32'b00000000000100010???????????????: begin set_3r; alu_op=`ALU_SUB;  end // sub.w
            32'b00000000000100100???????????????: begin set_3r; alu_op=`ALU_SLT;  end // slt
            32'b00000000000100101???????????????: begin set_3r; alu_op=`ALU_SLTU; end // sltu
            32'b00000000000101000???????????????: begin set_3r; alu_op=`ALU_NOR;  end // nor
            32'b00000000000101001???????????????: begin set_3r; alu_op=`ALU_AND;  end // and
            32'b00000000000101010???????????????: begin set_3r; alu_op=`ALU_OR;   end // or
            32'b00000000000101011???????????????: begin set_3r; alu_op=`ALU_XOR;  end // xor
            32'b00000000000101110???????????????: begin set_3r; alu_op=`ALU_SLL;  end // sll.w
            32'b00000000000101111???????????????: begin set_3r; alu_op=`ALU_SRL;  end // srl.w
            32'b00000000000110000???????????????: begin set_3r; alu_op=`ALU_SRA;  end // sra.w
            // ---------------- 3R 乘除 ----------------
            32'b00000000000111000???????????????: begin set_3r; is_muldiv=1; md_op=`MD_MUL;   wb_sel=`WB_MULDIV; end // mul.w
            32'b00000000000111001???????????????: begin set_3r; is_muldiv=1; md_op=`MD_MULH;  wb_sel=`WB_MULDIV; end // mulh.w
            32'b00000000000111010???????????????: begin set_3r; is_muldiv=1; md_op=`MD_MULHU; wb_sel=`WB_MULDIV; end // mulh.wu
            32'b00000000001000000???????????????: begin set_3r; is_muldiv=1; md_op=`MD_DIV;   wb_sel=`WB_MULDIV; end // div.w
            32'b00000000001000001???????????????: begin set_3r; is_muldiv=1; md_op=`MD_MOD;   wb_sel=`WB_MULDIV; end // mod.w
            32'b00000000001000010???????????????: begin set_3r; is_muldiv=1; md_op=`MD_DIVU;  wb_sel=`WB_MULDIV; end // div.wu
            32'b00000000001000011???????????????: begin set_3r; is_muldiv=1; md_op=`MD_MODU;  wb_sel=`WB_MULDIV; end // mod.wu
            // ---------------- 2RI5 移位立即 ----------------
            32'b00000000010000001???????????????: begin set_2ri; imm=ze_ui5; alu_op=`ALU_SLL; end // slli.w
            32'b00000000010001001???????????????: begin set_2ri; imm=ze_ui5; alu_op=`ALU_SRL; end // srli.w
            32'b00000000010010001???????????????: begin set_2ri; imm=ze_ui5; alu_op=`ALU_SRA; end // srai.w
            // ---------------- 2RI12 算术/逻辑立即 ----------------
            32'b0000001000??????????????????????: begin set_2ri; imm=se_i12; alu_op=`ALU_SLT;  end // slti
            32'b0000001001??????????????????????: begin set_2ri; imm=se_i12; alu_op=`ALU_SLTU; end // sltui
            32'b0000001010??????????????????????: begin set_2ri; imm=se_i12; alu_op=`ALU_ADD;  end // addi.w
            32'b0000001101??????????????????????: begin set_2ri; imm=ze_i12; alu_op=`ALU_AND;  end // andi
            32'b0000001110??????????????????????: begin set_2ri; imm=ze_i12; alu_op=`ALU_OR;   end // ori
            32'b0000001111??????????????????????: begin set_2ri; imm=ze_i12; alu_op=`ALU_XOR;  end // xori
            // ---------------- CSR 系统指令 (规范 §1/§5) ----------------
            // 【集成修正】三条 CSR 指令统一收在 0x03_0x 家族 ([31:24]=0x03,[23:22]=00,
            // [31:22]=0x0300)，与 andi/ori/xori([23:22]=01/10/11) 无位段别名，不再依赖
            // casez 优先级。三者靠 rj 字段 [9:5] 区分: 0=csrrd, 1=csrwr, 2..31=csrxchg。
            // 与 tools/isa_defs.py 的编码一致。
            // csrrd rd, csr_num: rj=0, 无源寄存器, CSR 读值写回 GPR
            32'b0000001100_????????????_00000_?????: begin
                rd=f_rd; reg_we=1;
                csr_num={2'b00, inst[21:10]}; csr_rd=1;
                alu_src_b_imm=1; alu_op=`ALU_COPYB; wb_sel=`WB_ALU;
            end
            // csrwr rd, csr_num: rj=1(子操作码标记), ra2=f_rd(旧值->CSR 写源),
            // imm=CSR 读值写回 GPR
            32'b0000001100_????????????_00001_?????: begin
                ra2=f_rd; re2=1; rd=f_rd; reg_we=1;
                csr_num={2'b00, inst[21:10]}; csr_wr=1;
                alu_src_b_imm=1; alu_op=`ALU_COPYB; wb_sel=`WB_ALU;
            end
            // csrxchg rd, rj, csr_num: rj>=2, ra1=f_rj(掩码), ra2=f_rd(数据);
            // WB 组合算 CSR 写
            32'b0000001100_????????????_?????_?????: begin
                ra1=f_rj; re1=1; ra2=f_rd; re2=1; rd=f_rd; reg_we=1;
                csr_num={2'b00, inst[21:10]}; csr_xchg=1;
                alu_src_b_imm=1; alu_op=`ALU_COPYB; wb_sel=`WB_ALU;
            end
            // ertn: 例外返回, 无 GPR 写, EX 级判跳 ERA + 恢复 CRMD
            32'b00000110010010100000000000000000: begin br_op=`BR_ERTN; end
            // ---------------- 访存 load ----------------
            32'b0010100000??????????????????????: begin set_2ri; imm=se_i12; alu_op=`ALU_ADD; mem_op=`MEM_LDB;  wb_sel=`WB_MEM; end // ld.b
            32'b0010100001??????????????????????: begin set_2ri; imm=se_i12; alu_op=`ALU_ADD; mem_op=`MEM_LDH;  wb_sel=`WB_MEM; end // ld.h
            32'b0010100010??????????????????????: begin set_2ri; imm=se_i12; alu_op=`ALU_ADD; mem_op=`MEM_LDW;  wb_sel=`WB_MEM; end // ld.w
            32'b0010101000??????????????????????: begin set_2ri; imm=se_i12; alu_op=`ALU_ADD; mem_op=`MEM_LDBU; wb_sel=`WB_MEM; end // ld.bu
            32'b0010101001??????????????????????: begin set_2ri; imm=se_i12; alu_op=`ALU_ADD; mem_op=`MEM_LDHU; wb_sel=`WB_MEM; end // ld.hu
            // ---------------- 访存 store (ra1=rj 基址, ra2=rd 数据源) ----------------
            32'b0010100100??????????????????????: begin // st.b
                ra1=f_rj; re1=1; ra2=f_rd; re2=1; imm=se_i12; alu_src_b_imm=1; alu_op=`ALU_ADD; mem_op=`MEM_STB;
            end
            32'b0010100101??????????????????????: begin // st.h
                ra1=f_rj; re1=1; ra2=f_rd; re2=1; imm=se_i12; alu_src_b_imm=1; alu_op=`ALU_ADD; mem_op=`MEM_STH;
            end
            32'b0010100110??????????????????????: begin // st.w
                ra1=f_rj; re1=1; ra2=f_rd; re2=1; imm=se_i12; alu_src_b_imm=1; alu_op=`ALU_ADD; mem_op=`MEM_STW;
            end
            // ---------------- 1RI20 ----------------
            32'b0001010?????????????????????????: begin // lu12i.w
                rd=f_rd; reg_we=1; imm=i20_sh; alu_src_b_imm=1; alu_op=`ALU_LUI;
            end
            32'b0001110?????????????????????????: begin // pcaddu12i
                rd=f_rd; reg_we=1; imm=i20_sh; alu_src_a_pc=1; alu_src_b_imm=1; alu_op=`ALU_ADD_PC;
            end
            // ---------------- 条件分支 (ra1=rj, ra2=rd) ----------------
            32'b010110??????????????????????????: begin ra1=f_rj; ra2=f_rd; re1=1; re2=1; imm=se_i16; br_op=`BR_EQ;  end // beq
            32'b010111??????????????????????????: begin ra1=f_rj; ra2=f_rd; re1=1; re2=1; imm=se_i16; br_op=`BR_NE;  end // bne
            32'b011000??????????????????????????: begin ra1=f_rj; ra2=f_rd; re1=1; re2=1; imm=se_i16; br_op=`BR_LT;  end // blt
            32'b011001??????????????????????????: begin ra1=f_rj; ra2=f_rd; re1=1; re2=1; imm=se_i16; br_op=`BR_GE;  end // bge
            32'b011010??????????????????????????: begin ra1=f_rj; ra2=f_rd; re1=1; re2=1; imm=se_i16; br_op=`BR_LTU; end // bltu
            32'b011011??????????????????????????: begin ra1=f_rj; ra2=f_rd; re1=1; re2=1; imm=se_i16; br_op=`BR_GEU; end // bgeu
            // ---------------- 跳转 ----------------
            32'b010011??????????????????????????: begin // jirl: rd=pc+4, 目标=rj+offs16
                ra1=f_rj; re1=1; rd=f_rd; reg_we=1; imm=se_i16; br_op=`BR_JIRL; wb_sel=`WB_PC4;
            end
            32'b010100??????????????????????????: begin // b
                imm=se_i26; br_op=`BR_ALWAYS;
            end
            32'b010101??????????????????????????: begin // bl: ra=pc+4
                reg_we=1; rd=5'd1; imm=se_i26; br_op=`BR_ALWAYS; wb_sel=`WB_PC4;
            end
            default: illegal = 1'b1;
        endcase
    end
endmodule
