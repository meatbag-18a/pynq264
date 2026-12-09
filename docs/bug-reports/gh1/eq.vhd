library ieee;
use ieee.std_logic_1164.all;
use ieee.std_logic_arith.all;
use ieee.std_logic_signed.all;

entity eq is
  port (v   : in  std_logic_vector(3 downto 0);
        y15 : out std_logic;    -- v = 15
        y3  : out std_logic);   -- v = 3 (in range: control)
end eq;

architecture a of eq is
begin
  y15 <= '1' when v = 15 else '0';
  y3  <= '1' when v = 3  else '0';
end a;
