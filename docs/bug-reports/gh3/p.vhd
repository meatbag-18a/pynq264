library ieee;
use ieee.std_logic_1164.all;

entity p is
  port (x : in std_logic; y : out std_logic);
end p;

architecture r of p is
begin
  y <= not x;
end r;
