-- File-driven simulation top level for the vendored hardh264 encoder.
--
-- Adapted from vendor/hardh264/tests/h264topsim.vhd (Copyright (c) 2008
-- Zexia Access Ltd, BSD-style licence, see vendor/hardh264/LICENSE.html):
-- the component instantiation and glue are the same; the changes are
--   * image size, frame count, QP and file names are generics;
--   * multiple frames are read from one raw yuv420p file (already padded to
--     a multiple of 16 in both directions);
--   * each slice NAL is written as Annex B (start code first), with no
--     SPS/PPS: the driver script (sim/hardh264/run.py) writes those;
--   * the reconstruction of every frame is appended to RECFILE;
--   * per-frame CLK2 cycle counts are reported, for throughput;
--   * the debug dumps are gone, and textio literals are typed (GHDL
--     rejects the ambiguous write(l, "...") calls in the original).
-- All frames are coded as IDR I slices: hardh264 has no inter prediction.

library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.STD_LOGIC_ARITH.ALL;
use IEEE.STD_LOGIC_UNSIGNED.ALL;
use std.textio.all;
use work.h264.all;
use work.misc.all;

entity h264enc_tb is
	generic (
		IMGWIDTH  : integer := 352;		-- multiple of 16
		IMGHEIGHT : integer := 288;		-- multiple of 16
		NFRAMES   : integer := 1;
		INITQP    : integer := 28;		-- 0..51
		FEEDDELAY : integer := 1;		-- idle CLK2s before each input burst (upstream: 1)
		INFILE    : string := "in.yuv";
		OUTFILE   : string := "out.264";
		RECFILE   : string := "rec.yuv"
	);
end h264enc_tb;

architecture sim of h264enc_tb is
	constant IWBITS : integer := 9;		-- bits for the macroblock-x counter (512 MBs max)
	--
	type bytefile is file of character;
	type Tvideoframe is array (0 to IMGWIDTH-1, 0 to IMGHEIGHT-1) of character;
	type Tchromaframe is array (0 to IMGWIDTH/2-1, 0 to IMGHEIGHT/2-1) of character;
	--
	shared variable yvideo : Tvideoframe;
	shared variable uvideo : Tchromaframe;
	shared variable vvideo : Tchromaframe;
	--
	signal CLK : std_logic := '0';
	signal CLK2 : std_logic;
	signal cyc2 : integer := 0;			-- free-running CLK2 counter
	signal frame_start : integer := 0;	-- cyc2 when the current frame's first MB went in
	signal sim_done : boolean := false;
	--
	signal top_NEWSLICE : std_logic := '1';
	signal top_NEWLINE : std_logic := '0';
	signal intra4x4_READYI : std_logic := '0';
	signal intra4x4_STROBEI : std_logic := '0';
	signal intra4x4_DATAI : std_logic_vector(31 downto 0) := (others => '0');
	signal intra4x4_TOPI : std_logic_vector(31 downto 0) := (others => '0');
	signal intra4x4_TOPMI : std_logic_vector(3 downto 0) := (others => '0');
	signal intra4x4_STROBEO : std_logic := '0';
	signal intra4x4_READYO : std_logic := '0';
	signal intra4x4_DATAO : std_logic_vector(35 downto 0) := (others => '0');
	signal intra4x4_BASEO : std_logic_vector(31 downto 0) := (others => '0');
	signal intra4x4_MSTROBEO : std_logic := '0';
	signal intra4x4_MODEO : std_logic_vector(3 downto 0) := (others => '0');
	signal intra4x4_PMODEO : std_logic := '0';
	signal intra4x4_RMODEO : std_logic_vector(2 downto 0) := (others => '0');
	signal intra4x4_XXO : std_logic_vector(1 downto 0) := (others => '0');
	signal intra4x4_XXINC : std_logic := '0';
	signal intra4x4_CHREADY : std_logic := '0';
	--
	signal intra8x8cc_readyi : std_logic := '0';
	signal intra8x8cc_strobei : std_logic := '0';
	signal intra8x8cc_datai : std_logic_vector(31 downto 0) := (others => '0');
	signal intra8x8cc_TOPI : std_logic_vector(31 downto 0) := (others => '0');
	signal intra8x8cc_STROBEO : std_logic := '0';
	signal intra8x8cc_DATAO : std_logic_vector(35 downto 0) := (others => '0');
	signal intra8x8cc_BASEO : std_logic_vector(31 downto 0) := (others => '0');
	signal intra8x8cc_dcstrobeo : std_logic := '0';
	signal intra8x8cc_dcdatao : std_logic_vector(15 downto 0) := (others => '0');
	signal intra8x8cc_CMODEO : std_logic_vector(1 downto 0) := (others => '0');
	signal intra8x8cc_XXO : std_logic_vector(1 downto 0) := (others => '0');
	signal intra8x8cc_XXC : std_logic := '0';
	signal intra8x8cc_XXINC : std_logic := '0';
	--
	signal header_VE : std_logic_vector(19 downto 0) := (others=>'0');
	signal header_VL : std_logic_vector(4 downto 0) := (others=>'0');
	signal header_VALID : std_logic := '0';
	--
	signal coretransform_READY : std_logic := '0';
	signal coretransform_ENABLE : std_logic := '0';
	signal coretransform_XXIN : std_logic_vector(35 downto 0) := (others => '0');
	signal coretransform_valid : std_logic := '0';
	signal coretransform_ynout : std_logic_vector(13 downto 0);
	--
	signal dctransform_VALID : std_logic := '0';
	signal dctransform_yyout : std_logic_vector(15 downto 0);
	signal dctransform_readyo : std_logic := '0';
	signal dctransform_reset : std_logic;
	--
	signal quantise_ENABLE : std_logic := '0';
	signal quantise_YNIN : std_logic_vector(15 downto 0);
	signal quantise_valid : std_logic := '0';
	signal quantise_zout : std_logic_vector(11 downto 0);
	signal quantise_dcco : std_logic := '0';
	signal quantise_chroma : std_logic := '0';
	signal quantise_chromao : std_logic := '0';
	-- HH-3 chroma tags of coretransform blocks (as rtl/h264/h264_intra_core.v)
	signal ct_in_cnt : std_logic_vector(1 downto 0) := "00";
	signal ct_out_cnt : std_logic_vector(3 downto 0) := x"0";
	signal ct_tag : std_logic_vector(3 downto 0) := x"0";
	signal ct_wp, ct_rp : std_logic_vector(2 downto 0) := "000";
	--
	signal dequantise_enable : std_logic := '0';
	signal dequantise_zin : std_logic_vector(15 downto 0);
	signal dequantise_last : std_logic := '0';
	signal dequantise_valid : std_logic := '0';
	signal dequantise_wout : std_logic_vector(15 downto 0);
	--
	signal invdctransform_enable : std_logic := '0';
	signal invdctransform_zin : std_logic_vector(15 downto 0);
	signal invdctransform_valid : std_logic := '0';
	signal invdctransform_yyout : std_logic_vector(15 downto 0);
	signal invdctransform_ready : std_logic := '0';
	--
	signal invtransform_valid : std_logic := '0';
	signal invtransform_xout : std_logic_vector(39 downto 0);
	--
	signal recon_BSTROBEI : std_logic := '0';
	signal recon_basei : std_logic_vector(31 downto 0) := (others => '0');
	signal recon_FBSTROBE : std_logic := '0';
	signal recon_FBCSTROBE : std_logic := '0';
	signal recon_FEEDB : std_logic_vector(31 downto 0) := (others => '0');
	--
	signal xbuffer_NLOAD : std_logic := '0';
	signal xbuffer_NX : std_logic_vector(2 downto 0);
	signal xbuffer_NY : std_logic_vector(2 downto 0);
	signal xbuffer_NV : std_logic_vector(1 downto 0);
	signal xbuffer_NXINC : std_logic := '0';
	signal xbuffer_READYI : std_logic := '0';
	signal xbuffer_CCIN : std_logic := '0';
	signal xbuffer_DONE : std_logic := '0';
	--
	signal cavlc_ENABLE : std_logic := '0';
	signal cavlc_READY : std_logic;
	signal cavlc_VIN : std_logic_vector(11 downto 0) := x"000";
	signal cavlc_NIN : std_logic_vector(4 downto 0) := b"00000";
	signal cavlc_VE : std_logic_vector(24 downto 0) := (others=>'0');
	signal cavlc_VL : std_logic_vector(4 downto 0) := (others=>'0');
	signal cavlc_VALID : std_logic := '0';
	signal cavlc_XSTATE : std_logic_vector(2 downto 0) := (others=>'0');
	signal cavlc_NOUT : std_logic_vector(4 downto 0);
	--
	signal tobytes_READY : std_logic;
	signal tobytes_VE : std_logic_vector(24 downto 0) := (others=>'0');
	signal tobytes_VL : std_logic_vector(4 downto 0) := (others=>'0');
	signal tobytes_VALID : std_logic := '0';
	signal tobytes_BYTE: std_logic_vector(7 downto 0) := (others=>'0');
	signal tobytes_STROBE : std_logic := '0';
	signal tobytes_DONE : std_logic := '0';
	--
	signal align_VALID : std_logic := '0';
	signal QP : std_logic_vector(5 downto 0) := CONV_STD_LOGIC_VECTOR(INITQP,6);
	--
	signal ninx : std_logic_vector(7 downto 0) := x"00";
	signal ninl : std_logic_vector(4 downto 0) := b"00000";
	signal nint : std_logic_vector(4 downto 0) := b"00000";
	signal ninsum : std_logic_vector(5 downto 0) := b"000000";
	type Tnin is array (natural range <>) of std_logic_vector(4 downto 0);
	signal ninleft : Tnin(7 downto 0) := (others=>(others=>'0'));
	signal nintop : Tnin(2047 downto 0) := (others=>(others=>'0'));	-- macroblocks*8
	--
	type Tfullrow is array (0 to IMGWIDTH-1) of std_logic_vector(31 downto 0);
	type Tfullrowm is array (0 to IMGWIDTH-1) of std_logic_vector(3 downto 0);
	signal toppix : Tfullrow := (others=>(others=>'0'));	-- units of 4 pixels  (oversized as upstream: the index runs past the row end before NEWLINE)
	signal toppixcc : Tfullrow := (others=>(others=>'0'));
	signal topmode : Tfullrowm := (others=>x"0");
	signal mbx : std_logic_vector(IWBITS-1 downto 0) := (others=>'0');
	signal mbxcc : std_logic_vector(IWBITS-1 downto 0) := (others=>'0');
begin
	assert IMGWIDTH mod 16 = 0 and IMGHEIGHT mod 16 = 0
		report "IMGWIDTH/IMGHEIGHT must be multiples of 16" severity failure;
	assert IMGWIDTH/16 <= 2**(IWBITS-2) and IMGWIDTH/16*8 <= 2048
		report "image too wide for the top-row buffers" severity failure;

	intra4x4 : h264intra4x4
	port map (
		CLK => clk2,
		NEWSLICE => top_NEWSLICE,
		NEWLINE => top_NEWLINE,
		STROBEI => intra4x4_strobei,
		DATAI => intra4x4_datai,
		READYI => intra4x4_readyi,
		TOPI => intra4x4_topi,
		TOPMI => intra4x4_topmi,
		XXO => intra4x4_xxo,
		XXINC => intra4x4_xxinc,
		FEEDBI => recon_FEEDB(31 downto 24),
		FBSTROBE => recon_FBSTROBE,
		STROBEO => intra4x4_strobeo,
		DATAO => intra4x4_datao,
		BASEO => intra4x4_baseo,
		READYO => intra4x4_readyo,
		MSTROBEO => intra4x4_mstrobeo,
		MODEO => intra4x4_MODEO,
		PMODEO => intra4x4_PMODEO,
		RMODEO => intra4x4_RMODEO,
		CHREADY => intra4x4_CHREADY
	);
	intra4x4_readyo <= coretransform_ready and xbuffer_readyi;
	intra4x4_TOPI <= toppix(conv_integer(mbx & intra4x4_XXO));
	intra4x4_TOPMI <= topmode(conv_integer(mbx & intra4x4_XXO));

	intra8x8cc : h264intra8x8cc
	port map (
		CLK2 => clk2,
		NEWSLICE => top_NEWSLICE,
		NEWLINE => top_NEWLINE,
		STROBEI => intra8x8cc_strobei,
		DATAI => intra8x8cc_datai,
		READYI => intra8x8cc_readyi,
		TOPI  => intra8x8cc_topi,
		XXO => intra8x8cc_xxo,
		XXC => intra8x8cc_xxc,
		XXINC => intra8x8cc_xxinc,
		FEEDBI => recon_FEEDB(31 downto 24),
		FBSTROBE => recon_FBCSTROBE,
		STROBEO => intra8x8cc_strobeo,
		DATAO => intra8x8cc_datao,
		BASEO => intra8x8cc_baseo,
		READYO => intra4x4_CHREADY,
		DCSTROBEO => intra8x8cc_dcstrobeo,
		DCDATAO => intra8x8cc_dcdatao,
		CMODEO => intra8x8cc_cmodeo
	);
	intra8x8cc_TOPI <= toppixcc(conv_integer(mbxcc & intra8x8cc_XXO));

	header : h264header
	port map (
		CLK => clk,
		NEWSLICE => top_NEWSLICE,
		SINTRA => '1',
		MINTRA => '1',
		LSTROBE => intra4x4_strobeo,
		CSTROBE => intra4x4_strobeo,
		QP => qp,
		PMODE => intra4x4_PMODEO,
		RMODE => intra4x4_RMODEO,
		CMODE => intra8x8cc_cmodeo,
		PTYPE => b"00",
		PSUBTYPE => b"00",
		MVDX => x"000",
		MVDY => x"000",
		VE => header_ve,
		VL => header_vl,
		VALID => header_valid
	);

	coretransform : h264coretransform
	port map (
		CLK => clk2,
		READY => coretransform_ready,
		ENABLE => coretransform_enable,
		XXIN => coretransform_xxin,
		VALID => coretransform_valid,
		YNOUT => coretransform_ynout
	);
	coretransform_enable <= intra4x4_strobeo or intra8x8cc_strobeo;
	coretransform_xxin <= intra4x4_datao when intra4x4_strobeo='1' else intra8x8cc_datao;
	recon_bstrobei <= intra4x4_strobeo or intra8x8cc_strobeo;
	recon_basei <= intra4x4_baseo when intra4x4_strobeo='1' else intra8x8cc_baseo;

	dctransform : h264dctransform
	generic map ( TOGETHER => 1 )
	port map (
		CLK2 => clk2,
		RESET => dctransform_reset,
		ENABLE => intra8x8cc_dcstrobeo,
		XXIN => intra8x8cc_dcdatao,
		VALID => dctransform_valid,
		YYOUT => dctransform_yyout,
		READYO => dctransform_readyo
	);
	dctransform_readyo <= intra4x4_CHREADY and not coretransform_valid;
	dctransform_reset <= top_newslice or top_newline;	-- HH-2 hardening, as the Verilog glue

	quantise : h264quantise
	port map (
		CLK => clk2,
		ENABLE => quantise_ENABLE,
		QP => qp,
		DCCI => dctransform_VALID,
		CHROMA => quantise_chroma,
		YNIN => quantise_YNIN,
		ZOUT => quantise_zout,
		DCCO => quantise_dcco,
		CHROMAO => quantise_chromao,
		VALID => quantise_valid
	);
	-- HH-3: tag each coretransform block luma/chroma at its first input row,
	-- use the tag for its 16 output coefficients
	process(clk2)
	begin
		if rising_edge(clk2) then
			if coretransform_enable='1' then
				ct_in_cnt <= ct_in_cnt + 1;
				if ct_in_cnt = "00" then
					ct_tag(conv_integer(ct_wp(1 downto 0))) <= intra8x8cc_strobeo;
					ct_wp <= ct_wp + 1;
				end if;
			end if;
			if coretransform_valid='1' then
				ct_out_cnt <= ct_out_cnt + 1;
				if ct_out_cnt = x"F" then
					ct_rp <= ct_rp + 1;
				end if;
			end if;
		end if;
	end process;
	quantise_chroma <= coretransform_valid and ct_tag(conv_integer(ct_rp(1 downto 0)));
	quantise_YNIN <= sxt(coretransform_ynout,16) when coretransform_valid='1' else dctransform_yyout;
	quantise_ENABLE <= coretransform_valid or dctransform_VALID;

	invdctransform : h264dctransform
	port map (
		CLK2 => clk2,
		RESET => top_newslice,
		ENABLE => invdctransform_enable,
		XXIN => invdctransform_zin,
		VALID => invdctransform_valid,
		YYOUT => invdctransform_yyout,
		READYO => invdctransform_ready
	);
	invdctransform_enable <= quantise_valid and quantise_dcco;
	invdctransform_ready <= dequantise_last and xbuffer_CCIN;
	invdctransform_zin <= sxt(quantise_zout,16);

	dequantise : h264dequantise
	generic map ( LASTADVANCE => 2 )
	port map (
		CLK => clk2,
		ENABLE => dequantise_enable,
		QP => qp,
		ZIN => dequantise_zin,
		DCCI => invdctransform_valid,
		CHROMA => quantise_chromao,
		LAST => dequantise_last,
		WOUT => dequantise_wout,
		VALID => dequantise_valid
	);
	dequantise_enable <= quantise_valid and not quantise_dcco;
	dequantise_zin <= sxt(quantise_zout,16) when invdctransform_valid='0' else invdctransform_yyout;

	invtransform : h264invtransform
	port map (
		CLK => clk2,
		ENABLE => dequantise_valid,
		WIN => dequantise_wout,
		VALID => invtransform_valid,
		XOUT => invtransform_xout
	);

	recon : h264recon
	port map (
		CLK2 => clk2,
		NEWSLICE => top_NEWSLICE,
		STROBEI => invtransform_valid,
		DATAI => invtransform_xout,
		BSTROBEI => recon_bstrobei,
		BCHROMAI => intra8x8cc_strobeo,
		BASEI => recon_basei,
		STROBEO => recon_FBSTROBE,
		CSTROBEO => recon_FBCSTROBE,
		DATAO => recon_FEEDB
	);

	xbuffer : h264buffer
	port map (
		CLK => clk2,
		NEWSLICE => top_NEWSLICE,
		NEWLINE => top_NEWLINE,
		VALIDI => quantise_valid,
		ZIN => quantise_zout,
		READYI => xbuffer_READYI,
		CCIN => xbuffer_CCIN,
		DONE => xbuffer_DONE,
		VOUT => cavlc_vin,
		VALIDO => cavlc_enable,
		NLOAD => xbuffer_NLOAD,
		NX => xbuffer_NX,
		NY => xbuffer_NY,
		NV => xbuffer_NV,
		NXINC => xbuffer_NXINC,
		READYO => cavlc_ready,
		TREADYO => tobytes_ready,
		HVALID => header_valid
	);

	cavlc : h264cavlc
	port map (
		CLK => clk,
		CLK2 => clk2,
		ENABLE => cavlc_enable,
		READY => cavlc_ready,
		VIN => cavlc_vin,
		NIN => cavlc_nin,
		SIN => '0',
		VE => cavlc_ve,
		VL => cavlc_vl,
		VALID => cavlc_valid,
		XSTATE => cavlc_xstate,
		NOUT => cavlc_nout
	);

	tobytes: h264tobytes
	port map (
		CLK => clk,
		VALID => tobytes_valid,
		READY => tobytes_ready,
		VE => tobytes_ve,
		VL => tobytes_vl,
		BYTE => tobytes_byte,
		STROBE => tobytes_strobe,
		DONE => tobytes_DONE
	);
	tobytes_ve <= b"00000"&header_ve when header_valid='1' else
					cavlc_ve when cavlc_valid='1' else
					'0'&x"030080";		-- align+done pattern
	tobytes_vl <= header_vl when header_valid='1' else
					cavlc_vl when cavlc_valid='1' else
					b"01000";			-- 8 bits (1 + 7 for align)
	tobytes_valid <= header_valid or align_VALID or cavlc_valid;

process(CLK2)	-- nout/nin processing for CAVLC
begin
	if rising_edge(CLK2) then
		if xbuffer_NLOAD='1' then
			ninleft(conv_integer(xbuffer_NY)) <= cavlc_NOUT;
			nintop(conv_integer(ninx&xbuffer_NX)) <= cavlc_NOUT;
		else
			ninl <= ninleft(conv_integer(xbuffer_NY));
			nint <= nintop(conv_integer(ninx&xbuffer_NX));
		end if;
		if top_NEWLINE='1' then
			ninx <= (others => '0');
		elsif xbuffer_NXINC='1' then
			ninx <= ninx+1;
		end if;
	end if;
end process;
	cavlc_NIN <=
		ninl when xbuffer_NV=1 else
		nint when xbuffer_NV=2 else
		ninsum(5 downto 1) when xbuffer_NV=3 else
		(others=>'0');
	ninsum <= ('0'&ninl) + ('0'&nint) + 1;

process(CLK2)	-- feedback
begin
	if rising_edge(CLK2) then
		if recon_FBSTROBE='1' then
			toppix(conv_integer(mbx & intra4x4_XXO)) <= recon_FEEDB;
		end if;
		if intra4x4_MSTROBEO='1' then
			topmode(conv_integer(mbx & intra4x4_XXO)) <= intra4x4_MODEO;
		end if;
		if top_NEWLINE='1' then
			mbx <= (others => '0');
		elsif intra4x4_XXINC='1' then
			mbx <= mbx + 1;
		end if;
		if recon_FBCSTROBE='1' then
			toppixcc(conv_integer(mbxcc & intra8x8cc_XXO)) <= recon_FEEDB;
		end if;
		if top_NEWLINE='1' then
			mbxcc <= (others => '0');
		elsif intra8x8cc_XXINC='1' then
			mbxcc <= mbxcc + 1;
		end if;
	end if;
end process;

	--
	-- SIMULATION ONLY BELOW
	--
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

process(CLK2)	-- protocol checks (from upstream)
begin
	if rising_edge(CLK2) then
		assert not (header_valid='1' and cavlc_valid='1') report "two strobes clash: header_valid and cavlc_valid" severity failure;
		assert not (coretransform_valid='1' and dctransform_VALID='1') report "two strobes clash: coretransform_valid and dctransform_VALID" severity failure;
		assert not (intra4x4_strobeo='1' and intra8x8cc_strobeo='1') report "two strobes clash: intra4x4_strobeo and intra8x8cc_strobeo" severity failure;
		assert not is_x(cavlc_VIN) report "X on cavlc_VIN" severity failure;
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

process(CLK2)	-- reconstructed frames, in raster order, appended to RECFILE
	file outb : bytefile open write_mode is RECFILE;
	variable yrvideo : Tvideoframe;
	variable urvideo : Tchromaframe;
	variable vrvideo : Tchromaframe;
	variable x : integer := 0;
	variable y : integer := 0;
	variable cx : integer := 0;
	variable cy : integer := 0;
	variable cuv : integer := 0;
begin
	if rising_edge(CLK2) then
		if recon_FBSTROBE='1' then
			yrvideo(x,y) := character'VAL(conv_integer(recon_FEEDB(7 downto 0)));
			yrvideo(x+1,y) := character'VAL(conv_integer(recon_FEEDB(15 downto 8)));
			yrvideo(x+2,y) := character'VAL(conv_integer(recon_FEEDB(23 downto 16)));
			yrvideo(x+3,y) := character'VAL(conv_integer(recon_FEEDB(31 downto 24)));
			y := y + 1;
			if y mod 4 = 0 then
				y := y - 4;
				x := x + 4;
				if x mod 8 = 0 then
					x := x - 8;
					y := y + 4;
					if y mod 8 = 0 then
						y := y - 8;
						x := x + 8;
						if x mod 16 = 0 then
							x := x - 16;
							y := y + 8;
							if y mod 16 = 0 then
								y := y - 16;
								x := x + 16;
								if x = IMGWIDTH then
									x := 0;
									y := y + 16;
								end if;
							end if;
						end if;
					end if;
				end if;
			end if;
		end if;
		if recon_FBCSTROBE='1' then
			if cuv = 0 then
				urvideo(cx,cy) := character'VAL(conv_integer(recon_FEEDB(7 downto 0)));
				urvideo(cx+1,cy) := character'VAL(conv_integer(recon_FEEDB(15 downto 8)));
				urvideo(cx+2,cy) := character'VAL(conv_integer(recon_FEEDB(23 downto 16)));
				urvideo(cx+3,cy) := character'VAL(conv_integer(recon_FEEDB(31 downto 24)));
			else
				vrvideo(cx,cy) := character'VAL(conv_integer(recon_FEEDB(7 downto 0)));
				vrvideo(cx+1,cy) := character'VAL(conv_integer(recon_FEEDB(15 downto 8)));
				vrvideo(cx+2,cy) := character'VAL(conv_integer(recon_FEEDB(23 downto 16)));
				vrvideo(cx+3,cy) := character'VAL(conv_integer(recon_FEEDB(31 downto 24)));
			end if;
			cy := cy + 1;
			if cy mod 4 = 0 then
				cy := cy - 4;
				cx := cx + 4;
				if cx mod 8 = 0 then
					cx := cx - 8;
					cy := cy + 4;
					if cy mod 8 = 0 then
						cy := cy - 8;
						cuv := cuv + 1;
						if cuv = 2 then
							cuv := 0;
							cx := cx + 8;
							if cx = IMGWIDTH/2 then
								cx := 0;
								cy := cy + 8;
							end if;
						end if;
					end if;
				end if;
			end if;
		end if;
		if y=IMGHEIGHT and cy=IMGHEIGHT/2 and tobytes_DONE='1' then
			for yy in 0 to IMGHEIGHT-1 loop
				for xx in 0 to IMGWIDTH-1 loop
					write(outb, yrvideo(xx,yy));
				end loop;
			end loop;
			for yy in 0 to IMGHEIGHT/2-1 loop
				for xx in 0 to IMGWIDTH/2-1 loop
					write(outb, urvideo(xx,yy));
				end loop;
			end loop;
			for yy in 0 to IMGHEIGHT/2-1 loop
				for xx in 0 to IMGWIDTH/2-1 loop
					write(outb, vrvideo(xx,yy));
				end loop;
			end loop;
			x := 0; y := 0; cx := 0; cy := 0; cuv := 0;
		end if;
	end if;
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
