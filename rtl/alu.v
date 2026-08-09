// ============================================================================
// alu.v —— 算术逻辑单元（单周期组合逻辑）
//
// 负责所有非乘除运算, 以及分支比较所需的标志。
// 移位量取 operand_b 低 5 位（LA32R 语义）。
// ============================================================================
`include "defines.vh"

module alu (
    input  [4:0]           alu_op,
    input  [`XLEN-1:0]     a,        // operand A
    input  [`XLEN-1:0]     b,        // operand B
    input  [`XLEN-1:0]     pc,       // 供 ALU_ADD_PC 使用
    output reg [`XLEN-1:0] result
);
    wire [4:0]  shamt = b[4:0];
    wire signed [`XLEN-1:0] a_s = a;
    wire signed [`XLEN-1:0] b_s = b;

    always @(*) begin
        case (alu_op)
            `ALU_ADD:    result = a + b;
            `ALU_SUB:    result = a - b;
            `ALU_SLT:    result = (a_s < b_s) ? 32'd1 : 32'd0;
            `ALU_SLTU:   result = (a < b)     ? 32'd1 : 32'd0;
            `ALU_AND:    result = a & b;
            `ALU_OR:     result = a | b;
            `ALU_XOR:    result = a ^ b;
            `ALU_NOR:    result = ~(a | b);
            `ALU_SLL:    result = a << shamt;
            `ALU_SRL:    result = a >> shamt;
            `ALU_SRA:    result = a_s >>> shamt;
            `ALU_LUI:    result = b;              // b 已是 imm<<12
            `ALU_ADD_PC: result = pc + b;         // pcaddu12i: pc + (imm<<12)
            `ALU_COPYB:  result = b;
            default:     result = 32'd0;
        endcase
    end
endmodule
