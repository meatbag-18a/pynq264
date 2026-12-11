"""xil_oserdes10 (with the OSERDESE2 model): 10-bit words leave LSB first
as one contiguous DDR bit stream."""
import random

import cocotb
from cocotb.triggers import RisingEdge, Timer

from clocks import BIT_PS, run_clocks


@cocotb.test()
async def serialises_lsb_first(dut):
    cocotb.start_soon(run_clocks(dut.clk_x1, dut.clk_x5))
    dut.rst.value = 1
    dut.d.value = 0
    for _ in range(3):
        await RisingEdge(dut.clk_x1)
    dut.rst.value = 0
    rnd = random.Random(3)
    words = [rnd.getrandbits(10) for _ in range(200)]
    bits = []

    async def sample():
        await RisingEdge(dut.clk_x1)
        await Timer(BIT_PS // 2, unit="ps")
        while True:
            bits.append(int(dut.q.value))
            await Timer(BIT_PS, unit="ps")
    cocotb.start_soon(sample())
    for w in words:
        dut.d.value = w
        await RisingEdge(dut.clk_x1)
    for _ in range(4):
        await RisingEdge(dut.clk_x1)
    ref = [(w >> i) & 1 for w in words for i in range(10)]
    s = "".join(map(str, bits))
    r = "".join(map(str, ref[20:1900]))
    pos = s.find(r)
    dut._log.info("bits %s", s[:120]); dut._log.info("ref  %s", "".join(map(str, ref[:120])))
    assert pos >= 0, "serial stream does not contain the words in LSB-first order"
    dut._log.info("words found at bit offset %d (latency %d bits)", pos, pos - 20)
