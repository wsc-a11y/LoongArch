// ============================================================================
// inst_rom.v —— 指令 ROM（可综合, 异步读）
//
// 用 $readmemh 从 test.hex 初始化。Vivado 综合时会推断为分布式 ROM 或 BRAM。
// 异步读与 CPU 核 IF 级匹配（组合返回指令）。
//
// 深度默认 1024 字 (4KB)。如需更大程序, 调整 AW。
// ============================================================================
module inst_rom #(
    parameter AW = 10,                       // 字地址位宽: 2^10 = 1024 字
    parameter INIT_FILE = "test.hex"
) (
    input  [31:0] addr,                      // 字节地址
    output [31:0] rdata
);
    localparam DEPTH = (1 << AW);
    (* rom_style = "block" *)
    reg [31:0] rom [0:DEPTH-1];

    integer i;
    initial begin
        for (i = 0; i < DEPTH; i = i + 1) rom[i] = 32'h0000_0000;
        $readmemh(INIT_FILE, rom);
    end

    assign rdata = rom[addr[AW+1:2]];
endmodule
