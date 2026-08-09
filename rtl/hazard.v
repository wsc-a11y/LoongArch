// ============================================================================
// hazard.v —— 冒险检测与流水线控制（纯组合）
//
// 检测三类冒险并生成流水线控制:
//   1) load-use 数据冒险: EX 级为 load 且其目的寄存器 = ID 级在用源
//        -> 冻结前段(PC/IF1/IF2/IF2ID) 一拍, 向 ID/EX 注气泡
//   2) 乘除多周期冒险: EX 级乘除部件未完成
//        -> 冻结前段与 EX(保持 ID/EX), 向 EX/MEM 注气泡
//   3) 控制冒险: EX 级判定分支/跳转发生（predict-not-taken 误预测）
//        -> 冲刷 IF1/IF2、IF2/ID、ID/EX 三级
//
// 说明: 三类冒险两两互斥（同一时刻 EX 只有一条指令: 要么 load、要么乘除、要么分支）,
//       因此控制信号无需复杂优先级仲裁。
// ============================================================================
`include "defines.vh"

module hazard (
    // ID 级源寄存器（已按 valid 门控）
    input          id_re1,
    input  [4:0]   id_ra1,
    input          id_re2,
    input  [4:0]   id_ra2,

    // EX 级状态
    input          ex_is_load,
    input  [4:0]   ex_rd,
    input          ex_is_muldiv,
    input          md_done,

    // 分支结果
    input          branch_taken,

    // ---- 输出控制 ----
    output         stall_front,   // 冻结 PC / IF1_IF2 / IF2_ID
    output         bubble_idex,   // ID/EX 注气泡（load-use）
    output         hold_idex,     // 保持 ID/EX（乘除忙, 把指令留在 EX）
    output         bubble_exmem,  // EX/MEM 注气泡（乘除忙）
    output         flush_fetch    // 冲刷取指三级（分支跳转）
);
    // load-use: EX 是 load, 目的非 r0, 且与 ID 级任一在用源相同
    wire load_use = ex_is_load && (ex_rd != 5'd0) &&
                    ((id_re1 && (id_ra1 == ex_rd)) ||
                     (id_re2 && (id_ra2 == ex_rd)));

    // 乘除忙: EX 是乘除且尚未完成（done 当拍放行）
    wire md_stall = ex_is_muldiv && !md_done;

    assign stall_front  = load_use | md_stall;
    assign bubble_idex  = load_use;
    assign hold_idex    = md_stall;
    assign bubble_exmem = md_stall;
    assign flush_fetch  = branch_taken;
endmodule
