"""ps7_regs (GP0 register block): single-beat reads/writes with AW/W in either order,
byte strobes, ID echo, FCLK counter, synchronised inputs, LEDs, burst -> SLVERR."""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly


async def setup(dut):
    cocotb.start_soon(Clock(dut.aclk, 10, unit="ns").start())
    for s in ("awvalid", "wvalid", "bready", "arvalid", "rready"):
        getattr(dut, s).value = 0
    dut.awid.value = dut.arid.value = 0
    dut.awlen.value = dut.arlen.value = 0
    dut.awaddr.value = dut.araddr.value = 0
    dut.wdata.value = 0
    dut.wstrb.value = 0xF
    dut.wlast.value = 1
    dut.btn.value = 0
    dut.sw.value = 0
    dut.aresetn.value = 0
    for _ in range(4):
        await RisingEdge(dut.aclk)
    dut.aresetn.value = 1
    await RisingEdge(dut.aclk)


async def write(dut, addr, data, strb=0xF, wid=5, w_first=False, length=0):
    async def aw():
        dut.awaddr.value, dut.awid.value, dut.awlen.value, dut.awvalid.value = addr, wid, length, 1
        while True:
            await RisingEdge(dut.aclk)
            if int(dut.awready.value):
                break
        dut.awvalid.value = 0

    async def w():
        dut.wdata.value, dut.wstrb.value, dut.wvalid.value = data, strb, 1
        while True:
            await RisingEdge(dut.aclk)
            if int(dut.wready.value):
                break
        dut.wvalid.value = 0
    if w_first:
        await w(); await aw()
    else:
        t = cocotb.start_soon(w()); await aw(); await t
    dut.bready.value = 1
    while True:
        await RisingEdge(dut.aclk)
        if int(dut.bvalid.value):
            break
    resp, bid = int(dut.bresp.value), int(dut.bid.value)
    await RisingEdge(dut.aclk)
    dut.bready.value = 0
    return resp, bid


async def read(dut, addr, rid=3, length=0):
    dut.araddr.value, dut.arid.value, dut.arlen.value, dut.arvalid.value = addr, rid, length, 1
    while True:
        await RisingEdge(dut.aclk)
        if int(dut.arready.value):
            break
    dut.arvalid.value = 0
    dut.rready.value = 1
    while True:
        await RisingEdge(dut.aclk)
        if int(dut.rvalid.value):
            break
    v = (int(dut.rdata.value), int(dut.rresp.value), int(dut.rid.value), int(dut.rlast.value))
    await RisingEdge(dut.aclk)
    dut.rready.value = 0
    return v


@cocotb.test()
async def registers(dut):
    await setup(dut)
    d, r, i, last = await read(dut, 0x40000000, rid=9)
    assert (d, r, i, last) == (0x564D4952, 0, 9, 1), hex(d)
    assert (await read(dut, 0x40000004))[0] == 1
    for pat in (0xDEADBEEF, 0x12345678, 0, 0xFFFFFFFF):
        assert await write(dut, 0x40000008, pat, wid=7) == (0, 7)
        assert (await read(dut, 0x40000008))[0] == pat
    assert await write(dut, 0x40000008, 0xAABBCCDD, w_first=True) == (0, 5)
    await write(dut, 0x40000008, 0x00110000, strb=0b0100)
    assert (await read(dut, 0x40000008))[0] == 0xAA11CCDD
    await write(dut, 0x4000000C, 0x1A5)
    assert (await read(dut, 0x4000000C))[0] == 0xA5
    assert int(dut.leds.value) == 0xA5
    c0 = (await read(dut, 0x40000010))[0]
    c1 = (await read(dut, 0x40000010))[0]
    assert 3 <= c1 - c0 <= 20, (c0, c1)
    dut.btn.value, dut.sw.value = 0b1010, 0b01
    for _ in range(4):
        await RisingEdge(dut.aclk)
    assert (await read(dut, 0x40000014))[0] == 0b011010
    assert (await read(dut, 0x40000040))[0] == 0x564D4952, "window aliases on addr[5:2]"
    assert (await read(dut, 0x4000001C))[0] == 0
    # read burst: one SLVERR beat with RLAST
    d, r, i, last = await read(dut, 0x40000000, length=3)
    assert (r, last) == (2, 1)
    dut._log.info("ID, scratch with strobes, LEDs, FCLK counter, inputs, aliasing, burst SLVERR: ok")
