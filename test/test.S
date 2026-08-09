# =============================================================================
# test.S — LoongArch LA32R 六级流水线 CPU 自测程序
#
# 目标：逐条验证全部 46 条指令。每条计算类指令都做 "算出结果 -> 与期望常量比较
#       -> 不等则跳 fail" 的自检；分支/跳转指令用 "应跳转则跳过 b fail" 的方式自检。
#       全部通过后向数据内存 0xFC 写入 "PASS"(0x50415353) 魔数并进入自旋停机。
#
# 验证手段：
#   1) 每个计算结果同时按顺序存入 results[] (数据内存 0x00 起)，丰富内存对照面；
#   2) 黄金模型 isa_sim.py 执行本程序，若能到达 pass 段即证明所有期望常量正确；
#   3) RTL testbench 运行后 dump 寄存器+内存，与黄金模型 expected.txt 逐字节比对。
#
# 寄存器约定：
#   a0=r4 a1=r5 a2=r6 a3=r7 a4=r8 a5=r9  —— 源操作数
#   t0=r12(结果) t1=r13(期望) t2=r14 t3=r15 t4=r16 t5=r17 t6=r18
#   fp=r22 —— load/store 暂存区基址(0x100)
#   s7=r30 —— results[] 写指针
#   s1=r24 s2=r25 —— 乘法特殊操作数;  s3=r26 s4=r27 —— 分支操作数;  s5=r28 —— -35
# =============================================================================

    .org 0

# ---------------- 初始化源操作数 ----------------
start:
    addi.w  a0, zero, 100          # a0 = 100
    addi.w  a1, zero, 7            # a1 = 7
    addi.w  a2, zero, -5           # a2 = -5   (0xFFFFFFFB)
    addi.w  a3, zero, -1           # a3 = -1   (0xFFFFFFFF)
    lu12i.w a4, 0x12345            # a4 = 0x12345000
    ori     a4, a4, 0x678          # a4 = 0x12345678
    lu12i.w a5, 0xA                # a5 = 0x0000A000
    ori     a5, a5, 0xBCD          # a5 = 0x0000ABCD
    addi.w  fp, zero, 0x100        # fp = 0x100 (访存暂存区)
    addi.w  s7, zero, 0            # s7 = 0     (results 指针)

# ================= 3R 算术/逻辑 (11) =================
    add.w   t0, a0, a1             # 100+7=107
    addi.w  t1, zero, 107
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    sub.w   t0, a0, a1             # 100-7=93
    addi.w  t1, zero, 93
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    slt     t0, a2, a1             # (-5<7)=1
    addi.w  t1, zero, 1
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    sltu    t0, a1, a0             # (7<100)=1
    addi.w  t1, zero, 1
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    nor     t0, a1, a0             # ~(7|100)=~0x67=0xFFFFFF98
    lu12i.w t1, 0xFFFFF
    ori     t1, t1, 0xF98
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    and     t0, a1, a0             # 7&100=4
    addi.w  t1, zero, 4
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    or      t0, a1, a0             # 7|100=103
    addi.w  t1, zero, 103
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    xor     t0, a1, a0             # 7^100=99
    addi.w  t1, zero, 99
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    sll.w   t0, a1, a0             # 7<<(100&31=4)=112
    addi.w  t1, zero, 112
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    srl.w   t0, a3, a1             # 0xFFFFFFFF>>7=0x01FFFFFF
    lu12i.w t1, 0x1FFF
    ori     t1, t1, 0xFFF
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    sra.w   t0, a3, a1             # (-1)>>7 = -1
    addi.w  t1, zero, -1
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

# ================= 乘除 (7) =================
    lu12i.w s1, 0x80000            # s1 = 0x80000000
    addi.w  s2, zero, 2            # s2 = 2
    addi.w  s5, zero, -35          # s5 = -35

    mul.w   t0, a1, a2             # 7*(-5) = -35
    addi.w  t1, zero, -35
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    mulh.w  t0, s1, s2             # high((-2^31)*2)=high(-2^32)=0xFFFFFFFF
    addi.w  t1, zero, -1
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    mulh.wu t0, s1, s2             # high(0x80000000*2)=high(0x100000000)=1
    addi.w  t1, zero, 1
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    div.w   t0, a0, a1             # 100/7 = 14
    addi.w  t1, zero, 14
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    mod.w   t0, a0, a1             # 100%7 = 2
    addi.w  t1, zero, 2
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    div.w   t0, s5, a1             # -35/7 = -5  (有符号向零)
    addi.w  t1, zero, -5
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    div.wu  t0, a0, a1             # 100/7 = 14 (无符号)
    addi.w  t1, zero, 14
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    mod.wu  t0, a0, a1             # 100%7 = 2 (无符号)
    addi.w  t1, zero, 2
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

# ================= 移位立即 (3) =================
    slli.w  t0, a1, 4              # 7<<4 = 112
    addi.w  t1, zero, 112
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    srli.w  t0, a3, 8             # 0xFFFFFFFF>>8 = 0x00FFFFFF
    lu12i.w t1, 0xFFF
    ori     t1, t1, 0xFFF
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    srai.w  t0, a3, 8             # (-1)>>8 = -1
    addi.w  t1, zero, -1
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

# ================= 算术/逻辑立即 (6) =================
    addi.w  t0, a0, -50            # 100-50 = 50
    addi.w  t1, zero, 50
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    slti    t0, a2, 0             # (-5<0)=1
    addi.w  t1, zero, 1
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    sltui   t0, a1, 100           # (7<100)=1
    addi.w  t1, zero, 1
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    andi    t0, a4, 0xFF          # 0x12345678 & 0xFF = 0x78
    addi.w  t1, zero, 0x78
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    ori     t0, zero, 0xABC       # 0xABC
    ori     t1, zero, 0xABC       # 期望同为 0xABC (0xABC 超出 addi.w 12位有符号范围)
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    xori    t0, a1, 0xFF          # 7 ^ 0xFF = 0xF8
    addi.w  t1, zero, 0xF8
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

# ================= 高位/PC 立即 (2) =================
    lu12i.w t0, 0x12345           # 0x12345000
    lu12i.w t1, 0x12345
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    pcaddu12i t2, 0               # t2 = PC_a
    pcaddu12i t3, 0               # t3 = PC_a + 4
    sub.w   t0, t3, t2            # 差应为 4
    addi.w  t1, zero, 4
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

# ================= 访存 (8) =================
    st.w    a4, fp, 0             # mem[0x100] = 0x12345678
    ld.w    t0, fp, 0            # 读回
    bne     t0, a4, fail          # load-use: 立即使用 t0
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    ld.b    t0, fp, 0            # 字节0 = 0x78 (符号扩展仍 0x78)
    addi.w  t1, zero, 0x78
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    ld.bu   t0, fp, 3            # 字节3 = 0x12
    addi.w  t1, zero, 0x12
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    addi.w  t4, zero, 0x80        # 待存字节 0x80
    st.b    t4, fp, 4            # mem[0x104] = 0x80
    ld.b    t0, fp, 4            # 符号扩展 -> 0xFFFFFF80
    lu12i.w t1, 0xFFFFF
    ori     t1, t1, 0xF80
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    ld.bu   t0, fp, 4            # 零扩展 -> 0x80
    addi.w  t1, zero, 0x80
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    lu12i.w t5, 0x8              # 构造 0x8ABC: 0x8000
    ori     t5, t5, 0xABC        # t5 = 0x8ABC
    st.h    t5, fp, 6           # mem[0x106..7] = 0x8ABC
    ld.h    t0, fp, 6           # 符号扩展 -> 0xFFFF8ABC
    lu12i.w t1, 0xFFFF8
    ori     t1, t1, 0xABC
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

    ld.hu   t0, fp, 6           # 零扩展 -> 0x00008ABC
    lu12i.w t1, 0x8
    ori     t1, t1, 0xABC
    bne     t0, t1, fail
    st.w    t0, s7, 0
    addi.w  s7, s7, 4

# ================= 条件分支 (6) 逐个测试"应跳转" =================
    addi.w  s3, zero, 5
    addi.w  s4, zero, 5
    beq     s3, s4, beq_ok        # 5==5 应跳
    b       fail
beq_ok:
    addi.w  s4, zero, 6
    bne     s3, s4, bne_ok        # 5!=6 应跳
    b       fail
bne_ok:
    addi.w  s3, zero, -1
    addi.w  s4, zero, 1
    blt     s3, s4, blt_ok        # -1<1 应跳
    b       fail
blt_ok:
    addi.w  s3, zero, 5
    addi.w  s4, zero, 5
    bge     s3, s4, bge_ok        # 5>=5 应跳
    b       fail
bge_ok:
    addi.w  s3, zero, 1
    addi.w  s4, zero, -1          # s4 = 0xFFFFFFFF (无符号最大)
    bltu    s3, s4, bltu_ok       # 1 < 0xFFFFFFFF 应跳
    b       fail
bltu_ok:
    bgeu    s4, s3, bgeu_ok       # 0xFFFFFFFF >= 1 应跳
    b       fail
bgeu_ok:
    # 反向(不应跳)校验：条件为假时绝不能跳转，否则落入 fail
    # 此时 s3=1, s4=0xFFFFFFFF(=-1 有符号)
    beq     s3, s4, fail          # 1 == -1 ? 否，不跳
    bne     s3, s3, fail          # 1 != 1 ? 否，不跳
    bge     s3, s4, ntk1          # 有符号 1 >= -1 ? 是，应跳过下一句
    b       fail
ntk1:
    bltu    s4, s3, fail          # 无符号 0xFFFFFFFF < 1 ? 否，不跳

# ================= 跳转: bl / jirl / b (3) =================
    addi.w  a0, zero, 10
    addi.w  a1, zero, 20
    bl      func                  # 调用，ra=返回地址
    addi.w  t1, zero, 30          # <- 返回落点
    bne     t0, t1, fail          # func 结果应为 30
    st.w    t0, s7, 0
    addi.w  s7, s7, 4
    b       pass                  # 无条件跳到 pass
func:
    add.w   t0, a0, a1            # 10+20=30
    jirl    zero, ra, 0           # 返回 (pc = ra)

# ================= 通过 =================
pass:
    lu12i.w t0, 0x50415          # 0x50415000
    ori     t0, t0, 0x353         # t0 = 0x50415353 = "PASS"
    st.w    t0, fp, 0x1F0         # mem[0x2F0]  (演示区, 备用)
    st.w    t0, zero, 0xFC        # mem[0xFC] = PASS  (被 watch 监视)
end:
    b       end                   # 自旋停机

# ================= 失败 =================
fail:
    lu12i.w t0, 0xDEADB
    ori     t0, t0, 0xEEF         # 0xDEADBEEF
    st.w    t0, zero, 0xFC        # mem[0xFC] = 0xDEADBEEF
fail_loop:
    b       fail_loop             # 自旋停机
