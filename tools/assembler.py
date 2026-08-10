# -*- coding: utf-8 -*-
"""
assembler.py — 极简 LoongArch LA32R 汇编器（两趟）

用法:
    python tools/assembler.py test/test.S -o test/test.hex

功能:
  - 支持标签、注释 (# 或 //)、.org/.word 伪指令
  - 支持全部 46 条指令（见 isa_defs.INSTRUCTIONS）
  - 分支/跳转支持用标签，自动计算 PC 相对偏移
  - 生成两种输出:
       test.hex      每行 8 位十六进制机器码（供 $readmemh 使用）
       test.hex.lst  反汇编清单（地址 + 机器码 + 源行），便于对照调试

指令语法（AT&T 风格逗号分隔，寄存器可用 r5 或 a0 等别名）:
  3R    :  add.w  rd, rj, rk
  2RI5  :  slli.w rd, rj, ui5
  2RI12 :  addi.w rd, rj, si12        (andi/ori/xori 立即数无符号)
  MEM   :  ld.w   rd, rj, si12        (等价 rd, si12(rj))
  1RI20 :  lu12i.w rd, si20
  分支  :  beq    rj, rd, label       (比较 rj 与 rd)
  jirl  :  jirl   rd, rj, offs/label
  b/bl  :  b      label
  CSR   :  csrrd  rd, csr_num / csrwr rd, csr_num / csrxchg rd, rj, csr_num
           (csr_num 支持数字或 CSR 名称, 如 tcfg/estat/save0, 见 isa_defs.CSR_NAMES)
  ertn  :  ertn   (无操作数)
"""

import sys
import os

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import isa_defs as I


class AsmError(Exception):
    pass


def parse_imm(tok, labels=None, cur_pc=None):
    """解析立即数：十进制/十六进制/标签。若是标签返回 ('label', name)。"""
    t = tok.strip()
    # 十六进制
    try:
        if t.lower().startswith("0x") or t.lower().startswith("-0x"):
            return int(t, 16)
        return int(t, 10)
    except ValueError:
        pass
    if labels is not None and t in labels:
        return labels[t]
    return ("label", t)


def split_operands(s):
    return [x.strip() for x in s.split(",") if x.strip() != ""]


def first_pass(lines):
    """收集标签地址、展开每一条源指令为 (pc, mnemonic, operands, raw)。"""
    pc = 0
    labels = {}
    items = []  # (pc, kind, payload, raw)
    for lineno, raw in enumerate(lines, 1):
        # 去注释
        line = raw.split("#", 1)[0]
        line = line.split("//", 1)[0]
        line = line.strip()
        if not line:
            continue
        # 标签（可能与指令同一行，也可能一行多个标签）
        # 只有当冒号出现在第一个记号内时才视为标签，避免误伤 imm(rj) 等语法
        while ":" in line:
            head = line.split(None, 1)[0]
            if ":" not in head:
                break
            label = line.split(":", 1)[0].strip()
            if not label or " " in label:
                break
            labels[label] = pc
            line = line.split(":", 1)[1].strip()
        if not line:
            continue
        parts = line.split(None, 1)
        mnem = parts[0].lower()
        rest = parts[1].strip() if len(parts) > 1 else ""

        if mnem == ".org":
            pc = parse_imm(rest)
            if not isinstance(pc, int):
                raise AsmError("第%d行 .org 需要常量" % lineno)
            continue
        if mnem == ".word":
            for _tok in split_operands(rest):
                items.append((pc, ".word", _tok, (lineno, raw.rstrip())))
                pc += 4
            continue
        items.append((pc, mnem, rest, (lineno, raw.rstrip())))
        pc += 4
    return labels, items


def assemble_one(pc, mnem, rest, labels):
    if mnem == ".word":
        v = parse_imm(rest, labels)
        if isinstance(v, tuple):
            v = labels[v[1]]
        return v & 0xFFFFFFFF

    if mnem not in I.INSTRUCTIONS:
        raise AsmError("未知指令: %s" % mnem)
    fmt, base = I.INSTRUCTIONS[mnem]
    ops = split_operands(rest)
    f = {}

    def R(i):
        return I.reg_num(ops[i])

    def resolve_imm(tok):
        v = parse_imm(tok, labels)
        if isinstance(v, tuple):
            raise AsmError("未定义标签: %s" % v[1])
        return v

    if fmt == "3R":
        f["rd"], f["rj"], f["rk"] = R(0), R(1), R(2)
    elif fmt == "2RI5":
        f["rd"], f["rj"] = R(0), R(1)
        f["imm"] = resolve_imm(ops[2])
    elif fmt in ("2RI12", "MEM"):
        # 支持 "rd, rj, imm" 或 "rd, imm(rj)"
        if len(ops) == 2 and "(" in ops[1]:
            immpart, rjpart = ops[1].split("(", 1)
            f["rd"] = R(0)
            f["rj"] = I.reg_num(rjpart.rstrip(")"))
            f["imm"] = resolve_imm(immpart)
        else:
            f["rd"], f["rj"] = R(0), R(1)
            f["imm"] = resolve_imm(ops[2])
    elif fmt == "1RI20":
        f["rd"] = R(0)
        v = resolve_imm(ops[1])
        # 20 位：允许有符号或无符号写法
        if not (-(1 << 19) <= v <= (1 << 20) - 1):
            raise AsmError("%s 立即数越界(20位): %d" % (mnem, v))
        f["imm"] = v & 0xFFFFF
    elif fmt == "2RI16":
        # beq rj, rd, label
        f["rj"], f["rd"] = R(0), R(1)
        v = parse_imm(ops[2], labels)
        if isinstance(v, tuple):
            raise AsmError("未定义标签: %s" % v[1])
        # label 求得的是绝对地址；转成相对偏移
        f["offs"] = (v - pc) if _looks_like_label(ops[2]) else v
    elif fmt == "JIRL":
        # jirl rd, rj, offs/label
        f["rd"], f["rj"] = R(0), R(1)
        v = parse_imm(ops[2], labels)
        if isinstance(v, tuple):
            raise AsmError("未定义标签: %s" % v[1])
        f["offs"] = (v - pc) if _looks_like_label(ops[2]) else v
    elif fmt == "I26":
        v = parse_imm(ops[0], labels)
        if isinstance(v, tuple):
            raise AsmError("未定义标签: %s" % v[1])
        f["offs"] = (v - pc) if _looks_like_label(ops[0]) else v
    elif fmt == "CSRRD":
        # csrrd rd, csr_num / csrwr rd, csr_num
        f["rd"] = R(0)
        f["csr_num"] = I.csr_num(ops[1])
    elif fmt == "CSRX":
        # csrxchg rd, rj, csr_num
        f["rd"], f["rj"] = R(0), R(1)
        f["csr_num"] = I.csr_num(ops[2])
    elif fmt == "ERTN":
        if ops:
            raise AsmError("ertn 无操作数")
        f = {}
    else:
        raise AsmError("内部错误 fmt=%s" % fmt)

    return I.encode(mnem, fmt, base, f)


def _looks_like_label(tok):
    t = tok.strip()
    try:
        int(t, 0)
        return False
    except ValueError:
        return True


def assemble(text):
    lines = text.splitlines()
    labels, items = first_pass(lines)
    out = []  # (pc, word, raw)
    for pc, mnem, rest, (lineno, raw) in items:
        try:
            word = assemble_one(pc, mnem, rest, labels)
        except (AsmError, ValueError) as e:
            raise AsmError("第%d行: %s\n    %s" % (lineno, e, raw))
        out.append((pc, word & 0xFFFFFFFF, raw))
    return labels, out


def main(argv):
    if len(argv) < 2:
        print("用法: python assembler.py <in.S> [-o out.hex]")
        return 1
    inp = argv[1]
    out = None
    if "-o" in argv:
        out = argv[argv.index("-o") + 1]
    if out is None:
        out = os.path.splitext(inp)[0] + ".hex"

    with open(inp, "r", encoding="utf-8") as fh:
        text = fh.read()

    labels, prog = assemble(text)

    # 按地址排序，输出连续镜像（.org 之间的空洞填 0）
    prog_sorted = sorted(prog, key=lambda x: x[0])
    max_pc = prog_sorted[-1][0] if prog_sorted else 0
    mem = {pc: w for pc, w, _ in prog}

    hex_lines = []
    lst_lines = []
    for addr in range(0, max_pc + 4, 4):
        w = mem.get(addr, 0)
        hex_lines.append("%08x" % w)
    with open(out, "w", encoding="utf-8") as fh:
        fh.write("\n".join(hex_lines) + "\n")

    # 反汇编清单
    for pc, w, raw in prog:
        lst_lines.append("0x%04X: %08X    %s" % (pc, w, raw.strip()))
    with open(out + ".lst", "w", encoding="utf-8") as fh:
        fh.write("\n".join(lst_lines) + "\n")

    print("汇编完成: %d 条指令 -> %s" % (len(prog), out))
    print("标签: " + ", ".join("%s=0x%X" % (k, v) for k, v in sorted(labels.items(), key=lambda x: x[1])))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
