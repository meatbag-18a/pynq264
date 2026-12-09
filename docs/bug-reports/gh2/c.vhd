library ieee;
use ieee.std_logic_1164.all;

entity c is
  generic (N : integer := 1);
  port (x : in std_logic; y : out std_logic);
end c;

architecture r of c is
begin
  y <= x when N = 1 else not x;
end r;
