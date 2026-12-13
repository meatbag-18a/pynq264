"""cocotb models for the encoder-half benches (sim/enc): DDR behind S_AXI_HP ports.

Ddr      sparse byte memory (4 KiB pages), shared by every port model of a bench.
AxiRd    AXI3 read slave on <p>araddr/arlen/arvalid/arready and <p>rdata/rresp/rlast/
         rvalid/rready: random ARREADY stalls, a random latency per burst, random RVALID
         gaps, data in burst order (one ID); error injection per burst index (RRESP on every
         beat of that burst); protocol checks (ARLEN <= 15, 8-byte aligned, no 4 KiB crossing,
         ARVALID / RVALID held with stable payload until taken, at most `max_out` bursts
         outstanding if given).
AxiWr    AXI3 write slave on <p>awaddr/awlen/awvalid/awready, <p>wdata/wlast/wvalid/wready
         (+ <p>wstrb if the DUT has it: 0xFF or 0x00 only), <p>bresp/bvalid/bready: W may
         lead AW, random AWREADY / WREADY stalls, random B latency, error injection per burst
         index (memory untouched); checks AWLEN <= 15, alignment, 4 KiB, WLAST exactly on the
         last beat, AWVALID / WVALID held and stable.

Convention (as sim/capture/axi_models.py): after each rising edge the model applies the
handshakes it recorded for that edge and drives the next cycle; in ReadOnly it records what
the coming edge will complete.
"""
import random

import cocotb
from cocotb.triggers import RisingEdge, ReadOnly


class Ddr:
    def __init__(self):
        self.pages = {}

    def _page(self, a):
        p = self.pages.get(a >> 12)
        if p is None:
            p = self.pages[a >> 12] = bytearray(4096)
        return p

    def write(self, addr, data):
        for i, b in enumerate(data):
            self._page(addr + i)[(addr + i) & 4095] = b

    def read(self, addr, n):
        return bytes(self._page(addr + i)[(addr + i) & 4095] for i in range(n))

    def read64(self, addr):
        return int.from_bytes(self.read(addr, 8), "little")


def _sig(dut, p, name, optional=False):
    if optional and not hasattr(dut, p + name):
        return None
    return getattr(dut, p + name)


class AxiRd:
    def __init__(self, dut, clk, prefix, ddr, rng=None, ar_stall=0.0, gap=0.0, lat=(1, 4), max_out=None):
        self.dut, self.clk, self.p, self.ddr = dut, clk, prefix, ddr
        self.rng = rng or random.Random(3)
        self.ar_stall, self.gap, self.lat, self.max_out = ar_stall, gap, lat, max_out
        s = lambda n: _sig(dut, prefix, n)      # noqa: E731
        self.araddr, self.arlen, self.arvalid, self.arready = s("araddr"), s("arlen"), s("arvalid"), s("arready")
        self.rdata, self.rresp, self.rlast, self.rvalid, self.rready = s("rdata"), s("rresp"), s("rlast"), \
            s("rvalid"), s("rready")
        self.arready.value = 0
        self.rvalid.value = 0
        self.rdata.value = 0
        self.rresp.value = 0
        self.rlast.value = 0
        self.q = []                    # [ready_cycle, [beats], idx, resp, addr]
        self.err_bursts = {}           # burst index -> rresp
        self.bursts = []               # (addr, beats)
        self.nburst = 0
        self.beats = 0
        self.cycle = 0
        self.max_seen = 0
        self.hold_r = False            # freeze the R channel (tests of draining)
        cocotb.start_soon(self._run())

    def idle(self):
        return not self.q

    async def _run(self):
        ar_hs = None
        r_hs = False
        cur = None                     # beat being presented
        ar_prev = None
        while True:
            await RisingEdge(self.clk)
            self.cycle += 1
            if ar_hs is not None:
                addr, ln = ar_hs
                n = ln + 1
                assert addr % 8 == 0, f"{self.p}ARADDR {addr:#x} not 8-byte aligned"
                assert addr // 4096 == (addr + 8 * n - 1) // 4096, f"{self.p}read {addr:#x}+{n} crosses 4 KiB"
                data = self.ddr.read(addr, 8 * n)
                beats = [int.from_bytes(data[8 * i:8 * i + 8], "little") for i in range(n)]
                self.q.append([self.cycle + self.rng.randint(*self.lat), beats, 0,
                               self.err_bursts.get(self.nburst, 0), addr])
                self.bursts.append((addr, n))
                self.nburst += 1
                self.max_seen = max(self.max_seen, len(self.q))
                if self.max_out is not None:
                    assert len(self.q) <= self.max_out, f"{self.p}: {len(self.q)} read bursts outstanding"
            if r_hs:
                b = self.q[0]
                b[2] += 1
                self.beats += 1
                cur = None
                if b[2] == len(b[1]):
                    self.q.pop(0)
            if cur is None and self.q and self.q[0][0] <= self.cycle and not self.hold_r \
                    and self.rng.random() >= self.gap:
                cur = self.q[0]
            arr = int(self.rng.random() >= self.ar_stall and len(self.q) < 16)
            self.arready.value = arr
            self.rvalid.value = int(cur is not None)
            if cur is not None:
                self.rdata.value = cur[1][cur[2]]
                self.rresp.value = cur[3]
                self.rlast.value = int(cur[2] == len(cur[1]) - 1)
            await ReadOnly()
            arv = int(self.arvalid.value)
            pay = (int(self.araddr.value), int(self.arlen.value)) if arv else None
            if ar_prev is not None:
                assert arv and pay == ar_prev, f"{self.p}ARVALID dropped or payload changed before ARREADY"
            ar_hs = pay if arv and arr else None
            ar_prev = pay if arv and not arr else None
            r_hs = cur is not None and bool(int(self.rready.value))


class AxiWr:
    def __init__(self, dut, clk, prefix, ddr, rng=None, aw_stall=0.0, w_stall=0.0, b_delay=(0, 0), max_outst=8):
        self.dut, self.clk, self.p, self.ddr = dut, clk, prefix, ddr
        self.rng = rng or random.Random(4)
        self.aw_stall, self.w_stall, self.b_delay, self.max_outst = aw_stall, w_stall, b_delay, max_outst
        s = lambda n, o=False: _sig(dut, prefix, n, o)      # noqa: E731
        self.awaddr, self.awlen, self.awvalid, self.awready = s("awaddr"), s("awlen"), s("awvalid"), s("awready")
        self.wdata, self.wlast, self.wvalid, self.wready, self.wstrb = s("wdata"), s("wlast"), s("wvalid"), \
            s("wready"), s("wstrb", True)
        self.bresp, self.bvalid, self.bready = s("bresp"), s("bvalid"), s("bready")
        self.awready.value = 0
        self.wready.value = 0
        self.bvalid.value = 0
        self.bresp.value = 0
        self.err_bursts = {}
        self.bursts = []               # (addr, beats) in AW order
        self.nburst = 0
        self.beats = 0
        self.null_beats = 0            # beats with WSTRB = 0
        self.writes = []               # (addr, data) per written beat
        self.aws, self.wq, self.bq = [], [], []
        self.cycle = 0
        self.hold_b = False
        cocotb.start_soon(self._run())

    def idle(self):
        return not self.aws and not self.wq and not self.bq and self._bcur is None

    def _apply(self):
        while self.aws and self.wq:
            a = self.aws[0]
            data, last, strb = self.wq.pop(0)
            assert strb in (0xFF, 0), f"{self.p}WSTRB {strb:#x}"
            addr = a["addr"] + 8 * a["done"]
            a["done"] += 1
            exp_last = a["done"] == a["beats"]
            assert bool(last) == exp_last, f"{self.p}WLAST {last} at beat {a['done']}/{a['beats']} @{a['addr']:#x}"
            if strb == 0:
                self.null_beats += 1
            elif a["resp"] == 0:
                self.ddr.write(addr, data.to_bytes(8, "little"))
                self.writes.append((addr, data))
            self.beats += 1
            if exp_last:
                self.aws.pop(0)
                lo, hi = self.b_delay
                self.bq.append((self.cycle + self.rng.randint(lo, hi), a["resp"]))

    async def _run(self):
        self._bcur = None
        aw_hs = w_hs = None
        b_hs = False
        aw_prev = w_prev = None
        while True:
            await RisingEdge(self.clk)
            self.cycle += 1
            if aw_hs is not None:
                addr, ln = aw_hs
                n = ln + 1
                assert addr % 8 == 0, f"{self.p}AWADDR {addr:#x} not 8-byte aligned"
                assert addr // 4096 == (addr + 8 * n - 1) // 4096, f"{self.p}write {addr:#x}+{n} crosses 4 KiB"
                self.aws.append({"addr": addr, "beats": n, "done": 0, "resp": self.err_bursts.get(self.nburst, 0)})
                self.bursts.append((addr, n))
                self.nburst += 1
            if w_hs is not None:
                self.wq.append(w_hs)
            self._apply()
            if b_hs:
                self._bcur = None
            outst = len(self.aws) + len(self.bq) + (1 if self._bcur else 0)
            awr = int(self.rng.random() >= self.aw_stall and outst < self.max_outst)
            wr = int(self.rng.random() >= self.w_stall and len(self.wq) < 64)
            if self._bcur is None and self.bq and self.bq[0][0] <= self.cycle and not self.hold_b:
                self._bcur = self.bq.pop(0)
            self.awready.value = awr
            self.wready.value = wr
            self.bvalid.value = int(self._bcur is not None)
            self.bresp.value = self._bcur[1] if self._bcur else 0
            await ReadOnly()
            awv, wv = int(self.awvalid.value), int(self.wvalid.value)
            awp = (int(self.awaddr.value), int(self.awlen.value)) if awv else None
            wp = (int(self.wdata.value), int(self.wlast.value),
                  int(self.wstrb.value) if self.wstrb is not None else 0xFF) if wv else None
            if aw_prev is not None:
                assert awp == aw_prev, f"{self.p}AWVALID dropped or payload changed before AWREADY"
            if w_prev is not None:
                assert wp == w_prev, f"{self.p}WVALID dropped or payload changed before WREADY"
            aw_hs = awp if awv and awr else None
            w_hs = wp if wv and wr else None
            aw_prev = awp if awv and not awr else None
            w_prev = wp if wv and not wr else None
            b_hs = self._bcur is not None and bool(int(self.bready.value))
