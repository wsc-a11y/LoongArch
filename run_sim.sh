#!/usr/bin/env bash
# =============================================================================
# run_sim.sh —— 一键仿真脚本（LoongArch LA32R 六级流水线 CPU）
#
# 流程:
#   1) 汇编:   test/test.S            -> test/test.hex
#   2) 黄金模型: test/test.hex        -> test/expected.txt （参考寄存器/内存）
#   3) 编译:   rtl/*.v + sim/*.v      -> sim/sim.vvp   （Icarus Verilog）
#   4) 运行:   vvp sim/sim.vvp        （testbench 自动逐项比对, 打印 PASS/FAIL）
#
# 依赖: Python 3、Icarus Verilog (iverilog / vvp)。
#
# 工具路径可用环境变量覆盖（本项目在 ./.env-eda 里装了本地 iverilog）:
#   IVERILOG=./.env-eda/Library/bin/iverilog \
#   VVP=./.env-eda/Library/bin/vvp \
#   PYTHON=python  bash run_sim.sh
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

# PYTHON 默认用 landmark 环境（项目约定，禁止系统 python/base 环境）；可用环境变量覆盖
PYTHON="${PYTHON:-D:/miniconda/envs/landmark/python.exe}"
IVERILOG="${IVERILOG:-iverilog}"
VVP="${VVP:-vvp}"

# 若未显式指定, 且本地虚拟环境存在 iverilog, 则优先使用它
if [ "$IVERILOG" = "iverilog" ] && [ -x "./.env-eda/Library/bin/iverilog" ]; then
    IVERILOG="./.env-eda/Library/bin/iverilog"
    VVP="./.env-eda/Library/bin/vvp"
fi

RTL_SRCS="rtl/regfile.v rtl/alu.v rtl/multiplier.v rtl/divider.v rtl/mul_div_unit.v \
          rtl/decoder.v rtl/forwarding.v rtl/hazard.v rtl/cpu_core.v rtl/csr.v"
SIM_SRCS="sim/mem_sim.v sim/tb_cpu.v"

echo "==> [1/4] 汇编 test/test.S"
"$PYTHON" tools/assembler.py test/test.S -o test/test.hex

echo "==> [2/4] 黄金模型生成参考结果 test/expected.txt"
"$PYTHON" tools/isa_sim.py test/test.hex -o test/expected.txt

echo "==> [3/4] 编译 RTL + testbench (Icarus Verilog)"
# -I rtl : 让 `include "defines.vh"` 能被找到
"$IVERILOG" -g2012 -I rtl -o sim/sim.vvp $RTL_SRCS $SIM_SRCS

echo "==> [4/4] 运行仿真"
"$VVP" sim/sim.vvp
