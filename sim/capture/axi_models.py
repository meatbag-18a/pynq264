"""cocotb models for the Phase 5 capture benches.

Gp0Master   M_AXI_GP0 master (the PS): single-beat 32-bit reads/writes, AW/W order random.
HpSlave     S_AXI_HP0 slave (AFI + DDR) with a byte memory: AXI3 write channels only;
            W may come before AW; random AWREADY/WREADY stalls and B latency; error
            injection (SLVERR/DECERR for chosen bursts, memory untouched); protocol checks
            (AWLEN <= 15, address aligned to 8, no 4 KiB crossing, WLAST on the last beat
            only, full strobes) raise at once.
"""
import random

import cocotb
from cocotb.triggers import RisingEdge, ReadOnly, NextTimeStep


class Gp0Master:
    """Drives <prefix>aw*/w*/b*/ar*/r* of a 32-bit AXI3 slave (GP0)."""

    def __init__(self, dut, clk, prefix="", rng=None):
        self.dut, self.clk, self.p = dut, clk, prefix
        self.rng = rng or random.Random(1)
        for s in ("awvalid", "wvalid", "bready", "arvalid", "rready"):
            self.sig(s).value = 0
        for s in ("awid", "arid", "awlen", "arlen", "awaddr", "araddr", "wdata"):
            self.sig(s).value = 0
        self.sig("wstrb").value = 0xF
        self.sig("wlast").value = 1
        self.lock = cocotb.triggers.Lock() if hasattr(cocotb.triggers, "Lock") else None

    def sig(self, name):
        return getattr(self.dut, self.p + name)

    async def _wait(self, name):
        while True:
            await RisingEdge(self.clk)
            if int(self.sig(name).value):
                return

    async def write(self, addr, data, length=0):
        async def aw():
            self.sig("awaddr").value = addr
            self.sig("awid").value = 5
            self.sig("awlen").value = length
            self.sig("awvalid").value = 1
            await self._wait("awready")
            self.sig("awvalid").value = 0

        async def w():
            for _ in range(self.rng.randrange(3)):
                await RisingEdge(self.clk)
            self.sig("wdata").value = data & 0xFFFFFFFF
            self.sig("wvalid").value = 1
            await self._wait("wready")
            self.sig("wvalid").value = 0
        t = cocotb.start_soon(w())
        await aw()
        await t
        self.sig("bready").value = 1
        await self._wait("bvalid")
        resp = int(self.sig("bresp").value)
        self.sig("bready").value = 0
        return resp

    async def read(self, addr, length=0):
        self.sig("araddr").value = addr
        self.sig("arid").value = 3
        self.sig("arlen").value = length
        self.sig("arvalid").value = 1
        await self._wait("arready")
        self.sig("arvalid").value = 0
        self.sig("rready").value = 1
        await self._wait("rvalid")
        v = int(self.sig("rdata").value)
        resp = int(self.sig("rresp").value)
        self.sig("rready").value = 0
        assert resp == 0, f"read {addr:#x}: rresp {resp}"
        return v


class HpSlave:
    """S_AXI_HP0 write slave. Signals hp_aw*/hp_w*/hp_b* on `dut`."""

    def __init__(self, dut, clk, rng=None, aw_stall=0.0, w_stall=0.0, b_delay=(0, 0), max_outst=8):
        self.dut, self.clk = dut, clk
        self.rng = rng or random.Random(2)
        self.aw_stall, self.w_stall, self.b_delay = aw_stall, w_stall, b_delay
        self.max_outst = max_outst
        self.mem = {}                  # byte address -> value
        self.err_bursts = {}           # burst index -> bresp to return
        self.bursts = []               # (addr, beats) in AW order
        self.nburst = 0
        self.beats = 0
        self.writes = []               # (addr, data) per beat, in order
        dut.hp_awready.value = 0
        dut.hp_wready.value = 0
        dut.hp_bvalid.value = 0
        dut.hp_bresp.value = 0
        self.aws = []                  # accepted AW not yet fully matched with W
        self.wq = []                   # W beats received before their AW: (data, last)
        self.bq = []                   # (ready_cycle, bresp)
        self.cycle = 0
        cocotb.start_soon(self._run())

    def _apply(self):
        """Match buffered W beats with accepted AWs, in order."""
        while self.aws and self.wq:
            a = self.aws[0]
            data, last, strb = self.wq.pop(0)
            assert strb == 0xFF, f"strobes {strb:#x}"
            addr = a["addr"] + 8 * a["done"]
            a["done"] += 1
            exp_last = a["done"] == a["beats"]
            assert bool(last) == exp_last, f"WLAST {last} at beat {a['done']}/{a['beats']} of burst @{a['addr']:#x}"
            if a["resp"] == 0:
                for k in range(8):
                    self.mem[addr + k] = (data >> (8 * k)) & 0xFF
            self.writes.append((addr, data))
            self.beats += 1
            if exp_last:
                self.aws.pop(0)
                lo, hi = self.b_delay
                self.bq.append((self.cycle + self.rng.randint(lo, hi), a["resp"]))

    async def _run(self):
        """Each clock: after the edge, apply the handshakes recorded for that edge and drive the
        next readies / B; in ReadOnly record which handshakes the coming edge completes
        (AXI valids never depend on readies, so the values seen then are final)."""
        dut = self.dut
        bcur = None
        aw_hs = w_hs = b_hs = None
        while True:
            await RisingEdge(self.clk)
            self.cycle += 1
            if aw_hs is not None:
                addr, ln = aw_hs
                beats = ln + 1
                assert ln <= 15, "AWLEN > 15"
                assert addr % 8 == 0, f"AWADDR {addr:#x} not 8-byte aligned"
                assert (addr // 4096) == ((addr + 8 * beats - 1) // 4096), \
                    f"burst {addr:#x} + {beats} beats crosses 4 KiB"
                resp = self.err_bursts.get(self.nburst, 0)
                self.aws.append({"addr": addr, "beats": beats, "done": 0, "resp": resp})
                self.bursts.append((addr, beats))
                self.nburst += 1
            if w_hs is not None:
                self.wq.append(w_hs)
            self._apply()
            if b_hs:
                bcur = None
            outst = len(self.aws) + len(self.bq) + (1 if bcur else 0)
            awr = int(self.rng.random() >= self.aw_stall and outst < self.max_outst)
            wr = int(self.rng.random() >= self.w_stall and len(self.wq) < 32)
            if bcur is None and self.bq and self.bq[0][0] <= self.cycle:
                bcur = self.bq.pop(0)
            dut.hp_awready.value = awr
            dut.hp_wready.value = wr
            dut.hp_bvalid.value = int(bcur is not None)
            dut.hp_bresp.value = bcur[1] if bcur else 0
            await ReadOnly()
            aw_hs = (int(dut.hp_awaddr.value), int(dut.hp_awlen.value)) \
                if int(dut.hp_awvalid.value) and awr else None
            w_hs = (int(dut.hp_wdata.value), int(dut.hp_wlast.value), int(dut.hp_wstrb.value)) \
                if int(dut.hp_wvalid.value) and wr else None
            b_hs = bcur is not None and int(dut.hp_bready.value)

    def read64(self, addr):
        return sum(self.mem.get(addr + k, 0) << (8 * k) for k in range(8))

    def idle(self):
        return not self.aws and not self.wq and not self.bq
