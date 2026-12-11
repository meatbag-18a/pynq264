// S1 standalone cycles/MB (sim/h264/tools/r3b/s1_cyc.sh): source always valid, record always taken, S2 "done" right away
`timescale 1ps / 1ps
module s1_cyc_tb;
    reg clk = 0, rst = 1;
    always #5 clk = ~clk;
    reg frm_valid = 0; wire frm_ready;
    wire sp_ready; reg [127:0] sp_data;
    wire cxr_en; wire [8:0] cxr_addr; reg [63:0] cxr_data, cx1;
    wire mb_valid; wire [6:0] mb_x, mb_y; wire mb_i16; wire [31:0] modes; wire [1:0] m16, mc; wire [5:0] qp;
    reg  done_p = 0;
    s1_intra u (.clk(clk), .rst(rst), .frm_valid(frm_valid), .frm_ready(frm_ready), .frm_mbw(7'd20), .frm_mbh(7'd4),
        .frm_qp(6'd28), .sp_valid(1'b1), .sp_ready(sp_ready), .sp_data(sp_data), .cxr_en(cxr_en), .cxr_addr(cxr_addr),
        .cxr_data(cxr_data), .s2_mbdone(done_p), .mb_valid(mb_valid), .mb_ready(1'b1), .mb_x(mb_x), .mb_y(mb_y),
        .mb_i16(mb_i16), .mb_i4modes(modes), .mb_i16mode(m16), .mb_cmode(mc), .mb_qp(qp), .mb_cost4(), .mb_cost16(), .mb_inter(1'b0));
    integer n = 0, t0 = 0, cyc = 0, t8 = 0;
    always @(posedge clk) begin
        cyc <= cyc + 1;
        sp_data <= {$random, $random, $random, $random};
        cx1 <= {$random, $random}; cxr_data <= cx1;
        done_p <= mb_valid;
        if (mb_valid) begin
            n = n + 1;
            if (n == 8) t8 = cyc;
            if (n == 80) begin
                $display("S1 steady: %0d cycles for 72 MBs = %0.2f cycles/MB", cyc - t8, (cyc - t8) / 72.0);
                $finish;
            end
        end
    end
    initial begin
        #100 rst = 0;
        @(negedge clk) frm_valid = 1;
        @(negedge clk) frm_valid = 0;
        #10000000 $display("timeout"); $finish;
    end
endmodule
