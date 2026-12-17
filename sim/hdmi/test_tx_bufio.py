"""tx_bufio: HDMI OUT on BUFIO + BUFR / 5 (docs/phases/data/tx-D.md), serial lanes decoded.

The x5 source models the TX MMCM's CLKOUT0: stopped while the MMCM is in reset, runt pulses while
it is not yet locked, clean once locked. tx_ok models tx_clock_ctrl: it rises a while after the
clean clock starts (synchronised LOCKED) and falls one sysclk before the MMCM reset (S_PULSE).
The write side is a 30-bit counter, so the output is symbol-exact with fixed latency exactly when
every decoded word is the blanking token or the previous word + 1, and once RUN starts the
words run on without a gap. Checked through start-up and six MMCM restarts (reset, unclean
output, lock, tx_ok; x5 restarts at a random phase to wclk each time), plus the checker's counters: CLKDIV edges on CLK
edges, no runt or wrong-width CLKDIV pulse, tx_rst released on a CLKDIV edge.

Broken variants (must fail): BENCH_PARAMS='{"USE_CLR": 0}' (BUFR CLR tied low: the unlocked
MMCM's runt pulses reach CLKDIV and the tx1 logic); BENCH_PARAMS='{"DIV": "\\"4\\""}' (BUFR / 4:
CLK and CLKDIV no longer 5:1)."""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import Edge, RisingEdge, Timer

BLANK = int("1101010100" * 3, 2)
T5 = 1350
TSYS = 8000


class Mon:
    def __init__(self, dut):
        self.dut = dut
        self.words = 0
        self.run_words = 0
        self.bad = []
        self.prev = None
        self.started = False     # a non-blank word seen since the last restart

    async def watch(self):
        d = self.dut
        while True:
            await Edge(d.wtog)
            w = int(d.w.value)
            if not int(d.tx_ok.value):
                # tx_ok just fell: the word being sent is cut by the asynchronous OSERDES reset (the
                # link stops here anyway: the TMDS clock lane stops with it)
                continue
            self.words += 1
            self.hist = (getattr(self, "hist", []) + [(cocotb.utils.get_sim_time("ns"), w, self.started)])[-40:]
            if self.bad and not getattr(self, "dumped", False):
                self.dumped = True
                for h in self.hist:
                    self.dut._log.info(f"HIST {h[0]:.1f} {h[1]} {h[2]}")
            if w == BLANK:
                if self.started:
                    self.bad.append(("blank inside RUN", w, self.prev))
                self.prev = None
                continue
            if self.prev is not None and w != (self.prev + 1) & ((1 << 30) - 1):
                self.bad.append(("discontinuity", w, self.prev))
            self.prev = w
            self.started = True
            self.run_words += 1

    def restart(self):
        self.dut._log.info(f"RESTART at {cocotb.utils.get_sim_time('ns'):.1f}")
        self.started = False
        self.prev = None


async def sys_edge(dut, n=1):
    for _ in range(n):
        await Timer(TSYS, unit="ps")


async def bring_up(dut, unclean_ns=2000, lock_ns=600):
    dut.x5_mode.value = 1                       # MMCM released, not locked: runt pulses
    await Timer(unclean_ns, unit="ns")
    dut.x5_mode.value = 2                       # locked
    await Timer(lock_ns, unit="ns")             # LOCKED synchronised, S_WAIT -> S_RUN
    dut.tx_ok.value = 1


async def restart(dut, mon):
    dut.tx_ok.value = 0                         # S_RUN -> S_PULSE: tx_ok first ...
    await sys_edge(dut)
    mon.restart()
    dut.x5_mode.value = 0                       # ... the MMCM reset one sysclk later
    await Timer(1000, unit="ns")
    await bring_up(dut)


@cocotb.test()
async def startup_and_restarts(dut):
    """Start-up and six MMCM restarts; every restart starts x5 at a random phase to wclk."""
    rnd = random.Random(7)
    dut.tx_ok.value = 0
    dut.x5_mode.value = 0
    dut.wrst.value = 1
    await Timer(337, unit="ps")
    cocotb.start_soon(Clock(dut.wclk, 5 * T5, unit="ps").start(start_high=False))
    await Timer(100, unit="ns")
    dut.wrst.value = 0
    mon = Mon(dut)
    cocotb.start_soon(mon.watch())
    await bring_up(dut)
    seen = []
    for k in range(7):
        await Timer(15 + rnd.randrange(15), unit="us")
        assert mon.started, f"no data after start-up / restart {k}"
        seen.append(mon.run_words)
        if k < 6:
            await restart(dut, mon)
    dut._log.info(f"{mon.words} words, {mon.run_words} in RUN (cumulative per run {seen}), "
                  f"slips {int(dut.slips.value)}, err align/width/rst {int(dut.err_align.value)}/"
                  f"{int(dut.err_width.value)}/{int(dut.err_rst.value)}")
    assert not mon.bad, f"{len(mon.bad)} bad words: {mon.bad[:5]}"
    assert mon.run_words > 7 * 1500, f"only {mon.run_words} words in RUN"
    assert int(dut.err_align.value) == 0, "CLKDIV edge not on a CLK edge"
    assert int(dut.err_width.value) == 0, "runt or wrong-width CLKDIV pulse"
    assert int(dut.err_rst.value) == 0, "tx_rst released off a CLKDIV edge"
