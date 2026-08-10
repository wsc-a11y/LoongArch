# 基于 LoongArch（LA32R）的六级流水线 CPU

> 课程设计：用 Verilog HDL 设计一款基于 LoongArch 精简指令集的六级流水线 CPU，
> 实现 **50 条指令**（含乘除法与中断扩展），合理处理数据/控制/结构冒险，具备性能优化策略，
> 支持**定时器 / 按键中断**，可综合下载到 Xilinx FPGA（Vivado），并在开发板上用
> **数码管 + LED + 拨码开关 + 按钮**运行自测程序、验证全部指令与中断。

本项目覆盖从逻辑门到完整处理器的设计链条，贯穿数字逻辑、计算机组成原理、
计算机体系结构三门课程的核心内容。

---

## 1. 特性一览

| 方面 | 内容 |
|------|------|
| 指令集 | LoongArch **LA32R**，32 位数据通路，50 条真实编码指令 |
| 流水线 | 六级：`IF1 → IF2 → ID → EX → MEM → WB` |
| 乘除法 | 迭代式多周期乘法器（移位-加）+ 恢复余数除法器，`start/busy/done` 握手 |
| 中断 | CSR 指令（`csrrd/csrwr/csrxchg/ertn`）+ 定时器 & 按键中断，提交点响应、无嵌套、无仲裁 |
| 数据冒险 | EX/MEM、MEM/WB 全前递；load-use 停顿 1 拍 |
| 控制冒险 | 分支在 EX 级判定，静态预测“不跳转”，误预测冲刷 3 级；中断/ertn 冲刷 5 级 |
| 结构冒险 | 乘除多周期期间冻结前段、向 MEM 注气泡 |
| 外设 | 内存映射 I/O：拨码开关（读）、LED（写）、七段数码管（写）、按键（读/中断） |
| 目标板 | Nexys A7-100T（Artix-7 XC7A100T），提供 `.xdc` 约束 |
| 验证 | Python 黄金模型 ↔ RTL 自校验 testbench，**双向逐字节比对，已 PASS**（46 条回归底线） |

---

## 2. 目录结构

```
LoongArch/
├─ README.md                  本文件
├─ Makefile / run_sim.sh      一键汇编 + 仿真
├─ docs/                      详细设计文档（中文）
│   ├─ 01_架构设计.md
│   ├─ 02_指令集.md
│   ├─ 03_冒险处理.md
│   ├─ 04_性能优化.md
│   ├─ 05_仿真与上板.md
│   └─ 06_中断设计.md          中断扩展设计（CSR、响应时序、验证、上板）
├─ rtl/                       可综合 RTL
│   ├─ defines.vh             全局参数与控制编码
│   ├─ csr.v                  控制与状态寄存器（中断相关，中断团队提供）
│   ├─ regfile.v              寄存器堆（写优先旁路）
│   ├─ alu.v                  算术逻辑单元
│   ├─ multiplier.v           迭代乘法器
│   ├─ divider.v              恢复余数除法器
│   ├─ mul_div_unit.v         乘除封装（start/busy/done）
│   ├─ decoder.v              译码 + 控制信号
│   ├─ forwarding.v           数据前递单元
│   ├─ hazard.v               冒险检测与流水线控制
│   └─ cpu_core.v             六级流水线顶层内核
├─ soc/                       上板 SoC
│   ├─ inst_rom.v             指令 ROM（可综合）
│   ├─ data_ram.v             数据 RAM（字节写使能）
│   ├─ seg7_scan.v            8 位数码管动态扫描
│   ├─ soc_top.v              FPGA 顶层（CPU + 存储 + MMIO + 按键中断源）
│   └─ constraints/nexys_a7.xdc
├─ sim/                       仿真
│   ├─ mem_sim.v              仿真存储器模型
│   └─ tb_cpu.v               自校验测试平台
├─ tools/                     Python 工具链
│   ├─ isa_defs.py            指令编码表（单一事实来源）
│   ├─ assembler.py           两趟汇编器
│   └─ isa_sim.py             黄金 ISA 模型
└─ test/
    ├─ test.S                 自测程序（覆盖 50 条指令 + 中断场景）
    ├─ test.hex               汇编产物（供 $readmemh）
    ├─ test.hex.lst           反汇编清单
    └─ expected.txt           黄金模型参考结果
```

---

## 3. 快速开始

### 3.1 仿真（推荐先跑通）

需要 **Python 3** 与 **Icarus Verilog**。本项目在 `./.env-eda` 内置了一份本地
iverilog（脚本会自动优先使用），也可用系统自带的 `iverilog/vvp`。

```bash
# 方式一：一键脚本
bash run_sim.sh

# 方式二：Make
make sim
```

流程为：汇编 `test/test.S` → 黄金模型生成 `test/expected.txt` →
编译 RTL + testbench → 运行并逐项比对。成功时打印：

```
>>> TEST PASSED  (mem[0xFC]=50415353, cycles=555)
```

其中 `0x50415353` 即 ASCII "PASS"，是自测程序全部指令通过后写入的魔数。

### 3.2 上板（Vivado）

1. 新建工程，器件选 `xc7a100tcsg324-1`（Nexys A7-100T）。
2. 添加源文件：`rtl/*.v`、`soc/*.v`，顶层设为 `soc_top`。
3. 添加约束：`soc/constraints/nexys_a7.xdc`。
4. 将 `test/test.hex` 放到综合可访问路径（`inst_rom` 默认 `$readmemh("test.hex")`，
   可在综合设置中把该文件加入工程，或改 `INIT_FILE` 参数为绝对路径）。
5. 综合 → 实现 → 生成 bitstream → 下载。

上板交互见 [docs/05_仿真与上板.md](docs/05_仿真与上板.md) 与 [docs/06_中断设计.md](docs/06_中断设计.md)：

- `sw[2:0]` 选择数码管显示内容（000 程序结果 / 001 PASS 标志 / 010 当前 PC / 011 LED 寄存器 /
  100 中断计数显示寄存器；兼容原 `sw[1:0]` 前 4 项）；
- `led[15]` 点亮表示程序运行到停机点（全部指令通过）；`led[13]` 表示按键中断活动；
- 复位使用板上 **CPU RESET** 按钮（C12，低有效）；按键演示用 **btnC**（N17）；
- 定时器 / 按键中断演示步骤见 [docs/06_中断设计.md](docs/06_中断设计.md) 第 9 节。

---

## 4. 环境说明与验证边界（如实标注）

- 本机**未安装 Vivado**，因此综合/上板需读者在自己的 Vivado 环境完成；RTL 与约束
  均按可综合规范编写（无仿真专用语法进入 `rtl/`、`soc/`）。
- RTL 功能正确性已在 **Icarus Verilog** 上通过自校验 testbench 验证：CPU 实际执行结果
  与独立的 Python 黄金模型**逐寄存器、逐内存字**比对，全部一致（555 拍，PASS）。
- 汇编器、黄金模型、RTL 译码器三方共享同一张编码表
  （[tools/isa_defs.py](tools/isa_defs.py) 为单一事实来源），保证“编码一致性”。

详细设计请阅读 [docs/](docs/) 下的六篇文档。
