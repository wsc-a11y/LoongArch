// ============================================================================
// tb_cpu.v —— 自校验测试平台
//
// 流程:
//   1) 例化 cpu_core + inst_mem + data_mem, 加载 test.hex
//   2) 运行直至检测到程序停机（PC 落在自旋 "b ." 处连续多拍不变）或达超时
//   3) 从 expected.txt 读取黄金模型的寄存器与内存参考值, 逐项比对
//   4) 打印每个寄存器/内存字的 期望 vs 实际, 全部一致则打印 ">>> TEST PASSED"
//
// expected.txt 格式（由 tools/isa_sim.py 生成）:
//   r00 00000000        (32 行寄存器)
//   m 000000fc 50415353 (若干监视内存字)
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
    wire [4:0]  dbg_wb_rd;
    wire [31:0] dbg_wb_data, dbg_wb_pc;
    wire        dbg_halt;

    cpu_core dut (
        .clk(clk), .rst_n(rst_n),
        .inst_addr(inst_addr), .inst_rdata(inst_rdata),
        .data_addr(data_addr), .data_we(data_we),
        .data_wdata(data_wdata), .data_rdata(data_rdata),
        .dbg_wb_we(dbg_wb_we), .dbg_wb_rd(dbg_wb_rd),
        .dbg_wb_data(dbg_wb_data), .dbg_wb_pc(dbg_wb_pc),
        .dbg_halt(dbg_halt)
    );

    inst_mem #(.AW(12), .INIT_FILE("test/test.hex")) u_imem (
        .addr(inst_addr), .rdata(inst_rdata)
    );

    data_mem #(.AW(12)) u_dmem (
        .clk(clk), .addr(data_addr), .we(data_we),
        .wdata(data_wdata), .rdata(data_rdata)
    );

    // ---- 时钟 ----
    initial clk = 1'b0;
    always #5 clk = ~clk;   // 100 MHz

    // ---- 停机检测: PC 连续多拍不变（自旋 b .）----
    reg [31:0] last_pc;
    integer    same_cnt;
    integer    cyc;

    // ---- 期望值存储 ----
    reg [31:0] exp_reg [0:31];
    reg        exp_reg_valid [0:31];
    reg [31:0] exp_mem_addr [0:63];
    reg [31:0] exp_mem_data [0:63];
    integer    exp_mem_n;

    integer    errors;

    // 从 expected.txt 解析（简单状态机: 逐行读取）
    integer fd, code;
    reg [8*256-1:0] line;
    reg [8*16-1:0]  tag;
    integer         idx;
    reg [31:0]      v1, v2;

    task load_expected;
        integer i;
        reg [8*300-1:0] l;
        begin
            for (i=0;i<32;i=i+1) exp_reg_valid[i]=1'b0;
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

    // 解析一行: "rNN hhhhhhhh" 或 "m aaaaaaaa dddddddd" 或 "# ..."
    task parse_line;
        input [8*300-1:0] l;
        reg [8*8-1:0] rtag;
        integer rn;
        reg [31:0] a, d;
        integer n;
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
                end
            end
        end
    endtask

    // ---- 比对 ----
    task check_results;
        integer i;
        reg [31:0] actual;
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

    // ---- 主流程 ----
    initial begin
        $dumpfile("sim/wave.vcd");
        $dumpvars(0, tb_cpu);

        rst_n = 1'b0;
        last_pc = 32'hFFFF_FFFF;
        same_cnt = 0;
        cyc = 0;
        repeat (5) @(posedge clk);
        rst_n = 1'b1;

        load_expected;

        // 运行, 检测停机
        forever begin
            @(posedge clk);
            cyc = cyc + 1;
            last_pc = inst_addr;

            // 停机判定: 由 CPU 核给出 dbg_halt（EX 级出现 "b ." 自旋分支）, 明确可靠。
            if (dbg_halt) begin
                // 让最后已在流水线中的指令走完写回, 再比对
                repeat (6) @(posedge clk);
                $display("检测到停机 (dbg_halt) 于 cycle %0d", cyc);
                check_results;
                $finish;
            end
            if (cyc > 100000) begin
                $display("超时! 未检测到停机 (cycle %0d, PC=0x%08x)", cyc, inst_addr);
                check_results;
                $finish;
            end
        end
    end

    // 可选: 打印每条提交指令（默认关闭, 需要时置 1）
    // 使用 +define+TRACE 可开启
`ifdef TRACE
    always @(posedge clk) begin
        if (rst_n && dbg_wb_we && dbg_wb_rd != 0)
            $display("  WB  pc=%08x  r%0d <= %08x", dbg_wb_pc, dbg_wb_rd, dbg_wb_data);
    end
`endif
endmodule
