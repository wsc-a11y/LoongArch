// ============================================================================
// defines.vh —— 全局参数与控制编码
//
// 本文件是 RTL 侧的“真相来源”，其指令主操作码需与 tools/isa_defs.py 一致。
// 译码器 (decoder.v) 用这里的 OPC_* 常量识别指令。
// ============================================================================
`ifndef LA32R_DEFINES_VH
`define LA32R_DEFINES_VH

// ---- 数据/地址宽度 ----
`define XLEN        32
`define REG_ADDR_W  5
`define REG_NUM     32

// ---- 复位入口 ----
`define PC_RESET    32'h0000_0000

// ---- ALU 操作编码（内部微操作，非指令码） ----
`define ALU_ADD     5'd0
`define ALU_SUB     5'd1
`define ALU_SLT     5'd2
`define ALU_SLTU    5'd3
`define ALU_AND     5'd4
`define ALU_OR      5'd5
`define ALU_XOR     5'd6
`define ALU_NOR     5'd7
`define ALU_SLL     5'd8
`define ALU_SRL     5'd9
`define ALU_SRA     5'd10
`define ALU_LUI     5'd11   // 直接送 imm<<12（imm 已在译码时左移）
`define ALU_ADD_PC  5'd12   // pc + imm（pcaddu12i）
`define ALU_COPYB   5'd13   // 直接输出 operand B
`define ALU_NOP     5'd31

// ---- 乘除操作编码 ----
`define MD_MUL      3'd0    // 低32位, 有符号
`define MD_MULH     3'd1    // 高32位, 有符号
`define MD_MULHU    3'd2    // 高32位, 无符号
`define MD_DIV      3'd3    // 商, 有符号
`define MD_MOD      3'd4    // 余, 有符号
`define MD_DIVU     3'd5    // 商, 无符号
`define MD_MODU     3'd6    // 余, 无符号

// ---- 分支类型编码（EX 级判定） ----
`define BR_NONE     4'd0
`define BR_EQ       4'd1
`define BR_NE       4'd2
`define BR_LT       4'd3
`define BR_GE       4'd4
`define BR_LTU      4'd5
`define BR_GEU      4'd6
`define BR_ALWAYS   4'd7    // b / bl (无条件, PC 相对)
`define BR_JIRL     4'd8    // jirl (rj + offs, 间接)
`define BR_ERTN     4'd9    // ertn (例外返回, EX 级跳 ERA, 恢复 CRMD)

// ---- 访存类型编码 ----
`define MEM_NONE    4'd0
`define MEM_LDB     4'd1
`define MEM_LDH     4'd2
`define MEM_LDW     4'd3
`define MEM_LDBU    4'd4
`define MEM_LDHU    4'd5
`define MEM_STB     4'd6
`define MEM_STH     4'd7
`define MEM_STW     4'd8

// ---- 写回数据来源 ----
`define WB_ALU      2'd0
`define WB_MEM      2'd1
`define WB_MULDIV   2'd2
`define WB_PC4      2'd3    // 返回地址(bl/jirl)

// ---- 立即数类型（供符号扩展选择） ----
`define IMM_NONE    3'd0
`define IMM_SI12    3'd1
`define IMM_UI12    3'd2    // andi/ori/xori 零扩展
`define IMM_UI5     3'd3    // 移位量
`define IMM_SI20    3'd4    // lu12i.w / pcaddu12i (值即 20 位，左移在 ALU 处理)
`define IMM_OFFS16  3'd5
`define IMM_OFFS26  3'd6

`endif
