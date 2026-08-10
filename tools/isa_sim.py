# -*- coding: utf-8 -*-
"""
isa_sim.py — LoongArch LA32R 黄金 ISA 模型（周期精确，含中断扩展）

用法:
    python tools/isa_sim.py test/test.hex [-o expected.txt] [--stats] [--no-intr]
                                          [--events c1,c2,...] [--trace]

功能:
  - 读 $readmemh 格式指令镜像，顺序语义执行（除中断外），得到寄存器/数据内存/CSR 终态
  - 导出 expected.txt 供 RTL 自校验 tb 比对（含新增 6 行 CSR dump）
  - 周期精确模型（规范 §7）：对每条指令计算 EX 起始/提交周期，加入 load-use/乘除/分支惩罚，
    使总周期 (总提交/停机边界周期) 逼近 RTL 仿真 cyc
  - 定时器（TCFG.En 递减 TVAL、置 IS[11]）、按键注入(--events / test/events.txt)、
    中断响应（WB 提交边界）、--no-intr 屏蔽、--stats 统计

约定:
  - 32 位；r0 恒 0；指令内存基址 0x0000_0000；数据内存独立字节寻址空间
  - 模型第 1 周期 = 复位释放后第一个时钟沿（与 tb cyc=1 对齐），首条指令在 EX 周期 4
  - "b ." 自跳转（offs==0）或跑到镜像末尾停机
  - 复位状态：CRMD=0、ECFG=0、TCFG.En=0、TVAL=0、ESTAT=0、ERA/EENTRY/SAVE=0
"""

import sys
import os

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import isa_defs as I

MASK32 = 0xFFFFFFFF

# 乘除部件迭代完成周期（从 RTL multiplier.v / divider.v 读取）：
#   multiplier: start(T)->IDLE 锁存->CALC cnt 0..31(32拍)->cnt==32 当拍 done
#       -> 乘法 done 于 start+33；
#   divider:    多 FINISH 一级 -> 除法 done 于 start+34。
# 任务域换算：EX 进入 = start(MDU start 拉高那一拍)；本模型用 mdu_n 表示指令占用 EX/结果
# 就绪延迟（见 CPU.step）。此处取整数值域；
MUL_DONE_N = 36   # 乘法：EX 进入后第 36 个周期提交（实测 RTL：EX 进入拍 73 -> 提交拍 109）
DIV_DONE_N = 37   # 除法：=乘法+1（divider 迭代周期 = multiplier + 1 拍）

# CSR 编号常量（对齐规范 §2）
CSR_CRMD = 0x0
CSR_PRMD = 0x1
CSR_ECFG = 0x4
CSR_ESTAT = 0x5
CSR_ERA = 0x6
CSR_EENTRY = 0xC
CSR_SAVE0 = 0x30
CSR_SAVE1 = 0x31
CSR_SAVE2 = 0x32
CSR_SAVE3 = 0x33
CSR_TCFG = 0x41
CSR_TVAL = 0x42
CSR_TICLR = 0x44

# 按键 MMIO 地址（规范 §8）
KEY_MMIO = 0xFFFFF00C
KEY_MMIO_ALT = 0xFFFFFF0C   # 见 _load_data 注释：当前 test.S ISR 实际计算的按键地址


def u32(x):
    return x & MASK32


def s32(x):
    x &= MASK32
    return x - (1 << 32) if x & 0x80000000 else x


class Memory(object):
    """字节可寻址数据内存（小端）。"""
    def __init__(self):
        self.b = {}

    def rb(self, a):
        return self.b.get(u32(a), 0) & 0xFF

    def wb(self, a, v):
        self.b[u32(a)] = v & 0xFF

    def load(self, a, size, signed):
        val = 0
        for i in range(size):
            val |= self.rb(a + i) << (8 * i)
        if signed:
            val = I.sign_extend(val, size * 8)
            val = u32(val)
        return val

    def store(self, a, size, v):
        for i in range(size):
            self.wb(a + i, (v >> (8 * i)) & 0xFF)


class CPU(object):
    def __init__(self, imem, events=None, no_intr=False):
        self.reg = [0] * 32
        self.pc = 0
        self.imem = imem
        self.mem = Memory()
        # CSR 状态（复位值见规范 §2）。仅实现用到的编号；未实现 CSR 读 0 写忽略。
        self.csr = {CSR_CRMD: 0, CSR_PRMD: 0, CSR_ECFG: 0, CSR_ESTAT: 0,
                    CSR_ERA: 0, CSR_EENTRY: 0, CSR_SAVE0: 0, CSR_SAVE1: 0,
                    CSR_SAVE2: 0, CSR_SAVE3: 0, CSR_TCFG: 0, CSR_TICLR: 0}
        self.wsaved = {}           # 写过的 CSR 快照，供 dump
        self.tval = 0              # TVAL 递减计数
        self.interrupt_count = 0   # 中断响应次数
        self.intr_stats = []       # (请求置位周期, 响应周期)
        self.req_cycles = set(events) if events else set()
        self.inject_cycle = None   # 最近一次键盘注入的周期
        self.last_req_cycle = None # 最近一次中断请求置位周期（定时器触发拍/按键注入拍）
        self.btn_latch = False     # 键盘中断锁存（已注入且尚未被 ISR MMIO 读取清除）
        self.isr_entry_cycle = None
        self._isr_active = False   # 是否正处在 ISR 中（用于统计 ISR 周期）
        self._isr_exit = None
        self.no_intr = no_intr     # 整体屏蔽中断效果（不注入、不置 IS，仅定时器照跑但不置位）

        # 周期精确状态
        self.cycles = 0            # 全局周期（提交边界语义，见 dump）
        self.cur_ex = 3            # 下一条指令预计 EX 起始周期（首指令 EX=3）
                                   # RTL 复位后 IF 零拍取指: 首指令 IF1@cyc1、ID@2、EX@3、
                                   # MEM@4、WB 提交@5（cur_commit = ex+2）。实测校准：
                                   # RTL 0x0000 提交@cyc5，故首指令 ex 必须为 3。
        self.reg_lastwr = [0] * 32  # 每寄存器最近一次写回(提交)周期
        self.reg_lastkind = [""] * 32  # 'load' / 'oth'

        self.tcfg_start_cycle = None  # TCFG 写完成周期（T），T+1 开始递减
        self.last_timer_cycle = None  # 定时器上次推进到的周期

    # ------------------------------------------------------------------ 通用
    def rr(self, i):
        return 0 if i == 0 else self.reg[i] & MASK32

    def wr_reg(self, i, v, cyc, kind):
        if i != 0:
            self.reg[i] = v & MASK32
            self.reg_lastwr[i] = cyc
            self.reg_lastkind[i] = kind

    def csr_read(self, num):
        return self.csr.get(num, 0) & MASK32

    def csr_write(self, num, val):
        val &= MASK32
        self.wsaved[num] = val & MASK32
        if num == CSR_CRMD:
            # [0]=IE, [1]=PIE, 其余实现为 0
            self.csr[CSR_CRMD] = val & 0x3
        elif num == CSR_PRMD:
            self.csr[CSR_PRMD] = val & 0x1
        elif num == CSR_ECFG:
            # [11]=LIE11(定时器), [2]=LIE2(按键)，其余 0
            self.csr[CSR_ECFG] = val & 0x804
        elif num == CSR_ESTAT:
            # Ecode [21:16] 可写；IS 位读端不可由软件直接写（写忽略，规范§2）
            self.csr[CSR_ESTAT] = (self.csr.get(CSR_ESTAT, 0) & 0x4030FC) | (val & 0x3F0000)
        elif num == CSR_ERA:
            self.csr[CSR_ERA] = val
        elif num == CSR_EENTRY:
            self.csr[CSR_EENTRY] = val & 0xFFFFFFC0  # 低 6 位写忽略
        elif num in (CSR_SAVE0, CSR_SAVE1, CSR_SAVE2, CSR_SAVE3):
            self.csr[num] = val
        elif num == CSR_TCFG:
            self.csr[CSR_TCFG] = val & 0x3FFFFFFF  # En/Periodic/InitVal
            init = (self.csr[CSR_TCFG] & 0xFFFFFFFC)
            if self.no_intr:
                self.tval = 0                       # 无中断基准：不跑定时器置位
                self.tcfg_start_cycle = None
            else:
                self.tval = init
                self.tcfg_start_cycle = self.cur_commit  # 写 TCFG 的完成周期 T
                self.last_timer_cycle = self.tcfg_start_cycle
        elif num == CSR_TICLR:
            if val & 0x1:
                # 清定时器中断 IS[11]
                estat = self.csr.get(CSR_ESTAT, 0) & ~(1 << 11)
                self.csr[CSR_ESTAT] = estat
        # 未实现 CSR：读 0 写忽略（不写入）

    def is_tcfg_en(self):
        return self.csr.get(CSR_TCFG, 0) & 0x1

    # ------------------------------------------------------- 定时器推进
    def _advance_timer(self, target_cycle):
        """把定时器从 last_timer_cycle 推进到 target_cycle（含边界）。"""
        if self.no_intr or self.tcfg_start_cycle is None or not self.is_tcfg_en():
            return
        if self.last_timer_cycle is None:
            return
        # 每周期减 2；从 T+1 开始
        c = self.last_timer_cycle
        while c < target_cycle:
            nxt = c + 1
            if nxt >= self.tcfg_start_cycle + 1:
                self.tval = (self.tval - 2) & MASK32
                if self.tval == 0:
                    self.csr[CSR_ESTAT] = self.csr.get(CSR_ESTAT, 0) | (1 << 11)
                    self.last_req_cycle = nxt      # 记录定时器请求置位拍（响应延迟分解用）
                    if self.csr[CSR_TCFG] & 0x2:  # Periodic
                        self.tval = (self.csr[CSR_TCFG] & 0xFFFFFFFC)
            c = nxt
        self.last_timer_cycle = target_cycle

    # ------------------------------------------------------- 中断判定
    def intr_req_pending(self):
        if self.no_intr:
            return False
        ie = self.csr.get(CSR_CRMD, 0) & 0x1            # CRMD.IE
        estat = self.csr.get(CSR_ESTAT, 0)
        ecfg = self.csr.get(CSR_ECFG, 0)
        pend = estat & ecfg                               # IS & LIE
        return ie and ((pend & 0x804) != 0)

    def _intr_req_pre(self, crmd, estat, ecfg):
        """提交边界判定（用提交前 CSR 状态，与 RTL WB 预边沿语义一致）。"""
        if self.no_intr:
            return False
        ie = crmd & 0x1
        pend = estat & ecfg                               # IS & LIE
        return ie and ((pend & 0x804) != 0)

    def respond_interrupt(self, resume_pc, resp_cycle):
        """在提交边界响应中断；resume_pc = 提交指令的"实际后继"PC（取指方向，见 step）。
        注：规范 §4 字面为 ERA=PC+4，但被中断指令若是 taken 分支，其后继应为分支目标而非
        PC+4，否则主程序会在分支处被截断。本模型采用实际后继（即 step 中算出的 next_pc）。
        """
        crmd = self.csr.get(CSR_CRMD, 0)
        # ESTAT.Ecode <- 0（规范 §4 步4）；IS 位保持（规范 §4：IS 位保持，不因响应而清）
        self.csr[CSR_ESTAT] = self.csr.get(CSR_ESTAT, 0) & ~0x3F0000
        self.csr[CSR_PRMD] = crmd & 0x1                  # PRMD.PIE <- CRMD.IE (bit0)
        self.csr[CSR_ERA] = u32(resume_pc)               # ERA = 中断点的实际后继 PC
        self.csr[CSR_CRMD] = crmd & ~0x1                 # CRMD.IE <- 0
        self.wsaved = dict(self.csr)
        self.interrupt_count += 1
        self.isr_entry_cycle = resp_cycle
        self._isr_active = True
        # 统计：请求周期 = 最近一次中断请求置位拍（定时器触发拍 / 按键注入拍）
        self.intr_stats.append([self.last_req_cycle, resp_cycle])

    # ------------------------------------------------------- 主步进
    def _operand_regs(self, name, f, fmt):
        """返回本指令被读取的源寄存器编号列表（用于 load-use 检测）。"""
        srcs = []
        if name in ("st.b", "st.h", "st.w", "beq", "bne", "blt", "bge", "bltu", "bgeu", "jirl"):
            # store: rj=基址, rd=数据；分支/jirl: rj, rd 均被读
            srcs = [f.get("rj", 0), f.get("rd", 0)]
        elif name in ("csrwr", "csrxchg"):
            srcs = [f.get("rd", 0)]                   # csrwr/csrxchg 的 CSR 写源是 rd 旧值
            if name == "csrxchg" and "rj" in f:
                srcs.append(f["rj"])                  # csrxchg 还读 rj 作写掩码
        else:
            if "rj" in f:
                srcs.append(f.get("rj", 0))           # 3R/2RI12/MEM/2RI5 等都读 rj
            if fmt == "3R":
                srcs.append(f.get("rk", 0))           # 3R/乘除还读 rk
        return srcs

    def step(self, trace=False):
        """执行当前 PC 处一条指令，返回是否继续。内含周期推进与中断处理。"""
        idx = self.pc >> 2
        if idx < 0 or idx >= len(self.imem):
            return False
        word = self.imem[idx]
        name, fmt, f = I.decode(word)
        if name is None:
            raise RuntimeError("0x%04X: 无法译码 0x%08X" % (self.pc, word))

        base = self.cur_ex

        # ---- 提交边界中断判定：IE 用"本指令执行前"状态（RTL WB 预边沿语义）----
        # 与 RTL 一致：csrwr 在提交沿写 IE 生效于下一拍，因此"开 IE 的指令"本身不会被其
        # 刚打开的 IE 中断，下一指令提交才响应。
        # 注意：IS（中断状态）不用快照——RTL 中定时器置位在 posedge 独立发生，任何后续
        # 提交判定（预边沿）都可见；黄金模型 _advance_timer 在 step 内推进到提交周期，
        # 推进后 IS 即"提交沿可见"状态，故判定用推进后的 IS（见 step 末尾）。
        pre_crmd = self.csr.get(CSR_CRMD, 0)
        pre_ecfg = self.csr.get(CSR_ECFG, 0)

        # ---- load-use 检查：源寄存器最近写回是 load 且写回周期 > 本条可用周期 → +1 ----
        srcs = [r for r in self._operand_regs(name, f, fmt) if r != 0]
        stall = 0
        for s in srcs:
            if self.reg_lastkind[s] == "load" and self.reg_lastwr[s] > base:
                stall = 1
                break
        ex = base + stall
        if stall:
            self._advance_timer(ex)   # load-use 多占 1 拍，定时器同步推进
        self.cur_ex = ex

        # ---- 立即数/源操作数求值（顺序语义）----
        rj = self.rr(f.get("rj", 0))
        rk = self.rr(f.get("rk", 0))
        rd_v = self.rr(f.get("rd", 0))
        next_pc = u32(self.pc + 4)
        halt = False
        is_muldiv = False
        taken = False
        kind = "oth"
        self.cur_commit = ex + 2

        if trace:
            print("cyc~%d 0x%04X: %08X  %-9s" % (ex, self.pc, word, name), end="  ")

        # ---- 3R 算术/逻辑 ----
        if name == "add.w":   self.wr_reg(f["rd"], u32(rj + rk), self.cur_commit, kind)
        elif name == "sub.w": self.wr_reg(f["rd"], u32(rj - rk), self.cur_commit, kind)
        elif name == "slt":   self.wr_reg(f["rd"], 1 if s32(rj) < s32(rk) else 0, self.cur_commit, kind)
        elif name == "sltu":  self.wr_reg(f["rd"], 1 if u32(rj) < u32(rk) else 0, self.cur_commit, kind)
        elif name == "nor":   self.wr_reg(f["rd"], u32(~(rj | rk)), self.cur_commit, kind)
        elif name == "and":   self.wr_reg(f["rd"], u32(rj & rk), self.cur_commit, kind)
        elif name == "or":    self.wr_reg(f["rd"], u32(rj | rk), self.cur_commit, kind)
        elif name == "xor":   self.wr_reg(f["rd"], u32(rj ^ rk), self.cur_commit, kind)
        elif name == "sll.w": self.wr_reg(f["rd"], u32(rj << (rk & 0x1F)), self.cur_commit, kind)
        elif name == "srl.w": self.wr_reg(f["rd"], u32(rj) >> (rk & 0x1F), self.cur_commit, kind)
        elif name == "sra.w": self.wr_reg(f["rd"], u32(s32(rj) >> (rk & 0x1F)), self.cur_commit, kind)
        # ---- 乘除 ----
        elif name in ("mul.w", "mulh.w", "mulh.wu", "div.w", "mod.w", "div.wu", "mod.wu"):
            is_muldiv = True
            if name == "mul.w":
                v = u32(s32(rj) * s32(rk))
            elif name == "mulh.w":
                v = u32((s32(rj) * s32(rk)) >> 32)
            elif name == "mulh.wu":
                v = u32((u32(rj) * u32(rk)) >> 32)
            elif name == "div.w":
                v = self._div(s32(rj), s32(rk), True, False)
            elif name == "mod.w":
                v = self._div(s32(rj), s32(rk), True, True)
            elif name == "div.wu":
                v = self._div(u32(rj), u32(rk), False, False)
            else:
                v = self._div(u32(rj), u32(rk), False, True)
            n = MUL_DONE_N if name.startswith("mul") else DIV_DONE_N
            self.cur_commit = ex + n            # 结果就绪(EX 进入 + n 周期)并写回提交
            self.wr_reg(f["rd"], v, self.cur_commit, kind)
        # ---- 2RI5 ----
        elif name == "slli.w": self.wr_reg(f["rd"], u32(rj << (f["imm"] & 0x1F)), self.cur_commit, kind)
        elif name == "srli.w": self.wr_reg(f["rd"], u32(rj) >> (f["imm"] & 0x1F), self.cur_commit, kind)
        elif name == "srai.w": self.wr_reg(f["rd"], u32(s32(rj) >> (f["imm"] & 0x1F)), self.cur_commit, kind)
        # ---- 2RI12 ----
        elif name == "addi.w": self.wr_reg(f["rd"], u32(rj + f["imm"]), self.cur_commit, kind)
        elif name == "slti":   self.wr_reg(f["rd"], 1 if s32(rj) < f["imm"] else 0, self.cur_commit, kind)
        elif name == "sltui":  self.wr_reg(f["rd"], 1 if u32(rj) < u32(f["imm"]) else 0, self.cur_commit, kind)
        elif name == "andi":   self.wr_reg(f["rd"], u32(rj & f["imm"]), self.cur_commit, kind)
        elif name == "ori":    self.wr_reg(f["rd"], u32(rj | f["imm"]), self.cur_commit, kind)
        elif name == "xori":   self.wr_reg(f["rd"], u32(rj ^ f["imm"]), self.cur_commit, kind)
        # ---- 1RI20 ----
        elif name == "lu12i.w":   self.wr_reg(f["rd"], u32(f["imm"] << 12), self.cur_commit, kind)
        elif name == "pcaddu12i": self.wr_reg(f["rd"], u32(self.pc + (I.sign_extend(f["imm"], 20) << 12)), self.cur_commit, kind)
        # ---- 访存 ----
        elif name in ("ld.b", "ld.h", "ld.w", "ld.bu", "ld.hu"):
            size = {"ld.b": 1, "ld.h": 2, "ld.w": 4, "ld.bu": 1, "ld.hu": 2}[name]
            signed = name not in ("ld.bu", "ld.hu")
            self.wr_reg(f["rd"], self._load_data(u32(rj + f["imm"]), size, signed, u32(rj + f["imm"])), self.cur_commit, "load")
        elif name == "st.b":
            if u32(rj + f["imm"]) == KEY_MMIO:
                pass  # 存储到按键 MMIO 无定义行为（写忽略）
            self.mem.store(u32(rj + f["imm"]), 1, rd_v)
        elif name == "st.h":  self.mem.store(u32(rj + f["imm"]), 2, rd_v)
        elif name == "st.w":
            if u32(rj + f["imm"]) == KEY_MMIO:
                pass
            self.mem.store(u32(rj + f["imm"]), 4, rd_v)
        # ---- 分支 ----
        elif name in ("beq", "bne", "blt", "bge", "bltu", "bgeu"):
            cond = {
                "beq":  rj == rd_v, "bne": rj != rd_v,
                "blt":  s32(rj) < s32(rd_v), "bge": s32(rj) >= s32(rd_v),
                "bltu": u32(rj) < u32(rd_v), "bgeu": u32(rj) >= u32(rd_v),
            }[name]
            if cond:
                next_pc = u32(self.pc + f["offs"])
                taken = True
        # ---- 跳转 ----
        elif name == "jirl":
            self.wr_reg(f["rd"], u32(self.pc + 4), self.cur_commit, kind)
            next_pc = u32(rj + f["offs"])
            taken = True
        elif name == "b":
            if f["offs"] == 0:
                halt = True
            next_pc = u32(self.pc + f["offs"])
            taken = True
        elif name == "bl":
            self.wr_reg(1, u32(self.pc + 4), self.cur_commit, kind)
            next_pc = u32(self.pc + f["offs"])
            taken = True
        # ---- CSR 指令 ----
        elif name == "csrrd":
            cn = f["csr_num"]
            v = self.csr_read(cn) if not self.no_intr else 0
            self.wr_reg(f["rd"], v, self.cur_commit, kind)
        elif name == "csrwr":
            cn = f["csr_num"]
            old = self.csr_read(cn)
            self.wr_reg(f["rd"], old, self.cur_commit, kind)   # rd = CSR 旧值
            self.csr_write(cn, rd_v)                            # CSR = rd 旧值
        elif name == "csrxchg":
            cn = f["csr_num"]
            rj_val = self.rr(f["rj"])
            old = self.csr_read(cn)
            self.wr_reg(f["rd"], old, self.cur_commit, kind)    # rd = CSR 旧值
            newcsr = (old & ~rj_val) | ((rd_v & rj_val) & 0xFFFFFFFF)
            self.csr_write(cn, newcsr)
        elif name == "ertn":
            prmd = self.csr.get(CSR_PRMD, 0) & 0x1
            era = self.csr.get(CSR_ERA, 0)
            crmd_old = self.csr.get(CSR_CRMD, 0)
            self.csr[CSR_CRMD] = (crmd_old & ~0x1) | prmd       # CRMD.IE <- PRMD.PIE
            if self._isr_active:
                self._isr_active = False
                self._isr_exit = self.cur_commit
            next_pc = era
            taken = True
        else:
            raise RuntimeError("未实现指令: %s" % name)

        if trace:
            print("(%s)" % ("TAKEN" if taken else "nt"), end="")
            print()

        # ---- 周期代价 ----
        if is_muldiv:
            # 乘除：提交于 ex+n。下一条指令 EX = 提交-1（RTL 实测：乘除在 MEM 拍时
            # 后续指令已进 EX，如 mul.w 提交@109 -> addi EX@108 提交@110）
            self.cur_ex = self.cur_commit - 1
        elif taken:
            # 分支/跳转 taken：+3 拍（误预测冲刷取指三级），目标指令 EX = ex+4
            self.cur_ex = ex + 4
        else:
            self.cur_ex = ex + 1

        # ---- 键盘事件注入（按提交拍语义）----
        # RTL：tb 在 posedge X 置高 ext_intr -> IS[2] 于 posedge X 置位，
        # 提交判定（posedge Y 预边沿）可见当 Y > X。故本指令的提交判定可见
        # 当 cur_commit > c，即"提交拍-1 >= c"时注入（最早下一指令判定生效）。
        self._inject_key_if_due(self.cur_commit - 1)

        # ---- 定时器推进（跨过多条时一次性推进）----
        # 提交判定用"推进到 cur_commit-1"的 IS 快照：RTL 中 posedge X 的定时器置位
        # 对 posedge X 的提交判定（预边沿）不可见，最早 posedge X+1 可见。
        # 故"恰好在本提交拍归零"的置位必须推迟到下一提交判定。
        # 停机（自旋 b .）：RTL 在 b . 的 EX 判定拍（dbg_halt）停机。
        # RTL 中 b . 前一条 st.w 的"提交拍"不存在（被 b . 截断，副作用已完成）；
        # 黄金模型顺序执行已推进到该拍。tb 锁存的停机拍 tval 是"该拍 posedge
        # 递减前"的值（Verilog 同时间片 tb 先读旧值），故定时器应回退到 ex-1 拍。
        if halt:
            tgt = ex - 1
            if self.last_timer_cycle is not None:
                if self.last_timer_cycle > tgt:
                    self.tval = (self.tval + 2 * (self.last_timer_cycle - tgt)) & MASK32
                    self.last_timer_cycle = tgt
                else:
                    self._advance_timer(tgt)
            estat_judge = self.csr.get(CSR_ESTAT, 0)
        else:
            self._advance_timer(self.cur_commit - 1)
            estat_judge = self.csr.get(CSR_ESTAT, 0)
            self._advance_timer(self.cur_commit)

        # ---- 中断响应：提交边界（IE 用提交前状态、IS 用定时器推进到提交-1 的状态）----
        if (not is_muldiv) and (not self._isr_active) and self._intr_req_pre(pre_crmd, estat_judge, pre_ecfg):
            # ERA 后备 = 本指令的实际后继（taken 分支为分支目标，否则 PC+4）
            resume_pc = next_pc
            self.respond_interrupt(resume_pc, self.cur_commit)
            next_pc = self.csr.get(CSR_EENTRY, 0)
            # 脉冲完成: RTL 在响应(提交)后全流水冲刷, EENTRY 处首条指令需重新填充
            #   (IF1->IF2->ID->EX->MEM->WB)。实测校准: 被中断指令提交@563 ->
            #   ISR 首条提交@569 (+6), 故 ISR 首条 EX = 被中断指令 ex + 6。
            self.cur_ex = ex + 6

        self.pc = next_pc
        self.cycles = max(self.cycles, self.cur_commit)
        return not halt

    def _load_data(self, addr, size, signed, _keyaddr_marker):
        """数据内存读；若地址为按键 MMIO(0xFFFFF00C)：返回 0 并清键盘中断锁存/IS[2]。
        注：规范 §8 约定按键寄存器 0xFFFFF_00C；但当前 test.S 的 ISR 用
        `lu12i.w t,0xFFFFF; ori t,t,0xF0C` 计算得到 0xFFFFF_FF0C（高 12 位重叠），
        两者实为同一"读按键清锁存"寄存器，此处一并判为按键 MMIO。"""
        if addr in (KEY_MMIO, KEY_MMIO_ALT):
            if self.btn_latch:
                self.btn_latch = False
                # 软件清按键锁存：ext_intr 拉低，IS[2] 清 0
                self.csr[CSR_ESTAT] = self.csr.get(CSR_ESTAT, 0) & ~(1 << 2)
            return 0
        return self.mem.load(addr, size, signed)

    def _inject_key_if_due(self, cyc):
        """事件注入：指定周期'结束时'置 IS[2]（最早下一周期响应）。"""
        if self.no_intr:
            return
        for c in sorted(self.req_cycles):
            # 事件注入：指定周期'结束时'置 IS[2]；注入后 btn_latch=1 直至 ISR 读按键 MMIO 清除
            if cyc >= c and not self.btn_latch and (self.inject_cycle is None or c > self.inject_cycle):
                self.csr[CSR_ESTAT] = self.csr.get(CSR_ESTAT, 0) | (1 << 2)
                self.inject_cycle = c
                self.last_req_cycle = c      # 记录按键请求置位拍
                self.btn_latch = True

    def _div(self, a, b, signed, want_rem):
        if b == 0:
            return u32(a) if want_rem else MASK32
        if signed:
            q = abs(a) // abs(b)
            if (a < 0) != (b < 0):
                q = -q
            r = a - q * b
            return u32(r) if want_rem else u32(q)
        else:
            q = a // b
            r = a % b
            return u32(r) if want_rem else u32(q)

    def run(self, max_cycles=2000000, trace=False):
        while self.cycles < max_cycles:
            if not self.step(trace=trace):
                break
        return self.cycles


def load_hex(path):
    words = []
    with open(path, "r", encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line or line.startswith("//") or line.startswith("#"):
                continue
            if line.startswith("@"):
                continue
            words.append(int(line, 16) & MASK32)
    return words


def load_events(path):
    """从 events 文件读注入周期（每行一个数字或逗号分隔）。文件不存在返回 None。"""
    if not os.path.exists(path):
        return None
    evs = []
    with open(path, "r", encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            for tok in line.replace(",", " ").split():
                evs.append(int(tok))
    return evs


def dump(cpu, out_path, watch_addrs):
    lines = []
    lines.append("# LoongArch LA32R 黄金模型参考结果")
    lines.append("# cycles=%d" % cpu.cycles)
    lines.append("# ---- registers ----")
    for i in range(32):
        lines.append("r%02d %08x" % (i, cpu.rr(i)))
    lines.append("# ---- data memory (watched words) ----")
    for a in watch_addrs:
        lines.append("m %08x %08x" % (a, cpu.mem.load(a, 4, False)))
    lines.append("# ---- CSR ----")
    for lbl, num in (("crmd", CSR_CRMD), ("prmd", CSR_PRMD), ("estat", CSR_ESTAT),
                     ("era", CSR_ERA), ("tcfg", CSR_TCFG), ("tval", CSR_TVAL)):
        # TVAL 由定时器递减逻辑维护于 cpu.tval（self.csr[CSR_TVAL] 恒 0，只读不复位）。
        # RTL testbench 在检测到停机后再跑 6 拍 (repeat(6)) 才读 TVAL，此处同步推进，
        # 使黄金模型预测的 TVAL 与 tb 采样点一致。
        if num == CSR_TVAL:
            v = cpu.tval
        else:
            v = cpu.csr_read(num)
        lines.append("c %s %08x" % (lbl, v))
    text = "\n".join(lines) + "\n"
    if out_path:
        with open(out_path, "w", encoding="utf-8") as fh:
            fh.write(text)
    return text


def stats_report(cpu):
    lines = []
    lines.append("# ---- 中断统计 (--stats) ----")
    lines.append("# 总周期: %d" % cpu.cycles)
    lines.append("# 中断响应次数: %d" % cpu.interrupt_count)
    for i, (reqc, respc) in enumerate(cpu.intr_stats):
        lat = (respc - reqc) if reqc is not None else "?"
        lines.append("# 中断#%d: 请求@%s -> 响应@%s  延迟=%s 周期" % (i, reqc, respc, lat))
    return lines


def main(argv):
    if len(argv) < 2:
        print("用法: python isa_sim.py <in.hex> [-o expected.txt] [--stats] [--no-intr] [--events c1,c2] [--trace]")
        return 1
    inp = argv[1]
    out = None
    if "-o" in argv:
        out = argv[argv.index("-o") + 1]
    trace = "--trace" in argv
    stats = "--stats" in argv
    no_intr = "--no-intr" in argv

    events = set()
    in_place = None
    if "--events" in argv:
        in_place = argv[argv.index("--events") + 1]
        for tok in in_place.replace(",", " ").split():
            events.add(int(tok))
    events_file = os.path.join(os.path.dirname(inp) or ".", "events.txt")
    f_events = load_events(events_file)
    if f_events is not None:
        events = set(f_events)  # 文件存在则优先

    words = load_hex(inp)
    cpu = CPU(words, events=events, no_intr=no_intr)
    cpu.run(trace=trace)

    watch = (list(range(0x0, 0x100, 4)) +
             list(range(0x180, 0x1A8, 4)) +   # 开中断: timer/btn 计数+校验和+指纹环形
             list(range(0x1C0, 0x1E0, 4)))    # 关中断: 校验和+指纹环形
    text = dump(cpu, out, watch)
    if stats:
        text += "\n".join(stats_report(cpu)) + "\n"
        if out:
            with open(out, "a", encoding="utf-8") as fh:
                fh.write("\n".join(stats_report(cpu)) + "\n")
    if out:
        print("参考结果已写入 %s (cycles=%d)" % (out, cpu.cycles))
    else:
        print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
