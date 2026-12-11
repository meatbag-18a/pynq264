// Shared TMDS/TERC4 functions (HDMI 1.4 §5.4, DVI 1.0 §3.2). `include
// inside a module body.

// Stage 1 of the 8b/10b video encoder: transition minimisation.
// Bit 8 is 1 when XOR was used, 0 for XNOR.
function [8:0] tmds_qm;
	input [7:0] d;
	integer i;
	reg [3:0] n;
	reg x;
	begin
		n = d[0] + d[1] + d[2] + d[3] + d[4] + d[5] + d[6] + d[7];
		x = (n > 4) || (n == 4 && !d[0]);
		tmds_qm[0] = d[0];
		for (i = 1; i < 8; i = i + 1)
			tmds_qm[i] = x ? ~(tmds_qm[i-1] ^ d[i]) : (tmds_qm[i-1] ^ d[i]);
		tmds_qm[8] = ~x;
	end
endfunction

function [3:0] popcount8;
	input [7:0] v;
	begin
		popcount8 = v[0] + v[1] + v[2] + v[3] + v[4] + v[5] + v[6] + v[7];
	end
endfunction

// Control tokens, index {C1, C0}.
function [9:0] tmds_ctrl;
	input [1:0] c;
	case (c)
		2'b00: tmds_ctrl = 10'b1101010100;
		2'b01: tmds_ctrl = 10'b0010101011;
		2'b10: tmds_ctrl = 10'b0101010100;
		default: tmds_ctrl = 10'b1010101011;
	endcase
endfunction

function [9:0] terc4;
	input [3:0] d;
	case (d)
		4'h0: terc4 = 10'b1010011100;
		4'h1: terc4 = 10'b1001100011;
		4'h2: terc4 = 10'b1011100100;
		4'h3: terc4 = 10'b1011100010;
		4'h4: terc4 = 10'b0101110001;
		4'h5: terc4 = 10'b0100011110;
		4'h6: terc4 = 10'b0110001110;
		4'h7: terc4 = 10'b0100111100;
		4'h8: terc4 = 10'b1011001100;
		4'h9: terc4 = 10'b0100111001;
		4'ha: terc4 = 10'b0110011100;
		4'hb: terc4 = 10'b1011000110;
		4'hc: terc4 = 10'b1010001110;
		4'hd: terc4 = 10'b1001110001;
		4'he: terc4 = 10'b0101100011;
		default: terc4 = 10'b1011000011;
	endcase
endfunction

localparam [9:0] GUARD_VID_02 = 10'b1011001100; // video guard band, channels 0 and 2
localparam [9:0] GUARD_VID_1  = 10'b0100110011; // video guard band, channel 1
localparam [9:0] GUARD_DATA   = 10'b0100110011; // data island guard band, channels 1 and 2

// Symbol kinds driven into tmds_encode.mode
localparam [2:0] M_CTRL = 3'd0, M_VIDEO = 3'd1, M_VGUARD = 3'd2, M_ISLAND = 3'd3, M_DGUARD = 3'd4;
