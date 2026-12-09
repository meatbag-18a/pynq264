-- GHDL testbench for the fork's h264topskeleton (HH-4 in docs/vendor-bugs.md):
-- drives it with raw yuv420p frames using the same (HH-2-corrected) feeder
-- as h264enc_tb.vhd and writes one Annex B NAL per frame. The skeleton does
-- not bring out its reconstruction, so only the bitstream is written; it
-- should equal the h264enc_tb / Verilator model stream.
-- Used by sim/hardh264/bugs/repro.sh (HH-4).
library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.STD_LOGIC_ARITH.ALL;
use IEEE.STD_LOGIC_UNSIGNED.ALL;
use std.textio.all;
use work.h264.all;
use work.misc.all;

entity skeleton_tb is
	generic (
		IMGWIDTH  : integer := 352;		-- multiple of 16
		IMGHEIGHT : integer := 288;		-- multiple of 16
		NFRAMES   : integer := 1;
		INITQP    : integer := 28;		-- 0..51
		FEEDDELAY : integer := 0;
		INFILE    : string := "in.yuv";
		OUTFILE   : string := "out.264"
	);
end skeleton_tb;

architecture sim of skeleton_tb is
	type bytefile is file of character;
	type Tvideoframe is array (0 to IMGWIDTH-1, 0 to IMGHEIGHT-1) of character;
	type Tchromaframe is array (0 to IMGWIDTH/2-1, 0 to IMGHEIGHT/2-1) of character;
	shared variable yvideo : Tvideoframe;
	shared variable uvideo : Tchromaframe;
	shared variable vvideo : Tchromaframe;
	signal CLK : std_logic := '0';
	signal CLK2 : std_logic;
	signal cyc2 : integer := 0;
	signal frame_start : integer := 0;
	signal sim_done : boolean := false;
	signal top_NEWSLICE : std_logic := '1';
	signal top_NEWLINE : std_logic := '0';
	signal intra4x4_READYI : std_logic := '0';
	signal intra4x4_STROBEI : std_logic := '0';
	signal intra4x4_DATAI : std_logic_vector(31 downto 0) := (others => '0');
	signal intra8x8cc_readyi : std_logic := '0';
	signal intra8x8cc_strobei : std_logic := '0';
	signal intra8x8cc_datai : std_logic_vector(31 downto 0) := (others => '0');
	signal xbuffer_DONE : std_logic := '0';
	signal align_VALID : std_logic := '0';
	signal tobytes_BYTE : std_logic_vector(7 downto 0);
	signal tobytes_STROBE : std_logic := '0';
	signal tobytes_DONE : std_logic := '0';
	signal QP : std_logic_vector(5 downto 0) := CONV_STD_LOGIC_VECTOR(INITQP,6);
begin
	dut : entity work.h264topskeleton
	generic map (IMGWIDTH => IMGWIDTH, IMGHEIGHT => IMGHEIGHT, IWBITS => 9)
	port map (
		CLK => CLK, CLK2 => CLK2,
		NEWSLICE => top_NEWSLICE, NEWLINE => top_NEWLINE, QP => QP,
		xbuffer_DONE => xbuffer_DONE, ALIGN_VALID => align_VALID,
		intra4x4_READYI => intra4x4_READYI, intra4x4_STROBEI => intra4x4_STROBEI,
		intra4x4_DATAI => intra4x4_DATAI,
		intra8x8cc_readyi => intra8x8cc_readyi, intra8x8cc_strobei => intra8x8cc_strobei,
		intra8x8cc_datai => intra8x8cc_datai,
		tobytes_BYTE => tobytes_BYTE, tobytes_STROBE => tobytes_STROBE, tobytes_DONE => tobytes_DONE
	);

process		-- CLK2 at 100 MHz, CLK at 50 MHz (timescale is irrelevant: we count cycles)
begin
	if sim_done then wait; end if;
	CLK2 <= '0';
	wait for 5 ns;
	CLK2 <= '1';
	CLK <= not CLK;
	wait for 5 ns;
end process;

process(CLK2)
begin
	if rising_edge(CLK2) then
		cyc2 <= cyc2 + 1;
	end if;
end process;

process		-- input: read frames, push macroblocks
	file inb : bytefile open read_mode is INFILE;
	variable c : character;
	variable sout : line;
	variable framenum : integer := 0;
	variable x, y, cx, cy, cuv : integer;
	variable crow_open : integer := -1;	-- HH-2: MB row whose chroma may be fed
	variable stall_rows : integer;	-- CLK2s spent waiting for the pipeline to drain at row ends
	variable t0 : integer;
begin
	while framenum < NFRAMES loop
		for yy in 0 to IMGHEIGHT-1 loop
			for xx in 0 to IMGWIDTH-1 loop
				read(inb,c); yvideo(xx,yy) := c;
			end loop;
		end loop;
		for yy in 0 to IMGHEIGHT/2-1 loop
			for xx in 0 to IMGWIDTH/2-1 loop
				read(inb,c); uvideo(xx,yy) := c;
			end loop;
		end loop;
		for yy in 0 to IMGHEIGHT/2-1 loop
			for xx in 0 to IMGWIDTH/2-1 loop
				read(inb,c); vvideo(xx,yy) := c;
			end loop;
		end loop;
		wait until rising_edge(CLK2);
		framenum := framenum+1;
		stall_rows := 0;
		frame_start <= cyc2;
		--
		top_NEWLINE <= '1';
		top_NEWSLICE <= '1';
		x := 0; y := 0; cx := 0; cy := 0; cuv := 0; crow_open := -1;
		wait until rising_edge(CLK2);
		while y < IMGHEIGHT or cy < IMGHEIGHT/2 loop
			if top_NEWLINE='1' then
				cx := 0;
				cy := cy - (cy mod 8);
				cuv := 0;
			end if;
			if intra4x4_READYI='1' and y < IMGHEIGHT then
				for d in 1 to FEEDDELAY loop
					wait until rising_edge(CLK2);
				end loop;
				intra4x4_STROBEI <= '1';
				top_NEWLINE <= '0';
				crow_open := y/16;	-- HH-2: chroma of this MB row may now be fed
				top_NEWSLICE <= '0';
				for j in 0 to 1 loop
					for i in 0 to 3 loop
						intra4x4_DATAI <=
							CONV_STD_LOGIC_VECTOR(character'POS(yvideo(x+3,y)),8) &
							CONV_STD_LOGIC_VECTOR(character'POS(yvideo(x+2,y)),8) &
							CONV_STD_LOGIC_VECTOR(character'POS(yvideo(x+1,y)),8) &
							CONV_STD_LOGIC_VECTOR(character'POS(yvideo(x,y)),8);
						wait until rising_edge(CLK2);
						x := x+4;
					end loop;
					x := x-16;
					y := y+1;
				end loop;
				intra4x4_STROBEI <= '0';
				if y mod 16 = 0 then
					x := x+16;
					y := y-16;
					if x=IMGWIDTH then
						x := 0;
						y := y+16;
						t0 := cyc2;
						if xbuffer_DONE='0' then wait until xbuffer_DONE='1'; end if;
						stall_rows := stall_rows + (cyc2 - t0);
						top_NEWLINE <= '1';
					end if;
				end if;
			end if;
			-- HH-2: never feed chroma of a row before its NEWLINE (intra8x8cc
			-- requires NEWLINE before the row's first STROBEI; upstream h264topsim
			-- ran ahead into the next row, which NEWLINE then aborted)
			if intra8x8cc_READYI='1' and cy<IMGHEIGHT/2 and cy/8 <= crow_open and top_NEWLINE='0' then
				for d in 1 to FEEDDELAY loop
					wait until rising_edge(CLK2);
				end loop;
				intra8x8cc_STROBEI <= '1';
				for j in 0 to 3 loop
					for i in 0 to 1 loop
						if cuv=0 then
							intra8x8cc_DATAI <=
								CONV_STD_LOGIC_VECTOR(character'POS(uvideo(cx+i*4+3,cy)),8) &
								CONV_STD_LOGIC_VECTOR(character'POS(uvideo(cx+i*4+2,cy)),8) &
								CONV_STD_LOGIC_VECTOR(character'POS(uvideo(cx+i*4+1,cy)),8) &
								CONV_STD_LOGIC_VECTOR(character'POS(uvideo(cx+i*4,cy)),8);
						else
							intra8x8cc_DATAI <=
								CONV_STD_LOGIC_VECTOR(character'POS(vvideo(cx+i*4+3,cy)),8) &
								CONV_STD_LOGIC_VECTOR(character'POS(vvideo(cx+i*4+2,cy)),8) &
								CONV_STD_LOGIC_VECTOR(character'POS(vvideo(cx+i*4+1,cy)),8) &
								CONV_STD_LOGIC_VECTOR(character'POS(vvideo(cx+i*4,cy)),8);
						end if;
						wait until rising_edge(CLK2);
					end loop;
					cy := cy+1;
				end loop;
				intra8x8cc_STROBEI <= '0';
				if cy mod 8 = 0 then
					if cuv=0 then
						cy := cy-8;
						cuv := 1;
					else
						cuv := 0;
						cy := cy-8;
						cx := cx+8;
						if cx=IMGWIDTH/2 then
							cx := 0;
							cy := cy+8;
						end if;
					end if;
				end if;
			end if;
			wait until rising_edge(CLK2);
		end loop;
		t0 := cyc2;
		if xbuffer_DONE='0' then
			wait until xbuffer_DONE='1';
		end if;
		for w in 1 to 32 loop
			wait until rising_edge(CLK);
		end loop;
		wait until rising_edge(CLK);
		align_VALID <= '1';		-- force ALIGN through (slower CLK rate)
		wait until rising_edge(CLK);
		align_VALID <= '0';
		wait until rising_edge(CLK);
		if tobytes_DONE='0' then
			wait until tobytes_DONE='1';
		end if;
		write(sout, string'("STALL frame="));  write(sout, framenum-1);
		write(sout, string'(" rowdrain_clk2="));  write(sout, stall_rows);
		write(sout, string'(" taildrain_clk2="));  write(sout, cyc2 - t0);
		writeline(output, sout);
		wait until rising_edge(CLK);
		wait until rising_edge(CLK);
	end loop;
	-- let the recon/output processes see the last DONE
	for w in 1 to 8 loop
		wait until rising_edge(CLK);
	end loop;
	write(sout, string'("DONE frames="));  write(sout, framenum);
	writeline(output, sout);
	sim_done <= true;
	wait;
end process;

process		-- bitstream: one Annex B NAL per frame
	file outb : bytefile open write_mode is OUTFILE;
	variable count : integer := 0;
	variable framenum : integer := 0;
	variable startcode : boolean := true;
	variable sout : line;
begin
	loop
		if tobytes_STROBE='1' then
			if startcode then
				write(outb, character'VAL(0)); write(outb, character'VAL(0));
				write(outb, character'VAL(0)); write(outb, character'VAL(1));
				startcode := false;
			end if;
			write(outb, character'VAL(CONV_INTEGER(tobytes_BYTE)));
			count := count + 1;
		end if;
		if tobytes_DONE='1' then
			write(sout, string'("FRAME n="));  write(sout, framenum);
			write(sout, string'(" bytes="));  write(sout, count);
			write(sout, string'(" clk2="));  write(sout, cyc2 - frame_start);
			write(sout, string'(" qp="));  write(sout, conv_integer(QP));
			writeline(output, sout);
			count := 0;
			framenum := framenum + 1;
			startcode := true;
		end if;
		wait until rising_edge(CLK);
	end loop;
end process;

end sim;
