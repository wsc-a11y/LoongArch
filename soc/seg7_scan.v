// ============================================================================
// seg7_scan.v —— 8 位七段数码管动态扫描驱动
//
// 输入 32 位数据 value, 以 8 个十六进制位显示在 8 个数码管上。
// 采用分时动态扫描: 用一个分频计数器轮流点亮各位。
//
// 适配 Nexys A7 / 常见共阳数码管: 段信号 seg 与位选 an 均低有效。
// 若你的开发板是共阴, 把 SEG_ACTIVE_LOW / AN_ACTIVE_LOW 改为 0。
//
// seg 位序: {dp, g, f, e, d, c, b, a}
// ============================================================================
module seg7_scan #(
    parameter CLK_HZ       = 100_000_000,
    parameter REFRESH_HZ   = 1000,          // 每位刷新率 ~1kHz * 8
    parameter SEG_ACTIVE_LOW = 1,
    parameter AN_ACTIVE_LOW  = 1
) (
    input             clk,
    input             rst_n,
    input  [31:0]     value,
    output reg [7:0]  seg,                  // {dp,g,f,e,d,c,b,a}
    output reg [7:0]  an                    // 位选
);
    // 扫描分频
    localparam DIV = CLK_HZ / (REFRESH_HZ * 8);
    reg [$clog2(DIV)-1:0] div_cnt;
    reg [2:0] sel;                          // 当前位 0..7

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            div_cnt <= 0; sel <= 0;
        end else if (div_cnt == DIV-1) begin
            div_cnt <= 0; sel <= sel + 1'b1;
        end else begin
            div_cnt <= div_cnt + 1'b1;
        end
    end

    // 当前位的 4 bit 数据
    reg [3:0] nibble;
    always @(*) begin
        case (sel)
            3'd0: nibble = value[3:0];
            3'd1: nibble = value[7:4];
            3'd2: nibble = value[11:8];
            3'd3: nibble = value[15:12];
            3'd4: nibble = value[19:16];
            3'd5: nibble = value[23:20];
            3'd6: nibble = value[27:24];
            3'd7: nibble = value[31:28];
        endcase
    end

    // 十六进制 -> 七段（高有效段, 稍后按极性反转）; 位=1 表示点亮
    reg [7:0] seg_h;
    always @(*) begin
        case (nibble)                    //     dp g f e d c b a
            4'h0: seg_h = 8'b0011_1111;
            4'h1: seg_h = 8'b0000_0110;
            4'h2: seg_h = 8'b0101_1011;
            4'h3: seg_h = 8'b0100_1111;
            4'h4: seg_h = 8'b0110_0110;
            4'h5: seg_h = 8'b0110_1101;
            4'h6: seg_h = 8'b0111_1101;
            4'h7: seg_h = 8'b0000_0111;
            4'h8: seg_h = 8'b0111_1111;
            4'h9: seg_h = 8'b0110_1111;
            4'hA: seg_h = 8'b0111_0111;
            4'hB: seg_h = 8'b0111_1100;
            4'hC: seg_h = 8'b0011_1001;
            4'hD: seg_h = 8'b0101_1110;
            4'hE: seg_h = 8'b0111_1001;
            4'hF: seg_h = 8'b0111_0001;
        endcase
    end

    // 位选（高有效: 仅当前位为 1）
    reg [7:0] an_h;
    always @(*) begin
        an_h = 8'b0000_0000;
        an_h[sel] = 1'b1;
    end

    // 按极性输出
    always @(*) begin
        seg = SEG_ACTIVE_LOW ? ~seg_h : seg_h;
        an  = AN_ACTIVE_LOW  ? ~an_h  : an_h;
    end
endmodule
