library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.STD_LOGIC_ARITH.ALL;
use std.textio.all;
entity signed_eq_tb is end signed_eq_tb;
architecture s of signed_eq_tb is
  signal zig : std_logic_vector(3 downto 0); signal qp : std_logic_vector(5 downto 0) := "000000";
  signal eq15, eq11, eq3, lt6 : std_logic;
begin
  u: entity work.signed_eq port map (zig, eq15, eq11, eq3, lt6, qp);
  process variable l : line; begin
    for i in 0 to 15 loop zig <= conv_std_logic_vector(i,4); wait for 1 ns;
      if eq15='1' or eq11='1' or eq3='1' then write(l, string'("zig=")); write(l, i); write(l, string'(" eq15=")); write(l, std_logic'image(eq15)); write(l, string'(" eq11=")); write(l, std_logic'image(eq11)); write(l, string'(" eq3=")); write(l, std_logic'image(eq3)); writeline(output, l); end if;
    end loop; wait; end process;
end s;
