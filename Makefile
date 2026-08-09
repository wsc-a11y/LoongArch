# =============================================================================
# Makefile —— LoongArch LA32R 六级流水线 CPU 课程设计
#
# 常用目标:
#   make            等同 make sim
#   make asm        汇编 test/test.S -> test/test.hex
#   make golden     跑黄金模型 -> test/expected.txt
#   make sim        编译 RTL+testbench 并运行, 自动比对 (PASS/FAIL)
#   make wave       用 GTKWave 打开波形 sim/wave.vcd
#   make selfcheck  运行工具链自检 (isa_defs 编码往返)
#   make clean      删除生成的中间文件
#
# 工具路径可覆盖:  make sim IVERILOG=iverilog VVP=vvp PYTHON=python
# 若存在本地虚拟环境 ./.env-eda 则自动优先使用其中的 iverilog/vvp。
# =============================================================================

PYTHON  ?= python

# 本地虚拟环境优先
LOCAL_IVERILOG := ./.env-eda/Library/bin/iverilog
LOCAL_VVP      := ./.env-eda/Library/bin/vvp
ifneq ($(wildcard $(LOCAL_IVERILOG)*),)
IVERILOG ?= $(LOCAL_IVERILOG)
VVP      ?= $(LOCAL_VVP)
else
IVERILOG ?= iverilog
VVP      ?= vvp
endif

GTKWAVE ?= gtkwave

RTL_SRCS := rtl/regfile.v rtl/alu.v rtl/multiplier.v rtl/divider.v \
            rtl/mul_div_unit.v rtl/decoder.v rtl/forwarding.v \
            rtl/hazard.v rtl/cpu_core.v
SIM_SRCS := sim/mem_sim.v sim/tb_cpu.v

HEX      := test/test.hex
EXPECTED := test/expected.txt
VVP_OUT  := sim/sim.vvp
WAVE     := sim/wave.vcd

.PHONY: all sim asm golden wave selfcheck clean

all: sim

# ---- 1) 汇编 ----
$(HEX): test/test.S tools/assembler.py tools/isa_defs.py
	$(PYTHON) tools/assembler.py test/test.S -o $(HEX)

asm: $(HEX)

# ---- 2) 黄金模型参考结果 ----
$(EXPECTED): $(HEX) tools/isa_sim.py tools/isa_defs.py
	$(PYTHON) tools/isa_sim.py $(HEX) -o $(EXPECTED)

golden: $(EXPECTED)

# ---- 3) 编译 RTL + testbench ----
$(VVP_OUT): $(RTL_SRCS) $(SIM_SRCS) rtl/defines.vh
	$(IVERILOG) -g2012 -I rtl -o $(VVP_OUT) $(RTL_SRCS) $(SIM_SRCS)

# ---- 4) 运行仿真 (依赖 hex + expected + 编译产物) ----
sim: $(HEX) $(EXPECTED) $(VVP_OUT)
	$(VVP) $(VVP_OUT)

# ---- 波形 ----
wave: $(WAVE)
	$(GTKWAVE) $(WAVE) &

# ---- 工具链自检 (编码表往返一致性) ----
selfcheck:
	$(PYTHON) tools/isa_defs.py

clean:
	-rm -f $(HEX) $(EXPECTED) $(VVP_OUT) $(WAVE) test/test.hex.lst
