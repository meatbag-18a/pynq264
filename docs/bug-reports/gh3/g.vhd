library ieee;
use ieee.std_logic_1164.all;

entity g is
  generic (N : integer := 1);
  port (x : in std_logic; y : out std_logic);
end g;

architecture r of g is
begin
  y <= x when N = 1 else not x;
end r;
