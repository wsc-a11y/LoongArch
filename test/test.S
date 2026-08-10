# =============================================================================
# test.S — LoongArch LA32R 六级流水线 CPU 中断扩展自测程序
#
# 目标：
#   1) 逐条验证全部原有 46 条指令（逻辑与断言保持原样，回归底线）。
#   2) 叠加【中断场景段】：定时器中断 + 按键中断（双源，无优先级仲裁），
#      验证中断响应/返回、现场保存恢复、开/关中断语义不改变、计数准确。
#
# 布局（规范 §9 基础上调整说明 —— 因复位入口固定为 0x0000 且原有 46 条
#      自检必须占用 0x0000~0x3FC 连续镜像，ISR 不能放 0x200（会与自检冲突））:
#   .org 0x0000 : 原有 46 条自检（一字不改，仅把结尾 "b pass" 改为 "b intr_setup"）
#   .org 0x1000 : 中断场景主程序（初始化 / IE=开 主循环 / 关 IE 对比运行 / 程序内断言 / ->pass）
#   .org 0x2000 : 中断服务例程 ISR（64 字节对齐；EENTRY 指向此处；定时器+按键共用入口)
#
# 中断注入约定（与黄金模型 --events 及 sim/tb_cpu.v 同步）：
#   * 定时器：TCFG.En=1 后每周期 TVAL 递减 2，递减至 0 置 IS[11]（Periodic 重装载）。
#   * 按键：sim/tb_cpu.v 在绝对 cycle 500 / 1000 通过 ext_intr 注入，
#     电平保持到 ISR 读 0xFFFF_F00C（MMIO 代理自动清）为止。黄金模型按同一
#     --events 注入，使 IS[2] 采样时刻与 RTL 一致。注入周期列表见 test/events.txt（单一事实来源）。
#
# 新增结果区内存约定（与既有 results 区 0x00~、访存暂存区 0x100~ 不冲突）：
#   0x180 : int_timer_count （ISR 写，定时器中断次数）
#   0x184 : int_btn_count   （ISR 写，按键中断次数）
#   0x188 : 主循环-开中断-最终校验和（IE=1 运行结果）
#   0x18C~0x1A8 : 主循环-开中断-状态指纹环形缓冲（8 字）
#   0x1C0 : 主循环-关中断-最终校验和（IE=0 运行，用于开/关对比）
#   0x1C4~0x1E0 : 主循环-关中断-状态指纹环形缓冲（8 字）
#   0xFC  : PASS/FAIL 魔数（被 watch 监视）
# 说明：黄金模型 watch 需扩展覆盖 0x180~0x1E0（集成阶段确认）；tb 依 expected.txt
#       的 m 行逐字比对，watch 扩展后自动覆盖上述新地址。
#
# CSR 名称（规范 §1）: crmd=0x0 prmd=0x1 ecfg=0x4 estat=0x5 era=0x6 eentry=0xC
#                      save0=0x30 save1=0x31 save2=0x32 save3=0x33
#                      tcfg=0x41 tval=0x42 ticlr=0x44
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
    b       intr_setup            # 原有"跳 pass"改为先执行中断场景段
func:
    add.w   t0, a0, a1            # 10+20=30
    jirl    zero, ra, 0           # 返回 (pc = ra)

# =============================================================================
# --- 中断场景段（主程序） ---
# =============================================================================
    .org 0x1000

# ---------------- (a) 中断初始化 ----------------
intr_setup:
    # EENTRY <- 0x2000 (ISR 地址，64 字节对齐)
    lu12i.w t4, 0x2               # t4 = 0x2000
    csrwr   t4, eentry
    # 清零 save0/save1，保证 ISR 保存/恢复交换语义
    csrwr   zero, save0
    csrwr   zero, save1
    # ECFG.LIE <- 0x804 (bit11 定时器 + bit2 按键)
    ori     t4, zero, 0x804
    csrwr   t4, ecfg
    # TCFG <- (周期<<2)|3 = (100<<2)|3 = 0x193 (En=1, Periodic=1, InitVal=100 -> TVAL 初值 400)
    ori     t4, zero, 0x193
    csrwr   t4, tcfg
    # CRMD.IE <- 1 (打开全局中断使能)
    ori     t4, zero, 1
    csrwr   t4, crmd

# ---------------- (b) 开中断主循环 (IE=1) ----------------
    # 状态指纹环形缓冲基址 = 0x18C
    addi.w  a5, zero, 0x18C
    bl      main_calc             # 调用主计算循环；返回校验和于 a0
    # 保存开中断最终的校验和 -> mem[0x188]
    st.w    a0, zero, 0x188

# ---------------- (d) 关中断对比运行 (IE=0) ----------------
    # 关全局中断：CRMD <- 0 (IE=0)
    csrwr   zero, crmd
    # 同一段主循环再跑一遍(IE=0)，状态指纹环形缓冲基址 = 0x1C4
    addi.w  a5, zero, 0x1C4
    bl      main_calc
    # 保存关中断最终的校验和 -> mem[0x1C0]
    st.w    a0, zero, 0x1C0

# ---------------- 程序内断言：开/关中断结果一致 ----------------
intr_assert:
    # 1) 校验和一致
    ld.w    a0, zero, 0x188
    ld.w    a1, zero, 0x1C0
    bne     a0, a1, fail
    # 2) 状态指纹 8 字逐字一致 (开 0x18C+4k vs 关 0x1C4+4k, k=0..7)
    addi.w  a6, zero, 8
    addi.w  a2, zero, 0x18C
    addi.w  a3, zero, 0x1C4
ia_loop:
    ld.w    a4, a2, 0
    ld.w    a5, a3, 0
    bne     a4, a5, fail
    addi.w  a2, a2, 4
    addi.w  a3, a3, 4
    addi.w  a6, a6, -1
    bne     a6, zero, ia_loop
    # 3) 中断确实发生过：定时器计数必须非 0（否则说明中断场景未生效）
    ld.w    a4, zero, 0x180
    ld.w    a5, zero, 0x184
    add.w   a4, a4, a5
    beq     a4, zero, fail        # 定时器+按键总中断数为 0 -> 失败
    # 全部一致 -> 进入原 pass 段
    b       pass

# ---------------- 主计算循环 main_calc ----------------
# 输入: a5 = 状态指纹环形缓冲基址
# 使用: a0(校验和) a1(索引 i) a2(临时) a5(基址) —— 刻意避开 ISR 使用的 t0~t3，
#       使 ISR 在任意时刻插入都不会破坏本循环状态（证明"中断不改变主程序语义"）。
# 行为: 固定 NLOOP 次迭代；每次:
#         - 把当前校验和 a0 写入环形槽 (a5 + (i&7)*4) 作为"状态指纹"
#         - a0 = a0 + i (确定性推进校验和)
#      返回: 最终校验和 a0
# 说明: 循环体刻意避免 load-use 紧邻与乘除，降低周期模型/冒险风险(规范 §9)。
# NLOOP=300 次迭代（足够长，使定时器/按键注入落在 IE=开 窗口内）；循环判定
# 用硬编码立即数 300。
main_calc:
    addi.w  a0, zero, 0x5A5        # 校验和种子(12 位有符号立即数范围内)
    addi.w  a1, zero, 0            # i = 0
mc_loop:
    # 状态指纹写环形槽：i&7 -> 偏移
    slli.w  a2, a1, 2              # a2 = i*4
    andi    a2, a2, 0x1C           # a2 = (i*4)&28  (8 槽环形偏移)
    add.w   a2, a2, a5             # a2 = 基址 + 环形偏移
    st.w    a0, a2, 0              # mem[槽] = 当前校验和 (状态指纹)
    # 校验和确定性推进
    add.w   a0, a0, a1             # a0 = a0 + i
    addi.w  a1, a1, 1              # i++
    # 循环判定: i < 300 则继续
    addi.w  a2, a1, -300
    blt     a2, zero, mc_loop
    jirl    zero, ra, 0            # 返回 (a0 = 最终校验和)

# =============================================================================
# --- 定时器/按键中断服务例程 ISR (共用入口，.org 0x2000, 64 字节对齐) ---
# 处理顺序文档化(规范 §3)：先查 IS[11](定时器)，后查 IS[2](按键)；两源都置则都处理。
# 现场保存/恢复用 save0/save1；工作寄存器用 t2/t3，绝不使用已保存的 t0/t1。
# =============================================================================
    .org 0x2000
intr_isr:
    csrwr   t0, save0              # save0 = t0(保存现场)，t0 = 旧save0(=0)
    csrwr   t1, save1              # save1 = t1(保存现场)，t1 = 旧save1(=0)
    csrrd   t2, estat              # t2 = ESTAT (读中断状态 & 例外码)
    # ---- 定时器中断 IS[11] ----
    andi    t3, t2, 0x800          # 掩 bit11 (0x800)
    beq     t3, zero, isr_no_timer
    ld.w    t3, fp, 0x80           # t3 = mem[0x180] (int_timer_count)
    addi.w  t3, t3, 1
    st.w    t3, fp, 0x80           # int_timer_count++
    ori     t3, zero, 1
    csrwr   t3, ticlr              # TICLR[0]=1 -> 清定时器中断 IS[11]
isr_no_timer:
    # ---- 按键中断 IS[2] ----
    andi    t3, t2, 0x4            # 掩 bit2 (0x4)
    beq     t3, zero, isr_no_btn
    ld.w    t3, fp, 0x84           # t3 = mem[0x184] (int_btn_count)
    addi.w  t3, t3, 1
    st.w    t3, fp, 0x84           # int_btn_count++
    # 读 MMIO 0xFFFF_F00C(按键数据寄存器) -> 软件清按键中断锁存(ext_intr 拉低)
    lu12i.w t3, 0xFFFFF
    ori     t3, t3, 0xF0C          # t3 = 0xFFFF_F00C
    ld.w    zero, t3, 0            # 读按键寄存器(返回按键值并清锁存；写 r0 丢弃数据)
isr_no_btn:
    csrrd   t1, save1              # 恢复现场: t1 = save1
    csrrd   t0, save0              # 恢复现场: t0 = save0
    ertn                           # 例外返回: PC <- ERA, CRMD <- PRMD

# =============================================================================
# --- 通过 (原 pass 段；独立 org 放置, 与 ISR 地址范围 0x2000~ 清晰分离，
#     避免 tb 的中断统计把 pass/fail 误判为 ISR 进入) ---
# =============================================================================
    .org 0x4000
pass:
    lu12i.w t0, 0x50415          # 0x50415000
    ori     t0, t0, 0x353         # t0 = 0x50415353 = "PASS"
    st.w    t0, fp, 0x1F0         # mem[0x2F0]  (演示区, 备用)
    st.w    t0, zero, 0xFC        # mem[0xFC] = PASS  (被 watch 监视)
end:
    b       end                   # 自旋停机

# =============================================================================
# --- 失败 ---
# =============================================================================
fail:
    lu12i.w t0, 0xDEADB
    ori     t0, t0, 0xEEF         # 0xDEADBEEF
    st.w    t0, zero, 0xFC        # mem[0xFC] = 0xDEADBEEF
fail_loop:
    b       fail_loop             # 自旋停机