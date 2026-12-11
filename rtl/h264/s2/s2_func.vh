// Shared constant functions of the S2 transform loop (Phase 6b R2).
// `include inside a module body. Tables from the H.264 standard (8.5.9
// normAdjust4x4 = v, Table 8-15 QPc) and the usual encoder MF table.
// Reference model: sim/h264/models/xform.py.

// qP / 6 and qP % 6 for qP 0..51
function [3:0] f_q6;
    input [5:0] qp;
    begin
        if      (qp < 6)  f_q6 = 4'd0;
        else if (qp < 12) f_q6 = 4'd1;
        else if (qp < 18) f_q6 = 4'd2;
        else if (qp < 24) f_q6 = 4'd3;
        else if (qp < 30) f_q6 = 4'd4;
        else if (qp < 36) f_q6 = 4'd5;
        else if (qp < 42) f_q6 = 4'd6;
`ifdef S2_BROKEN_QP48
        // deliberately broken (bench self-test): no qP/6 = 8 case (HH-7)
        else              f_q6 = 4'd7;
`else
        else if (qp < 48) f_q6 = 4'd7;
        else              f_q6 = 4'd8;
`endif
    end
endfunction

function [2:0] f_m6;
    input [5:0] qp;
    reg [3:0] q;
    reg [5:0] r;
    begin
        q = (qp < 6) ? 4'd0 : (qp < 12) ? 4'd1 : (qp < 18) ? 4'd2 : (qp < 24) ? 4'd3 :
            (qp < 30) ? 4'd4 : (qp < 36) ? 4'd5 : (qp < 42) ? 4'd6 : (qp < 48) ? 4'd7 : 4'd8;
        r = qp - 6 * q;
        f_m6 = r[2:0];
    end
endfunction

// Table 8-15, chroma_qp_index_offset = 0
function [5:0] f_qpc;
    input [5:0] qp;
    begin
        case (qp)
            6'd30: f_qpc = 6'd29;  6'd31: f_qpc = 6'd30;  6'd32: f_qpc = 6'd31;
            6'd33: f_qpc = 6'd32;  6'd34: f_qpc = 6'd32;  6'd35: f_qpc = 6'd33;
            6'd36: f_qpc = 6'd34;  6'd37: f_qpc = 6'd34;  6'd38: f_qpc = 6'd35;
            6'd39: f_qpc = 6'd35;  6'd40: f_qpc = 6'd36;  6'd41: f_qpc = 6'd36;
            6'd42: f_qpc = 6'd37;  6'd43: f_qpc = 6'd37;  6'd44: f_qpc = 6'd37;
            6'd45: f_qpc = 6'd38;  6'd46: f_qpc = 6'd38;  6'd47: f_qpc = 6'd38;
            6'd48: f_qpc = 6'd39;  6'd49: f_qpc = 6'd39;  6'd50: f_qpc = 6'd39;
            6'd51: f_qpc = 6'd39;
            default: f_qpc = qp;
        endcase
    end
endfunction

// position class of coefficient (row y, column x): 0 both even, 1 both odd, 2 else
function [1:0] f_cls;
    input [1:0] y;
    input [1:0] x;
    begin
        f_cls = (!y[0] && !x[0]) ? 2'd0 : (y[0] && x[0]) ? 2'd1 : 2'd2;
    end
endfunction

// quantisation multiplier MF(qP%6, class)
function [13:0] f_mf;
    input [2:0] m;
    input [1:0] c;
    begin
        case ({m, c})
            {3'd0, 2'd0}: f_mf = 14'd13107; {3'd0, 2'd1}: f_mf = 14'd5243; {3'd0, 2'd2}: f_mf = 14'd8066;
            {3'd1, 2'd0}: f_mf = 14'd11916; {3'd1, 2'd1}: f_mf = 14'd4660; {3'd1, 2'd2}: f_mf = 14'd7490;
            {3'd2, 2'd0}: f_mf = 14'd10082; {3'd2, 2'd1}: f_mf = 14'd4194; {3'd2, 2'd2}: f_mf = 14'd6554;
            {3'd3, 2'd0}: f_mf = 14'd9362;  {3'd3, 2'd1}: f_mf = 14'd3647; {3'd3, 2'd2}: f_mf = 14'd5825;
            {3'd4, 2'd0}: f_mf = 14'd8192;  {3'd4, 2'd1}: f_mf = 14'd3355; {3'd4, 2'd2}: f_mf = 14'd5243;
            {3'd5, 2'd0}: f_mf = 14'd7282;  {3'd5, 2'd1}: f_mf = 14'd2893; {3'd5, 2'd2}: f_mf = 14'd4559;
            default:      f_mf = 14'd0;
        endcase
    end
endfunction

// normAdjust4x4 v(qP%6, class); LevelScale4x4 = 16 v (flat)
function [4:0] f_v;
    input [2:0] m;
    input [1:0] c;
    begin
        case ({m, c})
            {3'd0, 2'd0}: f_v = 5'd10; {3'd0, 2'd1}: f_v = 5'd16; {3'd0, 2'd2}: f_v = 5'd13;
            {3'd1, 2'd0}: f_v = 5'd11; {3'd1, 2'd1}: f_v = 5'd18; {3'd1, 2'd2}: f_v = 5'd14;
            {3'd2, 2'd0}: f_v = 5'd13; {3'd2, 2'd1}: f_v = 5'd20; {3'd2, 2'd2}: f_v = 5'd16;
            {3'd3, 2'd0}: f_v = 5'd14; {3'd3, 2'd1}: f_v = 5'd23; {3'd3, 2'd2}: f_v = 5'd18;
            {3'd4, 2'd0}: f_v = 5'd16; {3'd4, 2'd1}: f_v = 5'd25; {3'd4, 2'd2}: f_v = 5'd20;
            {3'd5, 2'd0}: f_v = 5'd18; {3'd5, 2'd1}: f_v = 5'd29; {3'd5, 2'd2}: f_v = 5'd23;
            default:      f_v = 5'd0;
        endcase
    end
endfunction

// intra rounding offset floor(2^(15 + qP/6) / 3); inter = this >> 1
// (= floor(2^qbits / 6)), DC = this << 1 (2f at qbits + 1)
function [23:0] f_rnd3;
    input [3:0] q6;
    begin
        case (q6)
            4'd0: f_rnd3 = 24'd10922;   4'd1: f_rnd3 = 24'd21845;   4'd2: f_rnd3 = 24'd43690;
            4'd3: f_rnd3 = 24'd87381;   4'd4: f_rnd3 = 24'd174762;  4'd5: f_rnd3 = 24'd349525;
            4'd6: f_rnd3 = 24'd699050;  4'd7: f_rnd3 = 24'd1398101; default: f_rnd3 = 24'd2796202;
        endcase
    end
endfunction

// quant/dequant port row modes
localparam [2:0] M_AC = 3'd0,   // 4x4 block row: quantise, dequantise -> block store
                 M_LQ = 3'd1,   // luma DC row (Hadamard output): quantise only
                 M_LD = 3'd2,   // luma DC row (inverse Hadamard): dequantise only (8.5.10)
                 M_CQ = 3'd3,   // chroma DC (4 values): quantise only
                 M_CD = 3'd4;   // chroma DC (inverse 2x2): dequantise only (8.5.11)

// port row tag: {mode[2:0], blk[4:0], row[1:0], m6[2:0], q6[3:0], inter, dcsep, gen}
localparam TAGW = 3 + 5 + 2 + 3 + 4 + 1 + 1 + 1;
