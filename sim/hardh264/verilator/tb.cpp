// Verilator testbench for rtl/h264/h264_intra_core.v (hardh264, intra only).
//
// Behaves like sim/hardh264/h264enc_tb.vhd, cycle for cycle: the input
// "process" below is a direct translation of the VHDL one, with VHDL
// signal semantics modelled explicitly:
//   - after `wait until rising_edge(CLK2)` a process sees the values from
//     just before the edge, and its assignments are sampled at the next edge;
//   - after `wait until X = '1'` it sees the values just after the edge that
//     changed X.
//
// Usage: tb WIDTH HEIGHT NFRAMES QP FEEDDELAY in.yuv out.264 rec.yuv
//   WIDTH, HEIGHT: multiples of 16. in.yuv: raw yuv420p, NFRAMES frames.
//   out.264: Annex B slice NALs, no SPS/PPS. rec.yuv: encoder reconstruction.
//
// Stress options (environment; all off by default, so normal runs are
// unchanged, cycle for cycle):
//   TB_SEED=n        seed for the options below
//   TB_GAP_MAX=n     random extra idle CLK2s (0..n) before half of the input
//                    bursts, and a long stall (up to 50 n) before ~1 % of them
//   TB_QP_RANDOM=1   a random QP 0..51 for every frame (printed per frame)

#include "Vh264_intra_core.h"
#include "verilated.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <random>
#include <vector>

namespace {

struct Outs {
	bool i4_readyi, cc_readyi, xbuf_done;
	bool tb_strobe, tb_done;
	uint8_t tb_byte;
	bool fbstrobe, fbcstrobe;
	uint32_t feedb;
};

class Bench {
public:
	Bench(int w, int h, int qp, int feeddelay, FILE *out, FILE *rec)
		: W(w), H(h), feeddelay(feeddelay), out(out), rec(rec),
		  yr(w * h), ur(w * h / 4), vr(w * h / 4) {
		m = std::make_unique<Vh264_intra_core>();
		m->CLK = 0; m->CLK2 = 0;
		m->NEWSLICE = 1; m->NEWLINE = 0; m->QP = qp; m->ALIGN_VALID = 0;
		m->INTRA4X4_STROBEI = 0; m->INTRA4X4_DATAI = 0;
		m->INTRA8X8CC_STROBEI = 0; m->INTRA8X8CC_DATAI = 0;
		m->eval();
		qp_ = qp;
		if (const char *e = getenv("TB_SEED")) rng.seed(strtoul(e, nullptr, 0));
		if (const char *e = getenv("TB_GAP_MAX")) gap_max = atoi(e);
		if (const char *e = getenv("TB_QP_RANDOM")) qp_random = atoi(e) != 0;
	}

	// extra idle CLK2s before an input burst (stress mode)
	int gap() {
		if (gap_max <= 0) return 0;
		unsigned r = rng() % 100;
		if (r == 0) return rng() % (50 * gap_max + 1);
		if (r < 50) return rng() % (gap_max + 1);
		return 0;
	}

	Outs outs() const {
		return Outs{(bool)m->INTRA4X4_READYI, (bool)m->INTRA8X8CC_READYI, (bool)m->XBUFFER_DONE,
		            (bool)m->TOBYTES_STROBE, (bool)m->TOBYTES_DONE, (uint8_t)m->TOBYTES_BYTE,
		            (bool)m->RECON_FBSTROBE, (bool)m->RECON_FBCSTROBE, (uint32_t)m->RECON_FEEDB};
	}

	// One CLK2 rising edge (and CLK toggling with it), then the falling edge.
	// The monitor processes sample the pre-edge values, as in VHDL.
	void edge() {
		Outs o = outs();
		bool clk_rises = !m->CLK;
		recon_monitor(o);
		if (clk_rises)
			output_monitor(o);
		m->CLK2 = 1;
		m->CLK = !m->CLK;
		m->eval();
		m->CLK2 = 0;
		m->eval();
		cyc2++;
		if (o.tb_strobe || o.fbstrobe || o.fbcstrobe)
			last_activity = cyc2;
		else if (cyc2 - last_activity > WATCHDOG) {
			fprintf(stderr, "WATCHDOG: no output or reconstruction for %llu CLK2 cycles at cycle %llu"
			        " (frame start %llu): encoder hung\n", (unsigned long long)WATCHDOG,
			        (unsigned long long)cyc2, (unsigned long long)frame_start);
			exit(3);
		}
	}

	// wait until rising_edge(CLK2): returns the view the process gets.
	Outs wait2() { Outs v = outs(); edge(); return v; }
	// wait until rising_edge(CLK)
	Outs wait1() {
		for (;;) {
			bool clk_rises = !m->CLK;
			Outs v = wait2();
			if (clk_rises) return v;
		}
	}
	// wait until xbuffer_DONE = '1' / tobytes_DONE = '1'
	Outs wait_xbuf_done() { for (;;) { edge(); Outs v = outs(); if (v.xbuf_done) return v; } }
	Outs wait_tobytes_done() { for (;;) { edge(); Outs v = outs(); if (v.tb_done) return v; } }

	void encode_frame(const uint8_t *y, const uint8_t *u, const uint8_t *v, int framenum);
	void flush(int n) { for (int i = 0; i < n; i++) wait1(); }

	uint64_t cyc2 = 0;
	uint64_t last_activity = 0;
	static constexpr uint64_t WATCHDOG = 200000;

private:
	static uint32_t pack(const uint8_t *p) {
		return p[0] | (p[1] << 8) | (p[2] << 16) | ((uint32_t)p[3] << 24);
	}
	void recon_monitor(const Outs &o);
	void output_monitor(const Outs &o);

	std::unique_ptr<Vh264_intra_core> m;
	int W, H, feeddelay, qp_;
	std::mt19937 rng{1};
	int gap_max = 0;
	bool qp_random = false;
	FILE *out, *rec;
	// recon process state
	std::vector<uint8_t> yr, ur, vr;
	int rx = 0, ry = 0, rcx = 0, rcy = 0, rcuv = 0;
	// output process state
	long count = 0;
	int out_frame = 0;
	bool startcode = true;
	uint64_t frame_start = 0;
};

void Bench::encode_frame(const uint8_t *yv, const uint8_t *uv, const uint8_t *vv, int framenum) {
	Outs view = wait2();
	long stall_rows = 0;
	frame_start = cyc2 - 1;	// VHDL: frame_start <= cyc2 at the resuming edge
	if (qp_random) {	// stress mode: new QP for this frame (the pipeline is idle here)
		qp_ = rng() % 52;
		m->QP = qp_;
	}
	m->NEWLINE = 1;
	m->NEWSLICE = 1;
	int x = 0, y = 0, cx = 0, cy = 0, cuv = 0;
	int crow_open = -1;	// HH-2: MB row whose chroma may be fed
	view = wait2();
	while (y < H || cy < H / 2) {
		if (m->NEWLINE) {	// the process reads its own driven value
			cx = 0;
			cy = cy - (cy % 8);
			cuv = 0;
		}
		if (view.i4_readyi && y < H) {
			for (int d = 0, n = feeddelay + gap(); d < n; d++) view = wait2();
			m->INTRA4X4_STROBEI = 1;
			m->NEWLINE = 0;
			crow_open = y / 16;
			m->NEWSLICE = 0;
			for (int j = 0; j < 2; j++) {
				for (int i = 0; i < 4; i++) {
					m->INTRA4X4_DATAI = pack(&yv[y * W + x]);
					view = wait2();
					x += 4;
				}
				x -= 16;
				y += 1;
			}
			m->INTRA4X4_STROBEI = 0;
			if (y % 16 == 0) {
				x += 16;
				y -= 16;
				if (x == W) {
					x = 0;
					y += 16;
					uint64_t t0 = cyc2;
					if (!view.xbuf_done) view = wait_xbuf_done();
					stall_rows += cyc2 - t0;
					m->NEWLINE = 1;
				}
			}
		}
		// HH-2: never feed chroma of a row before its NEWLINE (intra8x8cc needs
		// NEWLINE before the row's first STROBEI; the upstream feeder ran ahead
		// into the next row, which NEWLINE then aborted, leaving a stale DC)
		if (view.cc_readyi && cy < H / 2 && cy / 8 <= crow_open && !m->NEWLINE) {
			for (int d = 0, n = feeddelay + gap(); d < n; d++) view = wait2();
			m->INTRA8X8CC_STROBEI = 1;
			for (int j = 0; j < 4; j++) {
				for (int i = 0; i < 2; i++) {
					const uint8_t *p = (cuv == 0 ? uv : vv) + cy * (W / 2) + cx + i * 4;
					m->INTRA8X8CC_DATAI = pack(p);
					view = wait2();
				}
				cy += 1;
			}
			m->INTRA8X8CC_STROBEI = 0;
			if (cy % 8 == 0) {
				if (cuv == 0) {
					cy -= 8;
					cuv = 1;
				} else {
					cuv = 0;
					cy -= 8;
					cx += 8;
					if (cx == W / 2) {
						cx = 0;
						cy += 8;
					}
				}
			}
		}
		view = wait2();
	}
	uint64_t t0 = cyc2;
	if (!view.xbuf_done) view = wait_xbuf_done();
	for (int w = 0; w < 32; w++) view = wait1();
	view = wait1();
	m->ALIGN_VALID = 1;
	view = wait1();
	m->ALIGN_VALID = 0;
	view = wait1();
	if (!view.tb_done) view = wait_tobytes_done();
	printf("STALL frame=%d rowdrain_clk2=%ld taildrain_clk2=%llu\n", framenum, stall_rows,
	       (unsigned long long)(cyc2 - t0));
	fflush(stdout);
	view = wait1();
	view = wait1();
}

void Bench::recon_monitor(const Outs &o) {
	if (o.fbstrobe) {
		for (int b = 0; b < 4; b++) yr[ry * W + rx + b] = (o.feedb >> (8 * b)) & 0xff;
		ry++;
		if (ry % 4 == 0) {
			ry -= 4; rx += 4;
			if (rx % 8 == 0) {
				rx -= 8; ry += 4;
				if (ry % 8 == 0) {
					ry -= 8; rx += 8;
					if (rx % 16 == 0) {
						rx -= 16; ry += 8;
						if (ry % 16 == 0) {
							ry -= 16; rx += 16;
							if (rx == W) { rx = 0; ry += 16; }
						}
					}
				}
			}
		}
	}
	if (o.fbcstrobe) {
		std::vector<uint8_t> &c = rcuv == 0 ? ur : vr;
		for (int b = 0; b < 4; b++) c[rcy * (W / 2) + rcx + b] = (o.feedb >> (8 * b)) & 0xff;
		rcy++;
		if (rcy % 4 == 0) {
			rcy -= 4; rcx += 4;
			if (rcx % 8 == 0) {
				rcx -= 8; rcy += 4;
				if (rcy % 8 == 0) {
					rcy -= 8; rcuv++;
					if (rcuv == 2) {
						rcuv = 0; rcx += 8;
						if (rcx == W / 2) { rcx = 0; rcy += 8; }
					}
				}
			}
		}
	}
	if (ry == H && rcy == H / 2 && o.tb_done) {
		fwrite(yr.data(), 1, yr.size(), rec);
		fwrite(ur.data(), 1, ur.size(), rec);
		fwrite(vr.data(), 1, vr.size(), rec);
		rx = ry = rcx = rcy = rcuv = 0;
	}
}

void Bench::output_monitor(const Outs &o) {
	if (o.tb_strobe) {
		if (startcode) {
			static const uint8_t sc[4] = {0, 0, 0, 1};
			fwrite(sc, 1, 4, out);
			startcode = false;
		}
		fputc(o.tb_byte, out);
		count++;
	}
	if (o.tb_done) {
		printf("FRAME n=%d bytes=%ld clk2=%llu qp=%d\n", out_frame, count,
		       (unsigned long long)(cyc2 - frame_start), qp_);
		fflush(stdout);
		count = 0;
		out_frame++;
		startcode = true;
	}
}

}  // namespace

int main(int argc, char **argv) {
	Verilated::commandArgs(argc, argv);
	if (argc < 9) {
		fprintf(stderr, "usage: %s WIDTH HEIGHT NFRAMES QP FEEDDELAY in.yuv out.264 rec.yuv\n", argv[0]);
		return 2;
	}
	int W = atoi(argv[1]), H = atoi(argv[2]), n = atoi(argv[3]), qp = atoi(argv[4]);
	int fd = atoi(argv[5]);
	if (W % 16 || H % 16 || W > 2048 || qp < 0 || qp > 51) {
		fprintf(stderr, "bad WIDTH/HEIGHT/QP\n");
		return 2;
	}
	FILE *in = fopen(argv[6], "rb");
	FILE *out = fopen(argv[7], "wb");
	FILE *rec = fopen(argv[8], "wb");
	if (!in || !out || !rec) { perror("fopen"); return 1; }
	std::vector<uint8_t> frame(W * H * 3 / 2);
	Bench b(W, H, qp, fd, out, rec);
	for (int f = 0; f < n; f++) {
		if (fread(frame.data(), 1, frame.size(), in) != frame.size()) {
			fprintf(stderr, "short read at frame %d\n", f);
			return 1;
		}
		b.encode_frame(frame.data(), frame.data() + W * H, frame.data() + W * H * 5 / 4, f);
	}
	b.flush(8);
	printf("DONE frames=%d\n", n);
	fclose(out);
	fclose(rec);
	fclose(in);
	return 0;
}
