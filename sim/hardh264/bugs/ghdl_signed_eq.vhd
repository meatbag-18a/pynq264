library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.STD_LOGIC_ARITH.ALL;
use IEEE.STD_LOGIC_SIGNED.ALL;
entity signed_eq is
  port (zig : in std_logic_vector(3 downto 0); eq15, eq11, eq3, lt6 : out std_logic; qp : in std_logic_vector(5 downto 0));
end signed_eq;
architecture a of signed_eq is
begin
  eq15 <= '1' when zig=15 else '0';
  eq11 <= '1' when zig=11 else '0';
  eq3  <= '1' when zig=3 else '0';
  lt6  <= '1' when ('0'&qp) < 6 else '0';
end a;
