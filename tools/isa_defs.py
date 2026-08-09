# -*- coding: utf-8 -*-
"""
isa_defs.py — LoongArch LA32R 指令编码表（单一事实来源）

汇编器 (assembler.py)、黄金模型 (isa_sim.py) 共享此表；
RTL 译码器 (rtl/decoder.v) 手工对照此表实现，三方保持一致。

所有编码取自 LoongArch 参考手册的整数指令子集（LA32R）。
每条指令用 (格式, base) 描述：base 是把所有寄存器/立即数字段清零后的 32 位模板。
"""

# ----------------------------------------------------------------------------
# 寄存器名：支持 r0..r31 以及 LoongArch ABI 别名
# ----------------------------------------------------------------------------
ABI_NAMES = {
    "zero": 0, "ra": 1, "tp": 2, "sp": 3,
    "a0": 4, "a1": 5, "a2": 6, "a3": 7, "a4": 8, "a5": 9, "a6": 10, "a7": 11,
    "t0": 12, "t1": 13, "t2": 14, "t3": 15, "t4": 16, "t5": 17, "t6": 18,
    "t7": 19, "t8": 20, "x": 21, "fp": 22, "s0": 23, "s1": 24, "s2": 25,
    "s3": 26, "s4": 27, "s5": 28, "s6": 29, "s7": 30, "s8": 31,
}


def reg_num(tok):
    """把寄存器记号解析为 0..31。支持 'r5' / '$r5' / '$a0' / 'a0'。"""
    t = tok.strip().lower()
    if t.startswith("$"):
        t = t[1:]
    if t.startswith("r") and t[1:].isdigit():
        n = int(t[1:])
        if 0 <= n <= 31:
            return n
        raise ValueError("寄存器编号越界: %s" % tok)
    if t in ABI_NAMES:
        return ABI_NAMES[t]
    raise ValueError("无法识别的寄存器: %s" % tok)


# ----------------------------------------------------------------------------
# 指令表：name -> (fmt, base_opcode)
#   fmt 决定操作数个数、字段位置与立即数处理方式。
# ----------------------------------------------------------------------------
# 格式说明（字段位置）：
#   3R     : rd[4:0], rj[9:5], rk[14:10]                     op=[31:15]
#   2RI5   : rd[4:0], rj[9:5], ui5[14:10]                    op=[31:15]
#   2RI12  : rd[4:0], rj[9:5], si12[21:10]                   op=[31:22]
#   MEM    : rd[4:0], rj[9:5], si12[21:10]  (load/store)     op=[31:22]
#   1RI20  : rd[4:0], si20[24:5]                             op=[31:25]
#   2RI16  : rj[9:5], rd[4:0], offs16[25:10] (分支比较 rj?rd) op=[31:26]
#   JIRL   : rd[4:0], rj[9:5], offs16[25:10]                 op=[31:26]
#   I26    : offs26 (拆分 [9:0]=hi10, [25:10]=lo16)          op=[31:26]

INSTRUCTIONS = {
    # ---- 3R 算术/逻辑 ----
    "add.w":   ("3R", 0x00100000),
    "sub.w":   ("3R", 0x00110000),
    "slt":     ("3R", 0x00120000),
    "sltu":    ("3R", 0x00128000),
    "nor":     ("3R", 0x00140000),
    "and":     ("3R", 0x00148000),
    "or":      ("3R", 0x00150000),
    "xor":     ("3R", 0x00158000),
    "sll.w":   ("3R", 0x00170000),
    "srl.w":   ("3R", 0x00178000),
    "sra.w":   ("3R", 0x00180000),
    # ---- 3R 乘除 ----
    "mul.w":   ("3R", 0x001C0000),
    "mulh.w":  ("3R", 0x001C8000),
    "mulh.wu": ("3R", 0x001D0000),
    "div.w":   ("3R", 0x00200000),
    "mod.w":   ("3R", 0x00208000),
    "div.wu":  ("3R", 0x00210000),
    "mod.wu":  ("3R", 0x00218000),
    # ---- 2RI5 移位立即 ----
    "slli.w":  ("2RI5", 0x00408000),
    "srli.w":  ("2RI5", 0x00448000),
    "srai.w":  ("2RI5", 0x00488000),
    # ---- 2RI12 算术/逻辑立即 ----
    "slti":    ("2RI12", 0x02000000),
    "sltui":   ("2RI12", 0x02400000),
    "addi.w":  ("2RI12", 0x02800000),
    "andi":    ("2RI12", 0x03400000),
    "ori":     ("2RI12", 0x03800000),
    "xori":    ("2RI12", 0x03C00000),
    # ---- 访存 2RI12 ----
    "ld.b":    ("MEM", 0x28000000),
    "ld.h":    ("MEM", 0x28400000),
    "ld.w":    ("MEM", 0x28800000),
    "st.b":    ("MEM", 0x29000000),
    "st.h":    ("MEM", 0x29400000),
    "st.w":    ("MEM", 0x29800000),
    "ld.bu":   ("MEM", 0x2A000000),
    "ld.hu":   ("MEM", 0x2A400000),
    # ---- 1RI20 高位/PC 立即 ----
    "lu12i.w":   ("1RI20", 0x14000000),
    "pcaddu12i": ("1RI20", 0x1C000000),
    # ---- 2RI16 条件分支 ----
    "beq":     ("2RI16", 0x58000000),
    "bne":     ("2RI16", 0x5C000000),
    "blt":     ("2RI16", 0x60000000),
    "bge":     ("2RI16", 0x64000000),
    "bltu":    ("2RI16", 0x68000000),
    "bgeu":    ("2RI16", 0x6C000000),
    # ---- 跳转 ----
    "jirl":    ("JIRL", 0x4C000000),
    "b":       ("I26", 0x50000000),
    "bl":      ("I26", 0x54000000),
}

# 用于反汇编/译码：按 (mask, [(match,name)]) 分组，掩码从最具体到最不具体。
_MASK_GROUPS = [
    (0xFFFF8000, ["3R", "2RI5"]),
    (0xFFC00000, ["2RI12", "MEM"]),
    (0xFE000000, ["1RI20"]),
    (0xFC000000, ["2RI16", "JIRL", "I26"]),
]


def _build_decode_table():
    table = []  # list of (mask, match, name, fmt)
    for mask, fmts in _MASK_GROUPS:
        for name, (fmt, base) in INSTRUCTIONS.items():
            if fmt in fmts:
                table.append((mask, base & mask, name, fmt))
    return table


_DECODE_TABLE = _build_decode_table()


# ----------------------------------------------------------------------------
# 立即数辅助
# ----------------------------------------------------------------------------
def sign_extend(value, bits):
    """把 bits 位的无符号值按符号扩展为 Python 有符号整数。"""
    mask = 1 << (bits - 1)
    return (value ^ mask) - mask


def check_imm_signed(v, bits, ctx=""):
    lo, hi = -(1 << (bits - 1)), (1 << (bits - 1)) - 1
    if not (lo <= v <= hi):
        raise ValueError("立即数越界 (%d 位有符号 %d..%d): %d  %s" % (bits, lo, hi, v, ctx))
    return v & ((1 << bits) - 1)


def check_imm_unsigned(v, bits, ctx=""):
    if not (0 <= v <= (1 << bits) - 1):
        raise ValueError("立即数越界 (%d 位无符号): %d  %s" % (bits, v, ctx))
    return v & ((1 << bits) - 1)


# ----------------------------------------------------------------------------
# 编码：给定 mnemonic + 已解析字段，返回 32 位机器码
#   fields 是一个 dict，键取自 {rd, rj, rk, imm, offs}
# ----------------------------------------------------------------------------
def encode(name, fmt, base, fields):
    rd = fields.get("rd", 0) & 0x1F
    rj = fields.get("rj", 0) & 0x1F
    rk = fields.get("rk", 0) & 0x1F

    if fmt == "3R":
        return base | (rk << 10) | (rj << 5) | rd
    if fmt == "2RI5":
        ui5 = check_imm_unsigned(fields["imm"], 5, name)
        return base | (ui5 << 10) | (rj << 5) | rd
    if fmt == "2RI12":
        # andi/ori/xori 采用无符号 12 位；其余有符号 12 位
        if name in ("andi", "ori", "xori"):
            imm = check_imm_unsigned(fields["imm"], 12, name)
        else:
            imm = check_imm_signed(fields["imm"], 12, name)
        return base | (imm << 10) | (rj << 5) | rd
    if fmt == "MEM":
        imm = check_imm_signed(fields["imm"], 12, name)
        return base | (imm << 10) | (rj << 5) | rd
    if fmt == "1RI20":
        imm = fields["imm"] & 0xFFFFF  # 20 位，取低 20 位（值域检查在汇编器完成）
        return base | (imm << 5) | rd
    if fmt == "2RI16":
        # 分支：offs 已是字节偏移，必须 4 对齐
        offs = fields["offs"]
        if offs & 0x3:
            raise ValueError("分支偏移必须 4 字节对齐: %d" % offs)
        imm16 = check_imm_signed(offs >> 2, 16, name)
        return base | (imm16 << 10) | (rj << 5) | rd
    if fmt == "JIRL":
        offs = fields["offs"]
        if offs & 0x3:
            raise ValueError("jirl 偏移必须 4 字节对齐: %d" % offs)
        imm16 = check_imm_signed(offs >> 2, 16, name)
        return base | (imm16 << 10) | (rj << 5) | rd
    if fmt == "I26":
        offs = fields["offs"]
        if offs & 0x3:
            raise ValueError("跳转偏移必须 4 字节对齐: %d" % offs)
        imm26 = check_imm_signed(offs >> 2, 26, name) & 0x3FFFFFF
        lo16 = imm26 & 0xFFFF
        hi10 = (imm26 >> 16) & 0x3FF
        return base | (lo16 << 10) | hi10
    raise ValueError("未知格式 %s" % fmt)


# ----------------------------------------------------------------------------
# 译码：给定 32 位机器码，返回 (name, fmt, fields)；供黄金模型执行
# ----------------------------------------------------------------------------
def decode(word):
    word &= 0xFFFFFFFF
    for mask, match, name, fmt in _DECODE_TABLE:
        if (word & mask) == match:
            rd = word & 0x1F
            rj = (word >> 5) & 0x1F
            rk = (word >> 10) & 0x1F
            f = {"rd": rd, "rj": rj, "rk": rk}
            if fmt == "2RI5":
                f["imm"] = (word >> 10) & 0x1F
            elif fmt in ("2RI12", "MEM"):
                raw = (word >> 10) & 0xFFF
                if name in ("andi", "ori", "xori"):
                    f["imm"] = raw                       # 零扩展
                else:
                    f["imm"] = sign_extend(raw, 12)      # 符号扩展
            elif fmt == "1RI20":
                f["imm"] = (word >> 5) & 0xFFFFF
                f["imm_se"] = sign_extend(f["imm"], 20)
            elif fmt in ("2RI16", "JIRL"):
                imm16 = (word >> 10) & 0xFFFF
                f["offs"] = sign_extend(imm16, 16) << 2
            elif fmt == "I26":
                lo16 = (word >> 10) & 0xFFFF
                hi10 = word & 0x3FF
                imm26 = (hi10 << 16) | lo16
                f["offs"] = sign_extend(imm26, 26) << 2
            return name, fmt, f
    return None, None, None


if __name__ == "__main__":
    # 自检：编码后再译码应保持一致（抽样）
    samples = [
        ("add.w", "3R", {"rd": 4, "rj": 5, "rk": 6}),
        ("addi.w", "2RI12", {"rd": 4, "rj": 5, "imm": -3}),
        ("ld.w", "MEM", {"rd": 4, "rj": 3, "imm": 8}),
        ("lu12i.w", "1RI20", {"rd": 4, "imm": 0x12345}),
        ("beq", "2RI16", {"rj": 4, "rd": 5, "offs": -16}),
        ("b", "I26", {"offs": 0x1000}),
        ("slli.w", "2RI5", {"rd": 4, "rj": 5, "imm": 7}),
    ]
    for name, fmt, fields in samples:
        _, base = INSTRUCTIONS[name][0], INSTRUCTIONS[name][1]
        w = encode(name, fmt, base, fields)
        dn, dfmt, df = decode(w)
        print("%-9s -> 0x%08X -> %s %s" % (name, w, dn, df))
        assert dn == name, "decode mismatch %s vs %s" % (name, dn)
    print("isa_defs 自检通过")
