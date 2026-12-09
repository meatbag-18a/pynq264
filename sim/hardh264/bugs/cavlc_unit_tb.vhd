-- Standalone testbench for h264cavlc: feeds blocks of coefficients (reverse
-- zigzag order, as the encoder does) and prints each emitted code word as
-- bits, one per line. BLOCKS: blocks separated by ";"; GAP: idle CLK2s
-- between blocks (the encoder pipelines blocks with gaps of ~2).
-- Used by sim/hardh264/bugs/repro.sh (docs/vendor-bugs.md, HH-1).
library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.STD_LOGIC_ARITH.ALL;
use IEEE.STD_LOGIC_UNSIGNED.ALL;
use std.textio.all;
use work.h264.all;
entity cavlc_unit_tb is
	generic (BLOCKS : string := "0"; GAP : integer := 2; NINV : integer := 3);
end cavlc_unit_tb;
architecture s of cavlc_unit_tb is
	signal CLK, CLK2 : std_logic := '0';
	signal ENABLE, READY, VALID : std_logic;
	signal VIN : std_logic_vector(11 downto 0) := (others=>'0');
	signal NIN : std_logic_vector(4 downto 0);
	signal VE : std_logic_vector(24 downto 0);
	signal VL : std_logic_vector(4 downto 0);
	signal XSTATE : std_logic_vector(2 downto 0);
	signal NOUT : std_logic_vector(4 downto 0);
	signal done : boolean := false;
begin
	u: h264cavlc port map (CLK=>CLK, CLK2=>CLK2, ENABLE=>ENABLE, READY=>READY, VIN=>VIN, NIN=>NIN, SIN=>'0',
		VE=>VE, VL=>VL, VALID=>VALID, XSTATE=>XSTATE, NOUT=>NOUT);
	process begin
		if done then wait; end if;
		CLK2 <= '0'; wait for 5 ns; CLK2 <= '1'; CLK <= not CLK; wait for 5 ns;
	end process;
	process
		variable l : line; variable v : integer; variable ok : boolean; variable c : character;
	begin
		ENABLE <= '0'; NIN <= conv_std_logic_vector(NINV,5);
		for i in 1 to 10 loop wait until rising_edge(CLK2); end loop;
		-- BLOCKS: blocks separated by ';', each a list of coefficients (reverse zigzag)
		l := new string'(BLOCKS & ";");
		while l'length > 0 loop
			while READY = '0' loop wait until rising_edge(CLK2); end loop;
			ENABLE <= '1';
			loop
				read(l, v, ok);
				exit when not ok;
				VIN <= conv_std_logic_vector(v,12); wait until rising_edge(CLK2);
			end loop;
			read(l, c);		-- the ';'
			ENABLE <= '0';
			for i in 1 to GAP loop wait until rising_edge(CLK2); end loop;
		end loop;
		for i in 1 to 120 loop wait until rising_edge(CLK2); end loop;
		done <= true; wait;
	end process;
	process(CLK)
		variable l : line; variable bits : line;
	begin
		if rising_edge(CLK) and VALID='1' then
			for i in 24 downto 0 loop
				if i < conv_integer(VL) then
					if VE(i)='1' then write(bits, string'("1")); else write(bits, string'("0")); end if;
				end if;
			end loop;
			writeline(output, bits);
		end if;
	end process;
end s;
