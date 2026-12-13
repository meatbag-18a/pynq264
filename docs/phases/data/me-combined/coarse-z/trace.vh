`ifdef ME_TRACE
    // per-MB timing trace (attribution of the 1080p P-frame cycles; not part of the design)
    reg [31:0] tr_c = 0, tr_go = 0, tr_me = 0, tr_med = 0, tr_dg = 0, tr_dv = 0, tr_mg = 0, tr_md = 0, tr_sd = 0, tr_out = 0;
    always @(posedge clk) begin
        tr_c <= tr_c + 1;
        if (st == S_IDLE && mb_go) tr_go <= tr_c;
        if (me_go) tr_me <= tr_c;
        if (st == S_ME && me_done) tr_med <= tr_c;
        if (dec_go) tr_dg <= tr_c;
        if (st == S_DEC && dv) tr_dv <= tr_c;
        if (mc_go) tr_mg <= tr_c;
        if (st == S_MC && mc_done) tr_md <= tr_c;
        if (s1_done) tr_sd <= tr_c;
        if (st == S_OUT && out_x) begin
            $display("MET %0d %0d %0d gap=%0d go=%0d pred=%0d me=%0d icw=%0d dec=%0d mcw=%0d mc=%0d outw=%0d i=%0d s=%0d mv=%0d,%0d ne=%0d",
                     fp, cx, cy, tr_go - tr_out, tr_c - tr_go, tr_me - tr_go, tr_med - tr_me, tr_dg - tr_med,
                     tr_dv - tr_dg, tr_mg - tr_dv, tr_md - tr_mg, tr_c - tr_sd, d_inter, d_skip,
                     $signed(d_mvx), $signed(d_mvy), u_me.n_evals);
            tr_out <= tr_c;
        end
    end
`endif
