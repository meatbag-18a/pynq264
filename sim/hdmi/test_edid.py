"""edid_i2c: an I2C master model reads the whole EDID like a source does
(set offset 0, sequential read with segment pointer write first), plus a
random-offset read, a NACK on a foreign address, and checks the image."""
import os
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

HALF = 400   # ns: SCL half period in sim (fast; filter shortened by SIM_FILTER)


class Bus:
    def __init__(self, dut):
        self.dut = dut
        self.scl = 1
        self.sda_m = 1

    async def wait(self):
        await Timer(HALF, unit="ns")

    def low(self):
        v = self.dut.sda_low.value
        return v.is_resolvable and int(v) == 1

    def sda(self):
        return int(self.sda_m and not self.low())

    def drive(self):
        self.dut.scl_in.value = self.scl
        self.dut.sda_in.value = self.sda()

    async def set(self, scl=None, sda=None):
        if scl is not None:
            self.scl = scl
        if sda is not None:
            self.sda_m = sda
        self.drive()
        await self.wait()
        self.drive()

    async def start(self):
        await self.set(sda=1)
        await self.set(scl=1)
        await self.set(sda=0)
        await self.set(scl=0)

    async def stop(self):
        await self.set(sda=0)
        await self.set(scl=1)
        await self.set(sda=1)

    async def write_bit(self, b):
        await self.set(sda=b)
        await self.set(scl=1)
        await self.set(scl=0)

    async def read_bit(self):
        await self.set(sda=1)
        await self.set(scl=1)
        b = self.sda()
        await self.set(scl=0)
        return b

    async def write_byte(self, v):
        for i in range(7, -1, -1):
            await self.write_bit((v >> i) & 1)
        return await self.read_bit() == 0     # ACK?

    async def read_byte(self, ack):
        v = 0
        for _ in range(8):
            v = (v << 1) | await self.read_bit()
        await self.write_bit(0 if ack else 1)
        return v


async def keep_driving(bus):
    while True:
        bus.drive()
        await Timer(20, unit="ns")


@cocotb.test()
async def read_edid(dut):
    cocotb.start_soon(Clock(dut.clk, 8, unit="ns").start())
    dut.scl_in.value = 1
    dut.sda_in.value = 1
    bus = Bus(dut)
    cocotb.start_soon(keep_driving(bus))
    await Timer(1000, unit="ns")
    image = bytes(int(ln, 16) for ln in Path(os.environ["EDID_HEX"]).read_text().splitlines()
                  if ln and not ln.startswith("//"))
    assert len(image) == 256 and sum(image[:128]) % 256 == 0 and sum(image[128:]) % 256 == 0
    assert image[:8] == b"\x00\xff\xff\xff\xff\xff\xff\x00" and image[128] == 0x02

    # foreign address is not acknowledged
    await bus.start()
    assert not await bus.write_byte(0xA2)
    await bus.stop()

    # E-DDC: segment 0, offset 0, repeated start, read 256 bytes
    await bus.start()
    assert await bus.write_byte(0x60), "segment pointer NACK"
    assert await bus.write_byte(0x00)
    await bus.start()
    assert await bus.write_byte(0xA0), "address NACK"
    assert await bus.write_byte(0x00), "offset NACK"
    await bus.start()
    assert await bus.write_byte(0xA1)
    data = bytes([await bus.read_byte(ack=(i < 255)) for i in range(256)])
    await bus.stop()
    assert data == image, f"first difference at {next(i for i in range(256) if data[i] != image[i])}"

    # random read at offset 0x80, wraps past 255
    await bus.start()
    assert await bus.write_byte(0xA0)
    assert await bus.write_byte(0xFE)
    await bus.start()
    assert await bus.write_byte(0xA1)
    d2 = bytes([await bus.read_byte(ack=(i < 3)) for i in range(4)])
    await bus.stop()
    assert d2 == image[254:] + image[:2], d2
    dut._log.info("EDID read back intact (256 bytes + wrapping read); reads counter %d", int(dut.reads.value))
