// S1 old vs new (sim/h264/tools/r3b/s1_eq.sh): dump every MB record, the three costs and each
// mode's SAD on random / smooth / flat content; -DOUT="file", -DBASE for the pre-R3b S1
`timescale 1ps / 1ps
module s1_eq_tb;
    reg clk = 0, rst = 1;
    always #5 clk = ~clk;
    reg frm_valid = 0; wire frm_ready;
    reg [6:0] fw, fh; reg [5:0] fq;
    wire sp_ready; reg [127:0] sp_data;
    wire cxr_en; wire [8:0] cxr_addr; reg [63:0] cxr_data, cx1;
    wire mb_valid; wire [6:0] mb_x, mb_y; wire mb_i16; wire [31:0] modes; wire [1:0] m16, mc; wire [5:0] qp;
    reg  done_p = 0;
    reg  sp_valid = 0, mb_ready = 0;
    s1_intra u (.clk(clk), .rst(rst), .frm_valid(frm_valid), .frm_ready(frm_ready), .frm_mbw(fw), .frm_mbh(fh),
        .frm_qp(fq), .sp_valid(sp_valid), .sp_ready(sp_ready), .sp_data(sp_data), .cxr_en(cxr_en), .cxr_addr(cxr_addr),
        .cxr_data(cxr_data), .s2_mbdone(done_p), .mb_valid(mb_valid), .mb_ready(mb_ready), .mb_x(mb_x), .mb_y(mb_y),
        .mb_i16(mb_i16), .mb_i4modes(modes), .mb_i16mode(m16), .mb_cmode(mc), .mb_qp(qp), .mb_cost4(), .mb_cost16(), .mb_inter(1'b0));
    integer f, kind, i, nmb, seed, seedd, seedc, sc;
    integer base, gx, gy, j; reg [31:0] h4;
    function [7:0] smp; input integer k, x, y, b; integer v; begin
        case (k)
            0: v = $random(sc);
            1: v = b + 3 * x + 2 * y + ($random(sc) & 3);
            2: v = b + ($random(sc) & 1);
            default: v = b - 5 * x + 7 * y + ($random(sc) & 7);
        endcase
        smp = v < 0 ? 0 : v > 255 ? 255 : v;
    end endfunction
    always @(posedge clk) begin
        sc = cxr_addr * 7919 + fr * 104729;
        cx1 <= {smp(kind, cxr_addr, 0, base), smp(kind, cxr_addr, 1, base), smp(kind, 2, 2, base), smp(kind, 3, 3, base),
                smp(kind, 4, 4, base), smp(kind, 5, 5, base), smp(kind, 6, 6, base), smp(kind, 7, 7, base)};
        cxr_data <= cx1;
        done_p <= mb_valid && mb_ready;
        if (mb_valid && mb_ready) begin
            h4 = 0;
            for (j = 0; j < 48; j = j + 1) h4 = h4 * 31 + u.i4sad[j];
`ifdef BASE
            $fdisplay(f, "%0d %0d %0d %08x %0d %0d %0d %0d %0d | %0d %0d %0d %0d %0d %0d %0d %0d %0d", mb_x, mb_y, mb_i16, modes, m16, mc, u.cost4, u.cost16, u.costc,
                u.i16sad[0], u.i16sad[1], u.i16sad[2], u.i16sad[3], u.csad[0], u.csad[1], u.csad[2], u.csad[3], h4);
`else
            $fdisplay(f, "%0d %0d %0d %08x %0d %0d %0d %0d %0d | %0d %0d %0d %0d %0d %0d %0d %0d %0d", mb_x, mb_y, mb_i16, modes, m16, mc, u.cost4, u.cost16, u.costc,
                u.acc[0], u.acc[1], u.acc[2], u.acc[3], u.acc[4], u.acc[5], u.acc[6], u.acc[7], h4);
`endif
        end
    end
    always @(negedge clk) begin
        sp_valid <= ($random(seed) & 3) != 0;
        mb_ready <= ($random(seed) & 3) != 0;
        if (take) begin
            sc = seedd;
            for (i = 0; i < 16; i = i + 1) sp_data[8*i +: 8] = smp(kind, i, $random(sc) & 15, base);
            seedd = sc;
        end
    end
    integer fr;
    reg take = 1;
    always @(posedge clk) take <= sp_valid && sp_ready;
    initial begin
        seed = 7; seedd = 11;
        f = $fopen(`OUT, "w");
        kind = 0; base = 20; sc = seedd; for (i = 0; i < 16; i = i + 1) sp_data[8*i +: 8] = smp(0, i, $random(sc) & 15, 20); seedd = sc;
        #100 rst = 0;
        for (fr = 0; fr < 40; fr = fr + 1) begin
            kind = fr % 4; base = 20 + (fr * 37) % 200;
            fw = 1 + fr % 5; fh = 1 + (fr / 5) % 3; fq = (fr * 13) % 52;
            @(negedge clk); while (!frm_ready) @(negedge clk);
            frm_valid = 1; @(negedge clk); frm_valid = 0;
            @(negedge clk); while (!frm_ready) @(negedge clk);
        end
        repeat (400) @(negedge clk);
        $fclose(f); $finish;
    end
endmodule
