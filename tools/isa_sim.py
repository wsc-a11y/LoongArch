# -*- coding: utf-8 -*-
"""
isa_sim.py — LoongArch LA32R 黄金 ISA 模型（参考实现）

用法:
    python tools/isa_sim.py test/test.hex [-o test/expected.txt] [--trace]

作用:
  - 读取 $readmemh 格式的指令镜像（每行 8 位十六进制）
  - 逐条执行（顺序语义，无流水线可见效应），得到最终寄存器堆与数据内存
  - 导出参考结果 expected.txt，供 RTL 自校验 testbench (sim/tb_cpu.v) 比对
  - 该模型与 RTL 共享 isa_defs 编码表，是验证“测试程序逻辑正确”的权威依据

约定:
  - 32 位；r0 恒为 0
  - 指令内存基址 0x0000_0000；数据内存独立空间（哈希表建模，字节可寻址）
  - 遇到 "b ." 自跳转（offs==0）或跑到镜像末尾即停机
  - 内存映射 I/O 地址（0xFFFF_Fxxx）在纯 ISA 模型里当作普通内存单元
"""

import sys
import os

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import isa_defs as I

MASK32 = 0xFFFFFFFF


def u32(x):
    return x & MASK32


def s32(x):
    x &= MASK32
    return x - (1 << 32) if x & 0x80000000 else x


class Memory:
    """字节可寻址数据内存（小端），用 dict 稀疏存储。"""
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


class CPU:
    def __init__(self, imem):
        self.reg = [0] * 32
        self.pc = 0
        self.imem = imem            # list of 32-bit words at [pc>>2]
        self.mem = Memory()
        self.cycles = 0

    def rr(self, i):
        return 0 if i == 0 else self.reg[i] & MASK32

    def wr(self, i, v):
        if i != 0:
            self.reg[i] = v & MASK32

    def step(self, trace=False):
        idx = self.pc >> 2
        if idx < 0 or idx >= len(self.imem):
            return False
        word = self.imem[idx]
        name, fmt, f = I.decode(word)
        if name is None:
            raise RuntimeError("0x%04X: 无法译码 0x%08X" % (self.pc, word))

        rj = self.rr(f.get("rj", 0))
        rk = self.rr(f.get("rk", 0))
        rd_v = self.rr(f.get("rd", 0))
        next_pc = u32(self.pc + 4)
        halt = False

        if trace:
            print("0x%04X: %08X  %-8s" % (self.pc, word, name), end="  ")

        # ---- 3R 算术/逻辑 ----
        if name == "add.w":   self.wr(f["rd"], u32(rj + rk))
        elif name == "sub.w": self.wr(f["rd"], u32(rj - rk))
        elif name == "slt":   self.wr(f["rd"], 1 if s32(rj) < s32(rk) else 0)
        elif name == "sltu":  self.wr(f["rd"], 1 if u32(rj) < u32(rk) else 0)
        elif name == "nor":   self.wr(f["rd"], u32(~(rj | rk)))
        elif name == "and":   self.wr(f["rd"], u32(rj & rk))
        elif name == "or":    self.wr(f["rd"], u32(rj | rk))
        elif name == "xor":   self.wr(f["rd"], u32(rj ^ rk))
        elif name == "sll.w": self.wr(f["rd"], u32(rj << (rk & 0x1F)))
        elif name == "srl.w": self.wr(f["rd"], u32(rj) >> (rk & 0x1F))
        elif name == "sra.w": self.wr(f["rd"], u32(s32(rj) >> (rk & 0x1F)))
        # ---- 乘除 ----
        elif name == "mul.w":
            self.wr(f["rd"], u32(s32(rj) * s32(rk)))
        elif name == "mulh.w":
            self.wr(f["rd"], u32((s32(rj) * s32(rk)) >> 32))
        elif name == "mulh.wu":
            self.wr(f["rd"], u32((u32(rj) * u32(rk)) >> 32))
        elif name == "div.w":
            self.wr(f["rd"], self._div(s32(rj), s32(rk), signed=True, want_rem=False))
        elif name == "mod.w":
            self.wr(f["rd"], self._div(s32(rj), s32(rk), signed=True, want_rem=True))
        elif name == "div.wu":
            self.wr(f["rd"], self._div(u32(rj), u32(rk), signed=False, want_rem=False))
        elif name == "mod.wu":
            self.wr(f["rd"], self._div(u32(rj), u32(rk), signed=False, want_rem=True))
        # ---- 2RI5 移位立即 ----
        elif name == "slli.w": self.wr(f["rd"], u32(rj << (f["imm"] & 0x1F)))
        elif name == "srli.w": self.wr(f["rd"], u32(rj) >> (f["imm"] & 0x1F))
        elif name == "srai.w": self.wr(f["rd"], u32(s32(rj) >> (f["imm"] & 0x1F)))
        # ---- 2RI12 ----
        elif name == "addi.w": self.wr(f["rd"], u32(rj + f["imm"]))
        elif name == "slti":   self.wr(f["rd"], 1 if s32(rj) < f["imm"] else 0)
        elif name == "sltui":  self.wr(f["rd"], 1 if u32(rj) < u32(f["imm"]) else 0)
        elif name == "andi":   self.wr(f["rd"], u32(rj & f["imm"]))
        elif name == "ori":    self.wr(f["rd"], u32(rj | f["imm"]))
        elif name == "xori":   self.wr(f["rd"], u32(rj ^ f["imm"]))
        # ---- 1RI20 ----
        elif name == "lu12i.w":   self.wr(f["rd"], u32(f["imm"] << 12))
        elif name == "pcaddu12i": self.wr(f["rd"], u32(self.pc + (I.sign_extend(f["imm"], 20) << 12)))
        # ---- 访存 ----
        elif name == "ld.b":  self.wr(f["rd"], self.mem.load(u32(rj + f["imm"]), 1, True))
        elif name == "ld.h":  self.wr(f["rd"], self.mem.load(u32(rj + f["imm"]), 2, True))
        elif name == "ld.w":  self.wr(f["rd"], self.mem.load(u32(rj + f["imm"]), 4, True))
        elif name == "ld.bu": self.wr(f["rd"], self.mem.load(u32(rj + f["imm"]), 1, False))
        elif name == "ld.hu": self.wr(f["rd"], self.mem.load(u32(rj + f["imm"]), 2, False))
        elif name == "st.b":  self.mem.store(u32(rj + f["imm"]), 1, rd_v)
        elif name == "st.h":  self.mem.store(u32(rj + f["imm"]), 2, rd_v)
        elif name == "st.w":  self.mem.store(u32(rj + f["imm"]), 4, rd_v)
        # ---- 分支 ----
        elif name in ("beq", "bne", "blt", "bge", "bltu", "bgeu"):
            take = {
                "beq":  rj == rd_v,
                "bne":  rj != rd_v,
                "blt":  s32(rj) < s32(rd_v),
                "bge":  s32(rj) >= s32(rd_v),
                "bltu": u32(rj) < u32(rd_v),
                "bgeu": u32(rj) >= u32(rd_v),
            }[name]
            if take:
                next_pc = u32(self.pc + f["offs"])
        # ---- 跳转 ----
        elif name == "jirl":
            self.wr(f["rd"], u32(self.pc + 4))
            next_pc = u32(rj + f["offs"])
        elif name == "b":
            if f["offs"] == 0:
                halt = True   # b . 自跳转 => 停机
            next_pc = u32(self.pc + f["offs"])
        elif name == "bl":
            self.wr(1, u32(self.pc + 4))  # ra = r1
            next_pc = u32(self.pc + f["offs"])
        else:
            raise RuntimeError("未实现指令: %s" % name)

        if trace:
            tgt = f.get("rd", None)
            if tgt is not None and name not in ("st.b", "st.h", "st.w") and not name.startswith("b"):
                print("r%d=0x%08X" % (tgt, self.rr(tgt)), end="")
            print()

        self.pc = next_pc
        self.cycles += 1
        return not halt

    def _div(self, a, b, signed, want_rem):
        # LA32R: 除零结果实现相关；此处约定 商=全1/0, 余数=被除数（与 RTL 保持一致）
        if b == 0:
            return u32(a) if want_rem else MASK32
        if signed:
            # LA32R 除法向零取整（与硬件恢复余数除法一致）
            q = abs(a) // abs(b)
            if (a < 0) != (b < 0):
                q = -q
            r = a - q * b            # 余数符号跟随被除数
            return u32(r) if want_rem else u32(q)
        else:
            q = a // b
            r = a % b
            return u32(r) if want_rem else u32(q)

    def run(self, max_cycles=200000, trace=False):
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
            # 支持 @地址 段（忽略），只取纯 hex 行
            if line.startswith("@"):
                continue
            words.append(int(line, 16) & MASK32)
    return words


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
    text = "\n".join(lines) + "\n"
    if out_path:
        with open(out_path, "w", encoding="utf-8") as fh:
            fh.write(text)
    return text


def main(argv):
    if len(argv) < 2:
        print("用法: python isa_sim.py <in.hex> [-o expected.txt] [--trace]")
        return 1
    inp = argv[1]
    out = None
    if "-o" in argv:
        out = argv[argv.index("-o") + 1]
    trace = "--trace" in argv

    words = load_hex(inp)
    cpu = CPU(words)
    cpu.run(trace=trace)

    # 监视数据内存 0x000..0x0FF 的字，以及结果暂存区
    watch = list(range(0x0, 0x100, 4))
    text = dump(cpu, out, watch)
    if out:
        print("参考结果已写入 %s (cycles=%d)" % (out, cpu.cycles))
    else:
        print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
