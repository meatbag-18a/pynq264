"""cocotb DDC bus models for the EDID proxy bench.

Monitor: an E-DDC EEPROM (0x50 + segment pointer 0x30) serving an EDID on
open-drain wires, edge driven; optional clock stretching after every SCL
fall. Source: a bit-banged I2C master (as in test_edid.py) reading the EDID
the board presents on HDMI IN."""
import cocotb
from cocotb.triggers import First, Timer


def level(sig):
    """Bus level; X/Z (before the first clock) reads as released (1)."""
    v = sig.value
    return int(v) if v.is_resolvable else 1


class Monitor:
    def __init__(self, scl, sda, scl_low, sda_low, edid=None, stretch_ns=0):
        self.scl, self.sda, self.scl_low, self.sda_low = scl, sda, scl_low, sda_low
        self.edid = edid
        self.stretch_ns = stretch_ns
        self.reads = 0                 # bytes read by the proxy
        self.segments = []             # segment pointer writes
        self.alive = True
        cocotb.start_soon(self.run())

    def stop(self):
        self.alive = False
        self.scl_low.value = 0
        self.sda_low.value = 0

    def byte(self, seg, off):
        i = seg * 256 + off
        return self.edid[i] if self.edid is not None and i < len(self.edid) else 0xff

    def drive(self, low):
        self.sda_low.value = 1 if low else 0

    async def run(self):
        st = "idle"
        n = sh = dev = rw = seg = off = 0
        cur = 0
        mack = False
        scl_p, sda_p = 1, 1
        rise_now = False
        while True:
            if not rise_now:
                await First(self.scl.value_change, self.sda.value_change)
            rise_now = False
            if not self.alive:
                return
            scl, sda = level(self.scl), level(self.sda)
            if scl and scl_p and sda != sda_p:
                if not sda:                                  # START / repeated START
                    st, n, sh = "addr", 0, 0
                else:                                        # STOP: segment pointer resets
                    st, seg = "idle", 0
                self.drive(False)
            elif scl and not scl_p:                          # SCL rise: sample
                if st in ("addr", "wdata"):
                    sh, n = ((sh << 1) | sda) & 0xff, n + 1
                elif st == "rack":
                    mack = sda == 0
            elif not scl and scl_p:                          # SCL fall: drive
                if st == "addr" and n == 8:
                    dev, rw = sh >> 1, sh & 1
                    if self.edid is not None and (dev == 0x50 or (dev == 0x30 and not rw)):
                        self.drive(True)
                        st = "aack"
                    else:
                        st = "idle"
                elif st == "aack":
                    if rw:
                        cur, n, st = self.byte(seg, off), 1, "rdata"
                        self.drive(not (cur >> 7) & 1)
                    else:
                        self.drive(False)
                        st, n, sh = "wdata", 0, 0
                elif st == "wdata" and n == 8:
                    self.drive(True)
                    st = "wack"
                    if dev == 0x30:
                        seg = sh
                        self.segments.append(sh)
                    else:
                        off = sh
                elif st == "wack":
                    self.drive(False)
                    st, n, sh = "wdata", 0, 0
                elif st == "rdata":
                    if n == 8:
                        self.drive(False)
                        st = "rack"
                        off = (off + 1) & 0xff
                        self.reads += 1
                    else:
                        self.drive(not (cur >> (7 - n)) & 1)
                        n += 1
                elif st == "rack":
                    if mack:
                        cur, n, st = self.byte(seg, off), 1, "rdata"
                        self.drive(not (cur >> 7) & 1)
                    else:
                        self.drive(False)
                        st = "idle"
                if self.stretch_ns and st != "idle":
                    self.scl_low.value = 1
                    await Timer(self.stretch_ns, unit="ns")
                    self.scl_low.value = 0
                    await Timer(1, unit="ns")
                    # SCL may have risen the moment we let go (master waiting): handle that rise now
                    scl_p, sda_p = 0, level(self.sda)
                    rise_now = level(self.scl) == 1
                    continue
            scl_p, sda_p = scl, sda


class Source:
    """I2C master on the board's HDMI IN DDC (edid_i2c), like a PC's GPU."""
    HALF = 203   # ns (not a multiple of the 8 ns clock: no writes on clock edges)

    def __init__(self, scl, sda, sda_low):
        self.scl_sig, self.sda_sig, self.sda_low = scl, sda, sda_low
        self.scl, self.sda_m = 1, 1
        self.alive = True
        cocotb.start_soon(self.keep_driving())

    def stop(self):
        self.alive = False

    def low(self):
        v = self.sda_low.value
        return v.is_resolvable and int(v) == 1

    def sda(self):
        return int(self.sda_m and not self.low())

    def drive(self):
        self.scl_sig.value = self.scl
        self.sda_sig.value = self.sda()

    async def keep_driving(self):
        while self.alive:
            self.drive()
            await Timer(20, unit="ns")

    async def set(self, scl=None, sda=None):
        if scl is not None:
            self.scl = scl
        if sda is not None:
            self.sda_m = sda
        self.drive()
        await Timer(self.HALF, unit="ns")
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
        return await self.read_bit() == 0

    async def read_byte(self, ack):
        v = 0
        for _ in range(8):
            v = (v << 1) | await self.read_bit()
        await self.write_bit(0 if ack else 1)
        return v

    async def read_edid(self, n=256):
        """E-DDC read: segment 0, offset 0, n bytes."""
        await self.start()
        assert await self.write_byte(0x60), "segment pointer NACK"
        assert await self.write_byte(0x00)
        await self.start()
        assert await self.write_byte(0xA0), "address NACK"
        assert await self.write_byte(0x00), "offset NACK"
        await self.start()
        assert await self.write_byte(0xA1)
        data = bytes([await self.read_byte(ack=(i < n - 1)) for i in range(n)])
        await self.stop()
        return data
