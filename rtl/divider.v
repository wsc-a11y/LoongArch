// ============================================================================
// divider.v —— 迭代式 32 位恢复余数除法器
//
// 多周期实现（约 33 拍）。有符号版本对操作数取绝对值, 结果按 LA32R 语义修正符号:
//   商符号 = 被除数符号 ^ 除数符号
//   余数符号 = 被除数符号（向零取整）
//
// 除零处理（与黄金模型 isa_sim.py 保持一致）:
//   商 = 0xFFFFFFFF, 余数 = 被除数
//
// 实现要点: 工作寄存器 rem_div 为 65 位 = {余数[32:0], 被除数/商[31:0]}。
//   每拍把整体左移一位, 取高 33 位与除数比较, >= 则相减且商位置 1。
//   余数部分用 33 位是必要的: 移位后 2*rem+bit 可能超出 32 位。
//
// 握手同 multiplier: start / busy / done。
// ============================================================================
`include "defines.vh"

module divider (
    input               clk,
    input               rst_n,
    input               start,
    input               is_signed,
    input  [31:0]       a,          // 被除数 dividend
    input  [31:0]       b,          // 除数 divisor
    output reg          busy,
    output reg          done,
    output reg [31:0]   quotient,
    output reg [31:0]   remainder
);
    localparam IDLE = 2'd0, CALC = 2'd1, FINISH = 2'd2;
    reg [1:0]  state;
    reg [5:0]  cnt;              // 0..32
    reg [64:0] rem_div;         // [64:32]=当前余数(33位), [31:0]=剩余被除数位/商
    reg [31:0] divisor_abs;
    reg        q_neg, r_neg;    // 结果符号修正
    reg        div_by_zero;
    reg [31:0] dividend_orig;   // 保留原始被除数（除零时余数=被除数）

    wire        a_neg = is_signed & a[31];
    wire        b_neg = is_signed & b[31];
    wire [31:0] a_abs = a_neg ? (~a + 1'b1) : a;
    wire [31:0] b_abs = b_neg ? (~b + 1'b1) : b;

    // 试减: 把 65 位寄存器左移一位后的高 33 位（= rem_div[63:31]）与除数比较
    wire [32:0] rem_shifted = rem_div[63:31];
    wire        ge = (rem_shifted >= {1'b0, divisor_abs});
    wire [32:0] rem_sub = rem_shifted - {1'b0, divisor_abs};

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= IDLE; busy <= 1'b0; done <= 1'b0;
            quotient <= 32'd0; remainder <= 32'd0;
            cnt <= 6'd0; rem_div <= 65'd0;
            divisor_abs <= 32'd0; q_neg <= 1'b0; r_neg <= 1'b0;
            div_by_zero <= 1'b0; dividend_orig <= 32'd0;
        end else begin
            done <= 1'b0;
            case (state)
                IDLE: begin
                    if (start) begin
                        busy          <= 1'b1;
                        dividend_orig <= a;
                        div_by_zero   <= (b == 32'd0);
                        divisor_abs   <= b_abs;
                        rem_div       <= {33'd0, a_abs};
                        q_neg         <= a_neg ^ b_neg;
                        r_neg         <= a_neg;
                        cnt           <= 6'd0;
                        state         <= CALC;
                    end
                end
                CALC: begin
                    if (div_by_zero || (cnt == 6'd32)) begin
                        state <= FINISH;
                    end else begin
                        if (ge)
                            rem_div <= {rem_sub, rem_div[30:0], 1'b1};
                        else
                            rem_div <= {rem_shifted, rem_div[30:0], 1'b0};
                        cnt <= cnt + 1'b1;
                    end
                end
                FINISH: begin
                    if (div_by_zero) begin
                        quotient  <= 32'hFFFF_FFFF;
                        remainder <= dividend_orig;
                    end else begin
                        // rem_div[63:32]=余数(高位为0), rem_div[31:0]=商
                        quotient  <= q_neg ? (~rem_div[31:0]  + 1'b1) : rem_div[31:0];
                        remainder <= r_neg ? (~rem_div[63:32] + 1'b1) : rem_div[63:32];
                    end
                    busy  <= 1'b0;
                    done  <= 1'b1;
                    state <= IDLE;
                end
            endcase
        end
    end
endmodule
