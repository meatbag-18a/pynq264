library ieee;
use ieee.std_logic_1164.all;

entity b is
  port (x : in std_logic; y : out std_logic);
end b;

architecture r of b is
begin
  y <= not x;
end r;
