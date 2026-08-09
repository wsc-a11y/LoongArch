// ============================================================================
// mul_div_unit.v —— 乘除法功能部件封装
//
// 把 multiplier 与 divider 整合为统一的 start/busy/done 接口, 供 EX 级调用。
// 根据 md_op 选择有符号/无符号, 并从 64 位乘积或商/余中挑出目标结果。
//
// 时序: EX 级检测到乘除指令且该指令刚进入 EX 时拉高 start 一拍;
//       busy 期间流水线冻结（由 hazard 单元据 busy 生成 stall）;
//       done 当拍 result 有效, 锁存进入 MEM 级。
// ============================================================================
`include "defines.vh"

module mul_div_unit (
    input               clk,
    input               rst_n,
    input               start,       // 启动一拍
    input  [2:0]        md_op,       // MD_* 编码
    input  [31:0]       a,           // rj
    input  [31:0]       b,           // rk
    output              busy,
    output              done,
    output reg [31:0]   result
);
    wire is_mul = (md_op == `MD_MUL) || (md_op == `MD_MULH) || (md_op == `MD_MULHU);
    wire is_div = ~is_mul;

    wire mul_signed = (md_op == `MD_MUL) || (md_op == `MD_MULH);
    wire div_signed = (md_op == `MD_DIV) || (md_op == `MD_MOD);

    // ---- 乘法器 ----
    wire        mul_busy, mul_done;
    wire [63:0] mul_product;
    multiplier u_mul (
        .clk(clk), .rst_n(rst_n),
        .start(start & is_mul),
        .is_signed(mul_signed),
        .a(a), .b(b),
        .busy(mul_busy), .done(mul_done),
        .product(mul_product)
    );

    // ---- 除法器 ----
    wire        div_busy, div_done;
    wire [31:0] div_q, div_r;
    divider u_div (
        .clk(clk), .rst_n(rst_n),
        .start(start & is_div),
        .is_signed(div_signed),
        .a(a), .b(b),
        .busy(div_busy), .done(div_done),
        .quotient(div_q), .remainder(div_r)
    );

    assign busy = mul_busy | div_busy;
    assign done = mul_done | div_done;

    // ---- 结果选择 ----
    // 需记住本次运算类型（start 时锁存）, 因为 done 时 md_op 可能已变
    reg [2:0] op_latched;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) op_latched <= 3'd0;
        else if (start) op_latched <= md_op;
    end

    always @(*) begin
        case (op_latched)
            `MD_MUL:   result = mul_product[31:0];
            `MD_MULH:  result = mul_product[63:32];
            `MD_MULHU: result = mul_product[63:32];
            `MD_DIV:   result = div_q;
            `MD_MOD:   result = div_r;
            `MD_DIVU:  result = div_q;
            `MD_MODU:  result = div_r;
            default:   result = 32'd0;
        endcase
    end
endmodule
