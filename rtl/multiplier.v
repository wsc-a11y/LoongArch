// ============================================================================
// multiplier.v —— 迭代式 32x32 -> 64 位乘法器（移位-加）
//
// 多周期实现（约 32 拍）, 体现“多周期功能部件”并节省 DSP。
// 通过符号预处理支持有符号/无符号:
//   - is_signed=1: 对负操作数取绝对值, 结果按异或符号取反
//   - is_signed=0: 直接无符号相乘
// 输出 64 位乘积 product, 由上层选择低 32 位 (MUL) 或高 32 位 (MULH/MULHU)。
//
// 握手: start 拉高一拍启动; busy 期间保持; done 在结果就绪当拍拉高。
// ============================================================================
`include "defines.vh"

module multiplier (
    input               clk,
    input               rst_n,
    input               start,
    input               is_signed,
    input  [31:0]       a,
    input  [31:0]       b,
    output reg          busy,
    output reg          done,
    output reg [63:0]   product
);
    localparam IDLE = 1'b0, CALC = 1'b1;
    reg        state;
    reg [5:0]  cnt;          // 0..32
    reg [63:0] acc;          // 累加器 / 部分积
    reg [31:0] mcand_lo;     // 被乘数的绝对值（左移端）
    reg [31:0] mplier;       // 乘数的绝对值（逐位判断）
    reg        neg_result;   // 结果需要取反

    wire        a_neg = is_signed & a[31];
    wire        b_neg = is_signed & b[31];
    wire [31:0] a_abs = a_neg ? (~a + 1'b1) : a;
    wire [31:0] b_abs = b_neg ? (~b + 1'b1) : b;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= IDLE; busy <= 1'b0; done <= 1'b0;
            product <= 64'd0; cnt <= 6'd0; acc <= 64'd0;
            mcand_lo <= 32'd0; mplier <= 32'd0; neg_result <= 1'b0;
        end else begin
            done <= 1'b0;
            case (state)
                IDLE: begin
                    if (start) begin
                        acc        <= 64'd0;
                        mcand_lo   <= a_abs;
                        mplier     <= b_abs;
                        neg_result <= a_neg ^ b_neg;
                        cnt        <= 6'd0;
                        busy       <= 1'b1;
                        state      <= CALC;
                    end
                end
                CALC: begin
                    if (cnt == 6'd32) begin
                        product <= neg_result ? (~acc + 1'b1) : acc;
                        busy    <= 1'b0;
                        done    <= 1'b1;
                        state   <= IDLE;
                    end else begin
                        // 若乘数当前最低位为 1, 累加被乘数（按位权左移 cnt）
                        if (mplier[0])
                            acc <= acc + ({32'd0, mcand_lo} << cnt);
                        mplier <= mplier >> 1;
                        cnt    <= cnt + 1'b1;
                    end
                end
            endcase
        end
    end
endmodule
