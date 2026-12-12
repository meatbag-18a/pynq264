"""Diagnostic for the rx_chain bench (not part of the default run): dumps
lane 0's raw bits and every lane's eye-scan map after the first scan.
    BENCH_MODULE=test_rx_debug sim/hdmi/run.py rx_chain
"""
import cocotb
from cocotb.triggers import RisingEdge, ReadOnly
from test_rx_chain import reset
import hdmi_model as m


@cocotb.test()
async def dump_scan(dut):
    await reset(dut)
    for i in range(400):
        await RisingEdge(dut.clk_x1)
    # raw words of lane 0 at the current tap, and the tx symbols
    tx, raw = [], []
    for i in range(300):
        await RisingEdge(dut.clk_x1)
        await ReadOnly()
        tx.append(int(dut.q0.value))
        raw.append(int(dut.ln[0].is_.q.value) if hasattr(dut.ln[0], "is_") else int(dut.ln[0].al.raw.value))
    bits_tx = "".join(format(w, "010b")[::-1] for w in tx)
    bits_rx = "".join(format(w, "010b")[::-1] for w in raw)
    dut._log.info("tap %s", dut.ln[0].al.dly_tap.value)
    dut._log.info("tx %s", bits_tx[:200])
    dut._log.info("rx %s", bits_rx[:200])
    pos = bits_rx.find(bits_tx[400:700])
    dut._log.info("tx bits found in rx at %d", pos)
    for i in range(9300):
        await RisingEdge(dut.clk_x1)
    for ln in range(3):
        # eye map: LUT-RAM gm[tap], bit = offset
        rows = [int(dut.ln[ln].al.gm[t].value) for t in range(32)]
        dut._log.info("lane %d\n%s", ln, "\n".join(
            f"off{o}: " + "".join(str((rows[t] >> o) & 1) for t in range(32)) for o in range(10)))
