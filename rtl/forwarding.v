// ============================================================================
// forwarding.v —— 数据前递单元（组合逻辑）
//
// 为 EX 级的两个源操作数选择数据来源, 优先级 EX/MEM 结果 > MEM/WB 结果 > 寄存器堆。
// 覆盖两级前递路径:
//   - MEM 级（上一条指令, 距离 1）: 若其写回且目标匹配, 前递其 ALU/乘除结果
//   - WB 级（上两条指令, 距离 2）: 前递其最终写回数据
//
// 注意: load 的数据在 MEM 级末尾才就绪, 因此 “load 紧跟使用” 的相关无法靠前递解决,
//       需由 hazard 单元停顿一拍, 之后即可从 WB 级前递（本模块处理）。
//
// fwd_sel 编码: 0=寄存器堆原值, 1=来自 MEM 级, 2=来自 WB 级
// ============================================================================
`include "defines.vh"

module forwarding (
    // EX 级源寄存器
    input  [4:0]   ex_ra1,
    input  [4:0]   ex_ra2,
    input          ex_re1,
    input          ex_re2,

    // MEM 级（EX/MEM 流水寄存器）写回信息
    input          mem_reg_we,
    input  [4:0]   mem_rd,
    input          mem_is_load,  // MEM 级为 load: 其结果此刻尚不在 result 寄存器中,
                                  // 不可从 MEM 级前递（由 load-use 停顿保证不会被需要）

    // WB 级（MEM/WB 流水寄存器）写回信息
    input          wb_reg_we,
    input  [4:0]   wb_rd,

    output [1:0]   fwd_a,   // 源1 前递选择
    output [1:0]   fwd_b    // 源2 前递选择
);
    wire mem_fwd_ok = mem_reg_we && (mem_rd != 5'd0) && ~mem_is_load;

    // 源1: 优先 MEM 级(距离1), 其次 WB 级(距离2)
    assign fwd_a =
        (ex_re1 && mem_fwd_ok && (mem_rd == ex_ra1))                     ? 2'd1 :
        (ex_re1 && wb_reg_we  && (wb_rd  != 5'd0) && (wb_rd  == ex_ra1)) ? 2'd2 :
                                                                          2'd0;
    // 源2
    assign fwd_b =
        (ex_re2 && mem_fwd_ok && (mem_rd == ex_ra2))                     ? 2'd1 :
        (ex_re2 && wb_reg_we  && (wb_rd  != 5'd0) && (wb_rd  == ex_ra2)) ? 2'd2 :
                                                                          2'd0;
endmodule
