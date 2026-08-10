// ============================================================================
// tb_cpu.v —— 自校验测试平台（中断扩展）
//
// 流程:
//   1) 例化 cpu_core + inst_mem + data_mem, 加载 test.hex
//   2) 按键注入: 从 test/events.txt 读取注入周期列表, cyc 到达列表值时把 ext_intr
//      拉高（电平型外部中断线）；数据侧读 0xFFFF_F00C（MMIO 读）时由 data_mem 的
//      mmio_read 拉低 ext_intr（模拟 soc_top 的"读按键后清锁存"）。
//      注入与清锁存在同一同步点执行, 顺序确定。
//   3) 运行直至检测到程序停机（CPU 给出的 dbg_halt）或达超时
//   4) 从 expected.txt 读取黄金模型的参考值逐项比对：
//        - 寄存器:    "rNN hhhhhhhh"
//        - 内存字:    "m aaaaaaaa dddddddd"
//        - CSR 六个:  "c <name> <hex>" (crmd/prmd/estat/era/tcfg/tval)
//   5) 中断统计: 统计 ISR 首次进入次数与每次进入时的 cycle, $display 打印,
//      供集成阶段与黄金模型 --stats 对照。
//      （ISR 地址范围依 test.S 布局取 0x2000~0x2060；提交判定用 dbg_wb_we——
//       ISR 首条指令 csrwr t0,save0 写寄存器, 故能可靠触发。若 RTL 新增
//       dbg_wb_valid 提交标志, 可切换。）
//   6) 全部一致则打印 ">>> TEST PASSED"
//
// expected.txt 格式（由 tools/isa_sim.py 生成, 需扩展 CSR dump 与 watch）:
//   r00 00000000        (32 行寄存器)
//   m 000000fc 50415353 (若干监视内存字)
//   c crmd 00000001     (6 行 CSR: crmd/prmd/estat/era/tcfg/tval)
//   以 '#' 开头为注释
//
// 用法（run_sim.sh 已封装）:
//   iverilog -o sim.vvp -I rtl rtl/*.v sim/mem_sim.v sim/tb_cpu.v
//   vvp sim.vvp
// ============================================================================
`timescale 1ns/1ps

module tb_cpu;
    reg clk, rst_n;

    // CPU <-> 存储器
    wire [31:0] inst_addr, inst_rdata;
    wire [31:0] data_addr, data_wdata, data_rdata;
    wire [3:0]  data_we;

    // 调试提交口
    wire        dbg_wb_we;
    wire        dbg_wb_valid;                     // WB 级提交有效(中断/提交统计用)
    wire [4:0]  dbg_wb_rd;
    wire [31:0] dbg_wb_data, dbg_wb_pc;
    wire        dbg_halt;

    // 外部硬件中断线（电平, 高有效；仅由主流程同步进程驱动, 规避竞赛）
    reg         ext_intr;

    // 停机检测拍锁存的定时器值（与黄金模型"停机拍"口径一致）
    reg [31:0]  halt_tval;

    cpu_core dut (
        .clk(clk), .rst_n(rst_n),
        .ext_intr(ext_intr),
        .inst_addr(inst_addr), .inst_rdata(inst_rdata),
        .data_addr(data_addr), .data_we(data_we),
        .data_wdata(data_wdata), .data_rdata(data_rdata),
        .dbg_wb_we(dbg_wb_we), .dbg_wb_rd(dbg_wb_rd),
        .dbg_wb_data(dbg_wb_data), .dbg_wb_pc(dbg_wb_pc),
        .dbg_halt(dbg_halt),
        .dbg_wb_valid(dbg_wb_valid)
    );

    inst_mem #(.AW(13), .INIT_FILE("test/test.hex")) u_imem (
        .addr(inst_addr), .rdata(inst_rdata)
    );

    // MMIO 按键值: 0x1 = 按下
    wire mmio_read;
    data_mem #(.AW(12)) u_dmem (
        .clk(clk), .addr(data_addr), .we(data_we),
        .wdata(data_wdata), .rdata(data_rdata),
        .mmio_key(8'h01), .mmio_read(mmio_read)
    );

    // ---- 时钟 ----
    initial clk = 1'b0;
    always #5 clk = ~clk;   // 100 MHz

    // ---- 期望值存储 ----
    reg [31:0] exp_reg [0:31];
    reg        exp_reg_valid [0:31];
    reg [31:0] exp_mem_addr [0:255];
    reg [31:0] exp_mem_data [0:255];
    integer    exp_mem_n;

    // 期望 CSR：名称 -> 值；此处按规范约定六项, 索引固定 0~5
    localparam CSR_CNT = 6;
    reg [8*16-1:0] exp_csr_name [0:CSR_CNT-1];
    reg [31:0]     exp_csr_val  [0:CSR_CNT-1];
    reg            exp_csr_found[0:CSR_CNT-1];

    integer    errors;

    // 从 expected.txt 解析（简单状态机: 逐行读取）
    integer fd, code;
    reg [8*256-1:0] line;

    task load_expected;
        integer i;
        reg [8*300-1:0] l;
        begin
            for (i=0;i<32;i=i+1) exp_reg_valid[i]=1'b0;
            for (i=0;i<CSR_CNT;i=i+1) exp_csr_found[i]=1'b0;
            exp_mem_n = 0;
            fd = $fopen("test/expected.txt", "r");
            if (fd == 0) begin
                $display("ERROR: 无法打开 test/expected.txt (请先运行 isa_sim.py 生成)");
                $finish;
            end
            while (!$feof(fd)) begin
                code = $fgets(l, fd);
                if (code != 0) parse_line(l);
            end
            $fclose(fd);
        end
    endtask

    // 解析一行: "rNN hhhhhhhh" | "m aaaaaaaa dddddddd" | "c name hex" | "# ..."
    task parse_line;
        input [8*300-1:0] l;
        reg [8*8-1:0] rtag;
        integer rn;
        reg [31:0] a, d;
        integer n, k;
        reg [8*16-1:0] cname;
        begin
            // 寄存器行:  r%02d %08x
            n = $sscanf(l, "r%02d %h", rn, d);
            if (n == 2) begin
                exp_reg[rn] = d;
                exp_reg_valid[rn] = 1'b1;
            end else begin
                // 内存行: m %08x %08x
                n = $sscanf(l, "m %h %h", a, d);
                if (n == 2) begin
                    exp_mem_addr[exp_mem_n] = a;
                    exp_mem_data[exp_mem_n] = d;
                    exp_mem_n = exp_mem_n + 1;
                end else begin
                    // CSR 行: c %s %h  (crmd/prmd/estat/era/tcfg/tval)
                    n = $sscanf(l, "c %s %h", cname, d);
                    if (n == 2) begin
                        k = csr_index(cname);
                        if (k >= 0) begin
                            exp_csr_name[k] = cname;
                            exp_csr_val[k]  = d;
                            exp_csr_found[k]= 1'b1;
                        end
                    end
                end
            end
        end
    endtask

    // 依据名称索引期望 CSR（0..CSR_CNT-1）, 未知则返回 -1
    function integer csr_index;
        input [8*16-1:0] name;
        begin
            csr_index = -1;
            if (name == "crmd")  csr_index = 0;
            else if (name == "prmd")  csr_index = 1;
            else if (name == "estat") csr_index = 2;
            else if (name == "era")   csr_index = 3;
            else if (name == "tcfg")  csr_index = 4;
            else if (name == "tval")  csr_index = 5;
        end
    endfunction

    // 读 DUT CSR 当前值（层次引用 dut.u_csr.<name>；RTL 团队按规范实现）
    function [31:0] dut_csr_val;
        input [8*16-1:0] name;
        begin
            case (name)
                "crmd":  dut_csr_val = dut.u_csr.crmd;
                "prmd":  dut_csr_val = dut.u_csr.prmd;
                "estat": dut_csr_val = dut.u_csr.estat;
                "era":   dut_csr_val = dut.u_csr.era;
                "tcfg":  dut_csr_val = dut.u_csr.tcfg;
                "tval":  dut_csr_val = dut.u_csr.tval;
                default: dut_csr_val = 32'hxxxxxxxx;
            endcase
        end
    endfunction

    // ---- 比对 ----
    task check_results;
        integer i;
        integer k;
        reg [31:0] actual;
        reg [8*16-1:0] name;
        begin
            errors = 0;
            $display("==================== 寄存器比对 ====================");
            for (i=0;i<32;i=i+1) begin
                if (exp_reg_valid[i]) begin
                    actual = dut.u_rf.regs[i];
                    if (actual !== exp_reg[i]) begin
                        $display("  [X] r%0d  期望=%08x  实际=%08x", i, exp_reg[i], actual);
                        errors = errors + 1;
                    end
                end
            end
            $display("==================== 内存比对 ======================");
            for (i=0;i<exp_mem_n;i=i+1) begin
                actual = u_dmem.mem[exp_mem_addr[i][13:2]];
                if (actual !== exp_mem_data[i]) begin
                    $display("  [X] mem[%08x]  期望=%08x  实际=%08x",
                             exp_mem_addr[i], exp_mem_data[i], actual);
                    errors = errors + 1;
                end
            end
            $display("==================== CSR 比对 ======================");
            for (k=0;k<CSR_CNT;k=k+1) begin
                if (exp_csr_found[k]) begin
                    name = exp_csr_name[k];
                    actual = (name == "tval") ? halt_tval : dut_csr_val(name);
                    if (actual !== exp_csr_val[k]) begin
                        $display("  [X] csr.%s  期望=%08x  实际=%08x", name, exp_csr_val[k], actual);
                        errors = errors + 1;
                    end
                end
            end
            $display("====================================================");
            if (errors == 0) begin
                $display("");
                $display("   PPPP   AAAA  SSSS  SSSS");
                $display("   P  P  A  A  S     S    ");
                $display("   PPPP  AAAA   SSS   SSS ");
                $display("   P     A  A      S     S");
                $display("   P     A  A  SSSS  SSSS ");
                $display("");
                $display(">>> TEST PASSED  (mem[0xFC]=%08x, cycles=%0d)",
                         u_dmem.mem[32'h0FC>>2], cyc);
            end else begin
                $display(">>> TEST FAILED: %0d 处不匹配", errors);
            end
        end
    endtask

    // ---- 按键注入事件 ----
    localparam MAX_EVENT = 16;
    integer  event_cyc [0:MAX_EVENT-1];     // 注入周期列表
    integer  event_n;                        // 事件个数
    reg      event_fired [0:MAX_EVENT-1];

    // 从 test/events.txt 读取注入周期列表（与黄金模型 --events 同步, 单一事实来源）
    integer efd, iret;
    task load_events;
        integer i;
        begin
            event_n = 0;
            efd = $fopen("test/events.txt", "r");
            if (efd == 0) begin
                $display("WARN: 无法打开 test/events.txt, 按键注入关闭");
                event_n = 0;
            end else begin
                while (!$feof(efd) && event_n < MAX_EVENT) begin
                    iret = $fscanf(efd, "%d", event_cyc[event_n]);
                    if (iret == 1) begin
                        event_fired[event_n] = 1'b0;
                        event_n = event_n + 1;
                    end
                end
                $fclose(efd);
                for (i=0;i<event_n;i=i+1)
                    $display("  按键注入: cycle %0d", event_cyc[i]);
            end
        end
    endtask

    // ---- 中断统计 ----
    integer          intr_cnt;
    integer          intr_cyc [0:255];
    reg [31:0]       last_cmt_pc;
    localparam [31:0] ISR_LO = 32'h00002000;   // ISR 起始（test.S 布局）
    localparam [31:0] ISR_HI = 32'h00002060;   // ISR 范围上界（约 0x20 指令×4B）

    // ---- 主流程（同步: 注入/清锁存/停机检测/中断统计, 顺序确定, 规避竞赛） ----
    integer cyc;
    integer ev;
    initial begin
        $dumpfile("sim/wave.vcd");
        $dumpvars(0, tb_cpu);

        rst_n = 1'b0;
        ext_intr = 1'b0;
        cyc = 0;
        intr_cnt = 0;
        last_cmt_pc = 32'hFFFFFFFF;
        repeat (5) @(posedge clk);
        rst_n = 1'b1;

        load_expected;
        load_events;

        // 运行, 检测停机
        forever begin
            @(posedge clk);
            cyc = cyc + 1;

            // ---- 按键注入 + MMIO 清锁存（顺序确定）----
            // 先处理"读按键 MMIO 清锁存"，再处理"到达注入周期拉高"，
            // 两者同拍时以清锁存优先，保证电平型中断在采样后正确复位。
            if (mmio_read) begin
                ext_intr = 1'b0;              // ISR 读 0xFFFF_F00C -> 软件清按键锁存
            end
            for (ev=0; ev<event_n; ev=ev+1) begin
                if (!event_fired[ev] && (cyc == event_cyc[ev])) begin
                    event_fired[ev] = 1'b1;
                    ext_intr = 1'b1;          // 到达注入周期 -> 拉高 ext_intr
                    $display("  >> 周期 %0d: 按键注入 (ext_intr=1)", cyc);
                end
            end

            // ---- 中断统计: 提交 PC 从非 ISR 进入 ISR 范围 => 一次响应 ----
            // 提交判定: 规范 §6 提供的 dbg_wb_valid（WB 级提交有效标志）;
            // 若 RTL 暂未提供, 可改用 dbg_wb_we（ISR 首条指令写寄存器也会触发）。
            if (dbg_wb_valid) begin
`ifdef DBG_ISR
                // 临时调试: 记录 ISR / 主程序提交
                $display("  CMT cyc=%0d pc=%08x estat=%08x crmd=%02x", cyc, dbg_wb_pc, dut.u_csr.estat, dut.u_csr.crmd);
`endif
                if ((dbg_wb_pc >= ISR_LO) && (dbg_wb_pc < ISR_HI)) begin
                    if (!((last_cmt_pc >= ISR_LO) && (last_cmt_pc < ISR_HI))) begin
                        if (intr_cnt < 255) begin
                            intr_cyc[intr_cnt] = cyc;
                            intr_cnt = intr_cnt + 1;
                        end
                    end
                end
                last_cmt_pc = dbg_wb_pc;
            end

            // ---- 停机判定: CPU 给出 dbg_halt ----
            if (dbg_halt) begin
                // 锁存停机检测拍（b . EX 判定拍）的定时器值：停机后 repeat(6) 期间
                // 定时器仍递减（真实硬件行为），比对须用停机拍的值（与黄金模型一致）。
                halt_tval = dut.u_csr.tval;
                $display("检测到停机 (dbg_halt) 于 cycle %0d, 停机拍 tval=%08x", cyc, halt_tval);
                // 让最后已在流水线中的指令走完写回, 再比对
                repeat (6) @(posedge clk);
                report_intr_stats;
                check_results;
                $finish;
            end
            if (cyc > 200000) begin
                $display("超时! 未检测到停机 (cycle %0d, PC=0x%08x)", cyc, inst_addr);
                report_intr_stats;
                check_results;
                $finish;
            end
        end
    end

    // 打印中断统计（供集成阶段与黄金模型 --stats 对照）
    task report_intr_stats;
        integer i;
        begin
            $display("==================== 中断统计 =====================");
            $display("  中断响应(ISR 首次进入)次数: %0d", intr_cnt);
            for (i=0;i<intr_cnt;i=i+1)
                $display("    第 %0d 次: cycle %0d", i+1, intr_cyc[i]);
            $display("====================================================");
        end
    endtask

    // 可选: 打印每条提交指令（默认关闭, 需要时置 1）
    // 使用 +define+TRACE 可开启
`ifdef TRACE
    always @(posedge clk) begin
        if (rst_n && dbg_wb_we && dbg_wb_rd != 0)
            $display("  WB[%0d] pc=%08x  r%0d <= %08x", cyc, dbg_wb_pc, dbg_wb_rd, dbg_wb_data);
    end
`endif
endmodule
