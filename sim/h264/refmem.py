"""cocotb model of the reference store memory on the spec §4.2 channels
(Phase 6b Track P, P1), after sim/h264/models/refstore.MemModel:

  * read: a request is accepted (rd_req_ready, random) only with fewer than
    `max_out` outstanding; its 48 beats come back in request order after a
    random latency (`lat` cycles), with random rd_valid gaps; rd_ready must
    be high whenever rd_valid is (the window cache has no back-pressure:
    checked);
  * write: request (random wr_req_ready), then the beats (random wr_ready);
    committed to the byte memory at the last beat, wr_last checked;
  * poison: refstore.Memory raises on a read of a tile never written since
    the last poison(), which this driver records as an error (a read of a
    reference that was not produced, or a ping-pong mix-up).

Drive/sample convention: the model drives after the falling edge and then
samples (ReadOnly) what the DUT presents for the next rising edge.
"""
import random
import sys
from pathlib import Path

import cocotb
from cocotb.triggers import FallingEdge, RisingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parent / "models"))
import refstore  # noqa: E402


class RefMem:
    def __init__(self, dut, size, seed=1, lat=(10, 60), gap=0.2, req_ready=0.8, wr_ready=0.8, max_out=4):
        self.dut = dut
        self.mem = refstore.Memory(size)
        self.r = random.Random(seed)
        self.lat, self.gap, self.req_ready, self.wr_ready_p, self.max_out = lat, gap, req_ready, wr_ready, max_out
        self.cycle = 0
        self.rq = []                # [ready_cycle, beats, idx, addr]
        self.wq = []                # [addr, nbeats, bytearray]
        self.errors = []
        self.reads = []             # (cycle, addr) of accepted read requests
        self.first_beat = []        # (cycle, addr) of the first data beat of each read
        self.last_beat = []         # (cycle, addr) of the last data beat
        self.writes = []            # (cycle, addr) committed writes
        self.on_first = self.on_last = None     # callbacks(addr)
        self.max_seen_out = 0

    def start(self):
        d = self.dut
        self.has_wr = hasattr(d, "wr_req_valid")      # harnesses without a write channel
        for s in (d.rd_req_ready, d.rd_valid, d.rd_data, d.rd_last) + \
                ((d.wr_req_ready, d.wr_ready) if self.has_wr else ()):
            s.value = 0
        cocotb.start_soon(self._run())

    def err(self, msg):
        if len(self.errors) < 20:
            self.dut._log.error("refmem: %s", msg)
        self.errors.append(msg)

    async def _run(self):
        """Each cycle, after the falling edge: drive this cycle's ready /
        read data, then (ReadOnly) sample what the DUT presents for the
        coming rising edge; a handshake seen here completes at that edge."""
        d = self.dut
        while True:
            await FallingEdge(d.clk)
            self.cycle += 1
            r = self.r
            rq_ready = int(len(self.rq) < self.max_out and r.random() < self.req_ready)
            d.rd_req_ready.value = rq_ready
            beat = None
            if self.rq and self.cycle >= self.rq[0][0] and r.random() >= self.gap:
                q = self.rq[0]
                beat = q
                d.rd_valid.value = 1
                d.rd_data.value = q[1][q[2]]
                d.rd_last.value = int(q[2] == len(q[1]) - 1)
            else:
                d.rd_valid.value = 0
            wq_ready = int(r.random() < self.req_ready)
            w_ready = int(r.random() < self.wr_ready_p)
            if self.has_wr:
                d.wr_req_ready.value = wq_ready
                d.wr_ready.value = w_ready
            await ReadOnly()
            if int(d.rst.value):
                continue
            if beat is not None:
                if not int(d.rd_ready.value):
                    self.err("rd_ready low with rd_valid")
                else:
                    if beat[2] == 0:
                        self.first_beat.append((self.cycle, beat[3]))
                        if self.on_first:
                            self.on_first(beat[3])
                    beat[2] += 1
                    if beat[2] == len(beat[1]):
                        self.last_beat.append((self.cycle, beat[3]))
                        if self.on_last:
                            self.on_last(beat[3])
                        self.rq.pop(0)
            if int(d.rd_req_valid.value) and rq_ready:
                addr, ln = int(d.rd_req_addr.value), int(d.rd_req_len.value)
                try:
                    data = self.mem.read(addr, 8 * (ln + 1))
                except AssertionError as e:
                    self.err("poison: %s" % e)
                    data = bytes(8 * (ln + 1))
                bl = [int.from_bytes(data[8 * i:8 * i + 8], "little") for i in range(ln + 1)]
                self.rq.append([self.cycle + 1 + self.r.randint(*self.lat), bl, 0, addr])
                self.reads.append((self.cycle, addr))
                self.max_seen_out = max(self.max_seen_out, len(self.rq))
            if not self.has_wr:
                continue
            if int(d.wr_req_valid.value) and wq_ready:
                self.wq.append([int(d.wr_req_addr.value), int(d.wr_req_len.value) + 1, bytearray()])
            if int(d.wr_valid.value) and w_ready:
                if not self.wq:
                    self.err("write data before its request")
                else:
                    w = self.wq[0]
                    w[2] += int(d.wr_data.value).to_bytes(8, "little")
                    last = len(w[2]) == 8 * w[1]
                    if int(d.wr_last.value) != int(last):
                        self.err("wr_last wrong at beat %d of %#x" % (len(w[2]) // 8 - 1, w[0]))
                    if last:
                        self.mem.write(w[0], bytes(w[2]))
                        self.writes.append((self.cycle, w[0]))
                        self.wq.pop(0)
