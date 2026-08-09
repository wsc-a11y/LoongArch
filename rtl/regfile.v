// ============================================================================
// regfile.v —— 32 x 32 位通用寄存器堆
//
// 特性:
//   - 两读一写
//   - r0 恒为 0（写 r0 无效, 读 r0 恒 0）
//   - 写优先旁路: 当 WB 级正在写、ID 级正在读同一寄存器时, 读端口直接返回写数据,
//     消除 “WB->ID 同拍相关”, 无需额外前递逻辑。
// ============================================================================
`include "defines.vh"

module regfile (
    input                       clk,
    input                       rst_n,

    // 读端口（组合读, ID 级）
    input  [`REG_ADDR_W-1:0]    raddr1,
    output [`XLEN-1:0]          rdata1,
    input  [`REG_ADDR_W-1:0]    raddr2,
    output [`XLEN-1:0]          rdata2,

    // 写端口（WB 级, 时钟上升沿写入）
    input                       we,
    input  [`REG_ADDR_W-1:0]    waddr,
    input  [`XLEN-1:0]          wdata
);
    reg [`XLEN-1:0] regs [0:`REG_NUM-1];
    integer i;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (i = 0; i < `REG_NUM; i = i + 1)
                regs[i] <= {`XLEN{1'b0}};
        end else if (we && (waddr != {`REG_ADDR_W{1'b0}})) begin
            regs[waddr] <= wdata;
        end
    end

    // 读端口 1（写优先旁路）
    assign rdata1 = (raddr1 == {`REG_ADDR_W{1'b0}}) ? {`XLEN{1'b0}} :
                    (we && (waddr == raddr1))       ? wdata :
                                                      regs[raddr1];

    // 读端口 2（写优先旁路）
    assign rdata2 = (raddr2 == {`REG_ADDR_W{1'b0}}) ? {`XLEN{1'b0}} :
                    (we && (waddr == raddr2))       ? wdata :
                                                      regs[raddr2];
endmodule
