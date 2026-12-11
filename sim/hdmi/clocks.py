"""Exactly 5:1 related pixel / serial clocks with aligned rising edges."""
from cocotb.triggers import Timer

PIX_PS = 6730          # ~148.6 MHz, divisible by 10
BIT_PS = PIX_PS // 10  # 673 ps per bit (DDR on a 1346 ps clock)


async def run_clocks(x1, x5):
    x1.value = 0
    x5.value = 0
    await Timer(1000, unit="ps")
    while True:
        for i in range(10):
            if i == 0:
                x1.value = 1
            if i == 5:
                x1.value = 0
            x5.value = 1 - (i & 1)    # rises on even edges, falls on odd
            await Timer(BIT_PS, unit="ps")
