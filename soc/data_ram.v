// ============================================================================
// data_ram.v —— 数据 RAM（可综合, 异步读 / 同步写 / 字节写使能）
//
// 与 CPU 核数据接口匹配。字节写使能支持 ST.B/ST.H/ST.W。
// Vivado 会推断为分布式 RAM（异步读）; 若希望用 BRAM 可改为同步读并调整流水线。
//
// 深度默认 1024 字 (4KB)。
// ============================================================================
module data_ram #(
    parameter AW = 10
) (
    input         clk,
    input  [31:0] addr,
    input  [3:0]  we,
    input  [31:0] wdata,
    output [31:0] rdata
);
    localparam DEPTH = (1 << AW);
    reg [31:0] ram [0:DEPTH-1];

    integer i;
    initial for (i = 0; i < DEPTH; i = i + 1) ram[i] = 32'h0;

    wire [AW-1:0] widx = addr[AW+1:2];
    assign rdata = ram[widx];

    always @(posedge clk) begin
        if (we[0]) ram[widx][7:0]   <= wdata[7:0];
        if (we[1]) ram[widx][15:8]  <= wdata[15:8];
        if (we[2]) ram[widx][23:16] <= wdata[23:16];
        if (we[3]) ram[widx][31:24] <= wdata[31:24];
    end
endmodule
