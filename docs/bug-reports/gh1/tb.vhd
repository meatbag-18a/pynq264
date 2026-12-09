library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb is end tb;

architecture s of tb is
  signal v : std_logic_vector(3 downto 0) := "0000";
  signal y15, y3 : std_logic;
begin
  u: entity work.eq port map (v, y15, y3);
  process begin
    for i in 0 to 15 loop
      v <= std_logic_vector(to_unsigned(i, 4));
      wait for 1 ns;
      if y15 = '1' then report "v=" & integer'image(i) & ": v = 15 is true"; end if;
      if y3  = '1' then report "v=" & integer'image(i) & ": v = 3 is true"; end if;
    end loop;
    wait;
  end process;
end s;
