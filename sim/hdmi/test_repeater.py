"""Phase 3 repeater, serial in to serial out: after lock, every bit on the
three output lanes equals the source's bit stream (data islands
included); the clock lane carries 0000011111; before lock, after the
input is cut and while re-locking, the output is blanking control tokens;
it re-locks without a reset and is bit-exact again. The capture tap
decodes the raster; no symbol errors are counted.

lock_glitch: with rx_rst_ctrl's lockf (drop-out fix F2) RX MMCM LOCKED glitches of 2 ns
and 1 us reset nothing: s_valid stays high, the clock lane never stops and the output is
bit-exact across them; with lockf = 0 (the old reset) the same glitch blanks and re-locks."""
import cocotb
from cocotb.triggers import RisingEdge, ReadOnly, Timer

from clocks import BIT_PS, run_clocks

HT, VT = 152, 13
CTRL00 = 0b1101010100


async def sample_serial(dut, nwords):
    """Sample the four output lanes at bit centres for nwords pixel clocks,
    aligned to clk_x1; also record source and repeater symbols."""
    await RisingEdge(dut.clk_x1)
    await Timer(BIT_PS // 2, unit="ps")
    bits = [[], [], [], []]
    src, rep = [], []
    for w in range(nwords):
        for b in range(10):
            d = int(dut.out_d.value)
            for i in range(3):
                bits[i].append((d >> i) & 1)
            bits[3].append(int(dut.out_clk.value))
            if b == 0:
                src.append((int(dut.q0.value), int(dut.q1.value), int(dut.q2.value)))
                rep.append((int(dut.t0.value), int(dut.t1.value), int(dut.t2.value)))
            await Timer(BIT_PS, unit="ps")
    return bits, src, rep


def bitstream(words, lane):
    return "".join(format(w[lane], "010b")[::-1] for w in words)


def check_bit_exact(dut, bits, src, what):
    for lane in range(3):
        out = "".join(map(str, bits[lane]))
        ref = bitstream(src, lane)
        probe = ref[2000:2000 + 6000]
        pos = out.find(probe)
        assert pos >= 0, f"{what}: lane {lane} output does not carry the source bit stream"
        # everything from there to the end must match
        start = 2000 - pos
        n = 0
        for k in range(pos, len(out)):
            if start + k >= len(ref):
                break
            assert out[k] == ref[start + k], f"{what}: lane {lane} bit {k} differs"
            n += 1
        dut._log.info("%s: lane %d: %d output bits equal the source (latency %d bits)", what, lane, n, -start)
    clk = "".join(map(str, bits[3]))
    assert "0000011111" * 20 in clk or "1111100000" * 20 in clk[5:], "clock lane pattern"


@cocotb.test()
async def repeater_bit_exact(dut):
    cocotb.start_soon(run_clocks(dut.clk_x1, dut.clk_x5))
    dut.cut.value = 0
    dut.locked_raw.value = 1
    dut.lockf.value = 0
    dut.txsplit.value = 0
    dut.rst.value = 1
    # 16 clocks: the source and the receive side (rx_rst_ctrl's reset_sync, 16 clocks from
    # configuration) leave reset together, as in the bench before rx_rst_ctrl. With the
    # receive side starting 8 clocks after the source, lanes 0/1 lock and unlock repeatedly
    # in this bench (WIN_LOG2 = 8 windows); noted in docs/phases/03-dropout-survey.md §8.
    for _ in range(16):
        await RisingEdge(dut.clk_x1)
    dut.rst.value = 0
    # before lock: blanking control tokens
    for _ in range(100):
        await RisingEdge(dut.clk_x1)
    await ReadOnly()
    assert (int(dut.t0.value), int(dut.t1.value), int(dut.t2.value)) == (CTRL00,) * 3
    for i in range(60000):
        await RisingEdge(dut.clk_x1)
        if int(dut.s_valid.value):
            break
    assert int(dut.s_valid.value), "repeater never locked"
    dut._log.info("locked after %d clocks", i)
    for _ in range(HT * VT):
        await RisingEdge(dut.clk_x1)
    bits, src, rep = await sample_serial(dut, 3 * HT * VT)
    check_bit_exact(dut, bits, src, "first lock")
    await ReadOnly()
    assert int(dut.h_total.value) == HT and int(dut.v_total.value) == VT
    assert int(dut.h_active.value) == 32 and int(dut.v_active.value) == 6
    assert int(dut.err_invalid.value) == 0 and int(dut.err_disp.value) == 0

    # source unplugged: lanes stuck; repeater must fall back to blanking
    await RisingEdge(dut.clk_x1)
    dut.cut.value = 1
    for i in range(3000):
        await RisingEdge(dut.clk_x1)
        if not int(dut.s_valid.value):
            break
    assert not int(dut.s_valid.value), "still 'locked' with no input"
    await RisingEdge(dut.clk_x1)
    await RisingEdge(dut.clk_x1)
    await ReadOnly()
    assert (int(dut.t0.value), int(dut.t1.value), int(dut.t2.value)) == (CTRL00,) * 3
    dut._log.info("input cut: unlocked after %d clocks, output is blanking", i)

    # source back: re-lock without reset, bit-exact again
    await RisingEdge(dut.clk_x1)
    dut.cut.value = 0
    for i in range(60000):
        await RisingEdge(dut.clk_x1)
        if int(dut.s_valid.value):
            break
    assert int(dut.s_valid.value), "no re-lock"
    dut._log.info("re-locked %d clocks after the input returned", i)
    for _ in range(HT * VT):
        await RisingEdge(dut.clk_x1)
    bits, src, rep = await sample_serial(dut, 2 * HT * VT)
    check_bit_exact(dut, bits, src, "after re-lock")


@cocotb.test()
async def lock_glitch(dut):
    cocotb.start_soon(run_clocks(dut.clk_x1, dut.clk_x5))
    dut.cut.value = 0
    dut.locked_raw.value = 1
    dut.lockf.value = 1
    dut.txsplit.value = 1
    dut.rst.value = 1
    for _ in range(16):
        await RisingEdge(dut.clk_x1)
    dut.rst.value = 0
    for i in range(60000):
        await RisingEdge(dut.clk_x1)
        if int(dut.s_valid.value):
            break
    assert int(dut.s_valid.value), "repeater never locked"
    for _ in range(HT * VT):
        await RisingEdge(dut.clk_x1)
    fell = []

    async def watch():
        while True:
            await RisingEdge(dut.clk_x1)
            if not int(dut.s_valid.value):
                fell.append(1)

    async def glitches():
        for ps in (2000, 1000000):
            await Timer(HT * VT * BIT_PS * 10 // 3, unit="ps")
            dut.locked_raw.value = 0
            await Timer(ps, unit="ps")
            dut.locked_raw.value = 1

    w = cocotb.start_soon(watch())
    cocotb.start_soon(glitches())
    bits, src, rep = await sample_serial(dut, 3 * HT * VT)
    check_bit_exact(dut, bits, src, "across LOCKED glitches (lockf)")
    assert not fell, "s_valid fell on a filtered LOCKED glitch"
    w.kill()
    # the old reset: the same glitch resets the receive side and the TX serialisers
    dut.lockf.value = 0
    dut.txsplit.value = 0
    await RisingEdge(dut.clk_x1)
    dut.locked_raw.value = 0
    await Timer(2000, unit="ps")
    dut.locked_raw.value = 1
    for _ in range(4):
        await RisingEdge(dut.clk_x1)
    await ReadOnly()
    assert not int(dut.s_valid.value), "lockf = 0: a LOCKED glitch must reset the receiver (old behaviour)"
