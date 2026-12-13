#!/usr/bin/env bash
# Per-block yosys synthesis of the video front end (synth_xilinx -flatten -abc9, as
# rtl/top/blk_syn.sh) for cell counts and the longest combinational path in cells (ltp after
# removing the flip-flops, RAMs and DSPs; LUTs, CARRY4s and MUXFs count one each): no nextpnr.
#   rtl/fe/syn.sh                 # every block and fe_video
#   rtl/fe/syn.sh fe_csc fe_ds    # some
# Output: build/fe/syn/TOP.{stat,log,ltp}; prints LUT / FF / LUT-RAM / CARRY4 / RAMB / DSP / ltp.
# Run under the heavy-job lock: flock build/todo_heavy.lock rtl/fe/syn.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
R=$PWD
O=$R/build/fe/syn
mkdir -p "$O"
F="$R/rtl/fe/fe_video.v $R/rtl/fe/fe_frame.v $R/rtl/fe/fe_csc.v $R/rtl/fe/fe_ds.v $R/rtl/fe/fe_pack.v
   $R/rtl/fe/fe_afifo.v $R/rtl/fe/fe_inwr.v $R/rtl/hdmi/sync_bits.v $R/rtl/hdmi/pts_sync.v"
# clock-domain wrappers for the depth across block boundaries: the pixel domain's only
# combinational path between blocks is fe_pack <-> the FIFO write sides, FCLK0's is the
# FIFO read sides <-> fe_inwr (everything else is registered at the block outputs)
cat >"$O/wrap.v" <<'EOT'
module fe_dom_px (input wire clk, rclk, rst, input wire [63:0] hdr, input wire y_v, input wire [7:0] y,
	input wire y_sof, y_eol, y_lastrow, c_v, input wire [7:0] c_cb, c_cr, input wire c_eol, c_lastrow, i_abort,
	input wire lp, cp, output wire [66:0] ld, cd, output wire lv, cv, ovf);
	wire l_push, c_push, l_full, c_full;
	wire [66:0] l_din, c_din;
	fe_pack pack (.clk(clk), .rst(rst), .hdr(hdr), .y_v(y_v), .y(y), .y_sof(y_sof), .y_eol(y_eol),
		.y_lastrow(y_lastrow), .c_v(c_v), .c_cb(c_cb), .c_cr(c_cr), .c_eol(c_eol), .c_lastrow(c_lastrow),
		.i_abort(i_abort), .l_push(l_push), .l_din(l_din), .l_full(l_full), .c_push(c_push),
		.c_din(c_din), .c_full(c_full), .ovf(ovf));
	fe_afifo lf (.wclk(clk), .wrst(rst), .push(l_push), .din(l_din), .full(l_full), .rclk(rclk), .pop(lp),
		.dout(ld), .valid(lv), .more(), .rflush());
	fe_afifo cf (.wclk(clk), .wrst(rst), .push(c_push), .din(c_din), .full(c_full), .rclk(rclk), .pop(cp),
		.dout(cd), .valid(cv), .more(), .rflush());
endmodule
module fe_dom_ps (input wire clk, wclk, wrst, lpush, cpush, input wire [66:0] ldin, cdin, output wire lfull, cfull,
	input wire en, input wire [31:0] in_base, output wire [31:0] hp_awaddr, output wire [3:0] hp_awlen,
	output wire hp_awvalid, input wire hp_awready, output wire [63:0] hp_wdata, output wire hp_wlast, hp_wvalid,
	input wire hp_wready, input wire [1:0] hp_bresp, input wire hp_bvalid, rel_valid, input wire [1:0] rel_buf,
	output wire frm_valid, input wire frm_ready, output wire [1:0] frm_buf, output wire [32:0] frm_pts,
	output wire [7:0] frm_mbw, frm_mbh, frm_flags, output wire drop_pulse, err_axi, err_frame);
	wire l_valid, c_valid, l_pop, c_pop, l_more, vflush;
	wire [66:0] l_dout, c_dout;
	fe_afifo lf (.wclk(wclk), .wrst(wrst), .push(lpush), .din(ldin), .full(lfull), .rclk(clk), .pop(l_pop),
		.dout(l_dout), .valid(l_valid), .more(l_more), .rflush(vflush));
	fe_afifo cf (.wclk(wclk), .wrst(wrst), .push(cpush), .din(cdin), .full(cfull), .rclk(clk), .pop(c_pop),
		.dout(c_dout), .valid(c_valid), .more(), .rflush());
	fe_inwr inwr (.clk(clk), .en(en), .vflush(vflush), .in_base(in_base), .l_valid(l_valid), .l_more(l_more),
		.l_dout(l_dout), .l_pop(l_pop), .c_valid(c_valid), .c_dout(c_dout), .c_pop(c_pop),
		.hp_awaddr(hp_awaddr), .hp_awlen(hp_awlen), .hp_awvalid(hp_awvalid), .hp_awready(hp_awready),
		.hp_wdata(hp_wdata), .hp_wstrb(), .hp_wlast(hp_wlast), .hp_wvalid(hp_wvalid), .hp_wready(hp_wready),
		.hp_bresp(hp_bresp), .hp_bvalid(hp_bvalid), .hp_bready(), .rel_valid(rel_valid), .rel_buf(rel_buf),
		.frm_valid(frm_valid), .frm_ready(frm_ready), .frm_buf(frm_buf), .frm_pts(frm_pts), .frm_mbw(frm_mbw),
		.frm_mbh(frm_mbh), .frm_flags(frm_flags), .drop_pulse(drop_pulse), .err_axi(err_axi), .err_frame(err_frame));
endmodule
EOT
F="$F $O/wrap.v"
TOPS=${*:-fe_frame fe_csc fe_ds fe_pack fe_afifo fe_inwr fe_dom_px fe_dom_ps fe_video}
for TOP in $TOPS; do
	cat >"$O/$TOP.ys" <<EOT
read_verilog -lib -specify +/xilinx/cells_sim.v
read_verilog -sv -I$R/rtl/fe $(echo $F)
hierarchy -check -top $TOP
synth_xilinx -flatten -abc9 -arch xc7 -top $TOP
tee -o $O/$TOP.stat stat
delete t:FD* t:RAMB* t:DSP48E1 t:RAM32* t:RAM64* t:SRL*
tee -o $O/$TOP.ltp ltp
EOT
	(cd "$O" && nice -n 19 yosys -q -l "$TOP.log" -s "$TOP.ys") || { tail -5 "$O/$TOP.log"; exit 1; }
	echo "== $TOP"
	awk '$2 ~ /^(LUT[1-6]|FD|RAM|SRL|CARRY4|DSP48E1|MUXF)/ {printf "%s=%s ", $2, $1
		if ($2 ~ /^LUT/) l += $1; if ($2 ~ /^FD/) f += $1
		if ($2 ~ /^RAM32M/) lr += 4 * $1; else if ($2 ~ /^RAM64M/) lr += 4 * $1; else if ($2 ~ /^RAM(32|64)X1/) lr += $1; else if ($2 ~ /^RAM128/) lr += 2 * $1
		if ($2 ~ /^SRL/) lr += $1
		if ($2 == "RAMB36E1") b += 1 * $1; if ($2 == "RAMB18E1") b += 0.5 * $1; if ($2 == "DSP48E1") d += $1; if ($2 == "CARRY4") c += $1}
		END {printf "\nLUT %d  FF %d  LUT-RAM/SRL eq %d  CARRY4 %d  RAMB36 eq %.1f  DSP %d\n", l, f, lr, c, b, d}' "$O/$TOP.stat"
	grep -h 'Longest topological path' "$O/$TOP.ltp" || true
done
