#!/usr/bin/env bash
# tx-D feasibility test: synth + P&R + fasm2frames of tbio_top. Usage: run.sh <USE_PLL 0|1> <outdir>
set -uo pipefail
export PATH="/home/user/projects/fpga-video-mirror/pynq/opt/venv/bin:/home/user/projects/fpga-video-mirror/pynq/opt/bin:$PATH"
export NEXTPNR_XILINX_DIR="/home/user/projects/fpga-video-mirror/pynq/opt"
export NEXTPNR_XILINX_PYTHON_DIR="/home/user/projects/fpga-video-mirror/pynq/opt/lib/python"
export PRJXRAY_DB_DIR="/home/user/projects/fpga-video-mirror/pynq/opt/share/nextpnr/prjxray-db"
W=/home/user/projects/fpga-video-mirror/.claude/worktrees/agent-a4363967c541bcdb3
T=$W/build/tbio
O=$T/$2
mkdir -p "$O"
cd "$O"
yosys -q -l synth.log -p "read_verilog -sv $T/tbio_top.v $W/rtl/hdmi/xil/xil_oserdes10.v; \
	chparam -set USE_PLL $1 -set X1_BUFG ${X1_BUFG:-0} tbio_top; synth_xilinx -flatten -abc9 -arch xc7 -top tbio_top; stat; write_json top.json" || exit 1
nextpnr-xilinx --chipdb ${DB:-$W/build/chipdb/chipdb-xc7z020clg400-1.bin} --xdc $T/tbio.xdc --json top.json \
	--fasm top.fasm --freq 100 --seed 1 > pnr.log 2>&1
echo "nextpnr exit $?"
tail -5 pnr.log
[ -s top.fasm ] || exit 1
fasm2frames --part xc7z020clg400-1 --db-root "$PRJXRAY_DB_DIR/zynq7" top.fasm top.frames && echo "fasm2frames ok"
xc7frames2bit --part_file "$PRJXRAY_DB_DIR/zynq7/xc7z020clg400-1/part.yaml" --part_name xc7z020clg400-1 \
	--frm_file top.frames --output_file tbio.bit && echo "bit ok"
