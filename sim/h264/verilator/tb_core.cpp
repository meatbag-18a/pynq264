// Verilator testbench for rtl/h264/h264_core.v (new mode A core; Phase 6b
// R4, Track P phase 2: P slices). Drop-in for sim/hardh264/verilator/tb.cpp
// under sim/hardh264/regress.py --profile new.
//
// Usage: tb_core WIDTH HEIGHT NFRAMES QP FEEDDELAY in.yuv out.264 rec.yuv
//   WIDTH, HEIGHT: multiples of 16; WIDTH <= 1920 (the MB writer's
//   row-above context is sized for 120 MB columns), HEIGHT <= 2032 (7-bit
//   MB coordinates).
//   in.yuv: raw yuv420p, NFRAMES frames. out.264: Annex B slice NALs as
//   the core emits them (start code included), no SPS/PPS (the runner
//   prepends h264hdr.py --num-ref-frames 1 --deblocking-off).
//   rec.yuv: the core's reconstruction (s2_ipred rec_* port), each 4x4
//   block written at its MB position, one frame per `done`.
//   FEEDDELAY: idle cycles before every MB's first input beat.
//
// Per frame the bench drives the control registers of spec 4.4:
//   qp          QP (TB_QP_RANDOM=1: a random 0..51 per frame)
//   idr         frame % TB_IDR_INTERVAL == 0 (default 10; 1 = all IDR)
//   frame_num   0 at an IDR, then +1 mod 16 per frame (every frame is a
//               reference picture, nal_ref_idc 3; POC type 2 in the SPS,
//               so decode order = output order and nothing else is needed)
//   idr_pic_id  number of IDRs before this one, mod 2^16 (consecutive IDRs
//               differ, as 7.4.3 requires)
//   slice_type  P for every non-IDR frame (TB_P=0: I slices only)
//   ref_base / rec_base  ping-pong between two MB-tiled picture buffers of
//               the memory model: frame f writes REF[f mod 2] and reads
//               REF[(f + 1) mod 2] (refstore.AddrMap.bases)
//
// Reference store (spec 4.2): a memory model on both channels, after
// sim/h264/refmem.py: read requests accepted with < 4 outstanding (and
// TB_MEM_READY probability), data in order after a random latency
// (TB_MEM_LAT_MIN..MAX cycles, default 10..60) with random rd_valid gaps
// (TB_MEM_GAP, default 0.1); write requests / beats accepted with
// TB_MEM_READY probability (default 0.9); poison: reading a 384-B tile not
// written since the last IDR exits with code 4.
//
// Output lines (stdout):
//   FRAME n=<f> bytes=<NAL bytes> cycles=<start..done> clk2=<same> qp=<qp> idr=<0|1> p=<0|1>
//     clk2= repeats cycles= (the core has one clock) so regress.py's
//     clk2 parsing works unchanged; its "CLK2/MB" columns are cycles/MB.
//   STAT n=<f> bits=.. mbs=.. max_mb_cycles=.. (the core's status registers)
//   DONE frames=<n>
// Exit codes: 0 ok; 1 I/O; 2 usage; 3 watchdog (no pixel/NAL/recon
// transfer for 200k cycles, or the core's own watchdog dropped a frame);
// 4 checker errors (sim_n_err != 0) or a core error flag (framing,
// overflow); 5 reconstruction incomplete.
//
// Environment (all off by default):
//   TB_SEED=n          seed for the options below
//   TB_GAP_MAX=n       random idle cycles (0..n) before half of the input
//                      groups of 4 beats, a long stall (up to 50 n) before ~1 %
//   TB_BP=p            NAL back-pressure: nal_ready low with probability p
//                      (0..1) each cycle
//   TB_QP_RANDOM=1     random QP per frame
//   TB_IDR_INTERVAL=n  IDR period (default 10)
//   TB_WD_LIMIT=n      the core's wd_limit (default 150000; 0 = off)
//   TB_P=0             I slices only (default 1: non-IDR frames are P)
//   TB_MEM_LAT_MIN / TB_MEM_LAT_MAX / TB_MEM_GAP / TB_MEM_READY: memory model
//   TB_VERBOSE=1       a line per MB record into S3 (debug)

#include "Vh264_core.h"
#include "verilated.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <memory>
#include <random>
#include <vector>

namespace {

class Bench {
public:
	Bench(int w, int h, int qp, int feeddelay, FILE *out, FILE *rec)
		: W(w), H(h), mbw(w / 16), mbh(h / 16), qp_(qp), feeddelay(feeddelay), out(out), rec(rec),
		  yr(w * h), ur(w * h / 4), vr(w * h / 4) {
		m = std::make_unique<Vh264_core>();
		if (const char *e = getenv("TB_SEED")) rng.seed(strtoul(e, nullptr, 0));
		if (const char *e = getenv("TB_GAP_MAX")) gap_max = atoi(e);
		if (const char *e = getenv("TB_BP")) bp = atof(e);
		if (const char *e = getenv("TB_QP_RANDOM")) qp_random = atoi(e) != 0;
		if (const char *e = getenv("TB_IDR_INTERVAL")) idr_interval = atoi(e);
		if (const char *e = getenv("TB_WD_LIMIT")) wd_limit = strtoul(e, nullptr, 0);
		if (const char *e = getenv("TB_VERBOSE")) verbose = atoi(e) != 0;
		if (const char *e = getenv("TB_P")) p_slices = atoi(e) != 0;
		if (const char *e = getenv("TB_MEM_LAT_MIN")) lat_min = atoi(e);
		if (const char *e = getenv("TB_MEM_LAT_MAX")) lat_max = atoi(e);
		if (const char *e = getenv("TB_MEM_GAP")) mem_gap = atof(e);
		if (const char *e = getenv("TB_MEM_READY")) mem_ready = atof(e);
		if (lat_max < lat_min) lat_max = lat_min;
		if (idr_interval < 1) idr_interval = 1;
		frame_bytes = ((size_t)384 * mbw * mbh + 4095) / 4096 * 4096;
		mem.assign(2 * frame_bytes, 0);
		written.assign(2 * frame_bytes / 384 + 1, 0);
		m->clk = 0;
		m->rst = 1;
		m->start = 0;
		m->pix_valid = 0;
		m->nal_ready = 1;
		m->rd_req_ready = 0;
		m->rd_valid = 0;
		m->wr_req_ready = 0;
		m->wr_ready = 0;
		m->eval();
		for (int i = 0; i < 8; i++) tick();
		m->rst = 0;
		m->eval();
	}

	void encode_frame(const uint8_t *y, const uint8_t *u, const uint8_t *v, int f);
	void finish();

private:
	static constexpr uint64_t WATCHDOG = 200000;

	void tick() {
		m->clk = 1;
		m->eval();
		m->clk = 0;
		m->eval();
		cyc++;
	}
	// memory model: drive this cycle's ready / read data (before eval)
	void mem_drive();
	// ... and take the transfers the core makes at the coming edge (after eval)
	bool mem_sample();
	// one cycle with only the memory model active (waits)
	void idle_tick() {
		mem_drive();
		m->eval();
		if (mem_sample()) last_activity = cyc + 1;
		tick();
	}
	int gap() {
		if (gap_max <= 0) return 0;
		unsigned r = rng() % 100;
		if (r == 0) return rng() % (50 * gap_max + 1);
		if (r < 50) return rng() % (gap_max + 1);
		return 0;
	}
	bool coin(double p) { return p > 0 && std::uniform_real_distribution<double>(0, 1)(rng) < p; }
	void build_beats(const uint8_t *y, const uint8_t *u, const uint8_t *v);
	void rec_beat();
	void check_errors(const char *where);

	std::unique_ptr<Vh264_core> m;
	int W, H, mbw, mbh, qp_, feeddelay;
	FILE *out, *rec;
	std::mt19937 rng{1};
	int gap_max = 0;
	double bp = 0;
	bool qp_random = false, verbose = false;
	int idr_interval = 10;
	uint32_t wd_limit = 150000;
	uint64_t cyc = 0, last_activity = 0;
	int frame_num = 0, idr_count = 0;
	// input beats of the frame: {data, sof, eol}
	struct Beat { uint32_t d; bool sof, eol; };
	std::vector<Beat> beats;
	std::vector<uint8_t> yr, ur, vr;
	long rec_beats = 0;
	// reference store model
	bool p_slices = true;
	int lat_min = 10, lat_max = 60;
	double mem_gap = 0.1, mem_ready = 0.9;
	size_t frame_bytes = 0;
	std::vector<uint8_t> mem;
	std::vector<uint8_t> written;       // per 384-B tile: written since the last IDR
	struct Rd { uint64_t due; uint32_t addr; int beats, idx; };
	std::deque<Rd> rq;
	struct Wr { uint32_t addr; int beats, idx; };
	std::deque<Wr> wq;
	bool d_rd_req_ready = false, d_rd_valid = false, d_wr_req_ready = false, d_wr_ready = false;
	long rd_tiles = 0, wr_tiles = 0;
};

void Bench::mem_drive() {
	d_rd_req_ready = rq.size() < 4 && (mem_ready >= 1 || coin(mem_ready));
	d_rd_valid = !rq.empty() && cyc >= rq.front().due && !coin(mem_gap);
	m->rd_req_ready = d_rd_req_ready;
	m->rd_valid = d_rd_valid;
	if (d_rd_valid) {
		const Rd &r = rq.front();
		uint64_t d;
		memcpy(&d, &mem[r.addr + 8 * r.idx], 8);
		m->rd_data = d;
		m->rd_last = r.idx == r.beats - 1;
	} else {
		m->rd_last = 0;
	}
	d_wr_req_ready = mem_ready >= 1 || coin(mem_ready);
	d_wr_ready = mem_ready >= 1 || coin(mem_ready);
	m->wr_req_ready = d_wr_req_ready;
	m->wr_ready = d_wr_ready;
}

bool Bench::mem_sample() {
	bool act = false;
	if (d_rd_valid && m->rd_ready) {
		Rd &r = rq.front();
		if (++r.idx == r.beats) rq.pop_front();
		act = true;
	}
	if (m->rd_req_valid && d_rd_req_ready) {
		uint32_t a = m->rd_req_addr;
		int beats = m->rd_req_len + 1;
		if (a % 8 || (size_t)a + 8 * beats > mem.size()) {
			fprintf(stderr, "ERROR: read request out of range: %#x len %d\n", a, beats);
			exit(4);
		}
		for (uint32_t t = a / 384; t <= (a + 8 * beats - 1) / 384; t++)
			if (!written[t]) {
				fprintf(stderr, "ERROR: poison: read of tile %#x never written (cycle %llu)\n", t * 384,
				        (unsigned long long)cyc);
				exit(4);
			}
		std::uniform_int_distribution<int> lat(lat_min, lat_max);
		rq.push_back({cyc + 1 + lat(rng), a, beats, 0});
		rd_tiles++;
	}
	if (m->wr_valid && d_wr_ready) {
		if (wq.empty()) {
			fprintf(stderr, "ERROR: write data before its request\n");
			exit(4);
		}
		Wr &w = wq.front();
		uint64_t d = m->wr_data;
		memcpy(&mem[w.addr + 8 * w.idx], &d, 8);
		bool last = ++w.idx == w.beats;
		if ((bool)m->wr_last != last) {
			fprintf(stderr, "ERROR: wr_last wrong at beat %d of %#x\n", w.idx - 1, w.addr);
			exit(4);
		}
		if (last) {
			for (uint32_t t = w.addr / 384; t <= (w.addr + 8 * w.beats - 1) / 384; t++) written[t] = 1;
			wq.pop_front();
			wr_tiles++;
		}
		act = true;
	}
	if (m->wr_req_valid && d_wr_req_ready) {
		uint32_t a = m->wr_req_addr;
		int beats = m->wr_req_len + 1;
		if (a % 8 || (size_t)a + 8 * beats > mem.size()) {
			fprintf(stderr, "ERROR: write request out of range: %#x len %d\n", a, beats);
			exit(4);
		}
		wq.push_back({a, beats, 0});
	}
	return act;
}

static uint32_t pack(const uint8_t *p) {
	return p[0] | (p[1] << 8) | (p[2] << 16) | ((uint32_t)p[3] << 24);
}

// spec 4.1: per MB in raster MB order, 64 luma beats (16 rows x 4, raster
// inside the MB), 16 Cb (8 rows x 2), 16 Cr; leftmost sample in bits 7:0
void Bench::build_beats(const uint8_t *y, const uint8_t *u, const uint8_t *v) {
	beats.clear();
	int cw = W / 2;
	for (int my = 0; my < mbh; my++)
		for (int mx = 0; mx < mbw; mx++) {
			for (int r = 0; r < 16; r++)
				for (int i = 0; i < 4; i++)
					beats.push_back({pack(&y[(my * 16 + r) * W + mx * 16 + 4 * i]), false, false});
			for (const uint8_t *c : {u, v})
				for (int r = 0; r < 8; r++)
					for (int i = 0; i < 2; i++)
						beats.push_back({pack(&c[(my * 8 + r) * cw + mx * 8 + 4 * i]), false, false});
			if (mx == mbw - 1) beats.back().eol = true;
		}
	beats.front().sof = true;
}

void Bench::rec_beat() {
	int b = m->rec_blk, mx = m->rec_mbx, my = m->rec_mby;
	uint8_t s[16];
	for (int k = 0; k < 16; k++) s[k] = (m->rec_data[k / 4] >> (8 * (k % 4))) & 0xff;
	if (mx >= mbw || my >= mbh || b > 23) {
		fprintf(stderr, "ERROR: recon beat out of range: blk %d MB (%d,%d)\n", b, mx, my);
		exit(4);
	}
	if (b < 16) {
		int x0 = mx * 16 + 4 * (((b >> 2) & 1) << 1 | (b & 1));
		int y0 = my * 16 + 4 * (((b >> 3) & 1) << 1 | ((b >> 1) & 1));
		for (int k = 0; k < 16; k++) yr[(y0 + k / 4) * W + x0 + k % 4] = s[k];
	} else {
		int c = (b - 16) & 3;
		std::vector<uint8_t> &p = b < 20 ? ur : vr;
		int x0 = mx * 8 + 4 * (c & 1), y0 = my * 8 + 4 * (c >> 1);
		for (int k = 0; k < 16; k++) p[(y0 + k / 4) * (W / 2) + x0 + k % 4] = s[k];
	}
	rec_beats++;
}

void Bench::check_errors(const char *where) {
	if (m->sim_n_err) {
		fprintf(stderr, "ERROR: %u checker errors (%s)\n", (unsigned)m->sim_n_err, where);
		exit(4);
	}
}

void Bench::encode_frame(const uint8_t *yv, const uint8_t *uv, const uint8_t *vv, int f) {
	build_beats(yv, uv, vv);
	if (qp_random) qp_ = rng() % 52;
	bool idr = f % idr_interval == 0;
	if (idr) frame_num = 0;
	int idr_pic_id = idr ? idr_count++ : 0;
	bool p = p_slices && !idr;
	uint32_t ref_base = (uint32_t)(((f + 1) & 1) * frame_bytes), rec_base = (uint32_t)((f & 1) * frame_bytes);
	if (idr) std::fill(written.begin(), written.end(), 0);   // nothing before an IDR may be read

	// wait for idle, then one start pulse
	m->eval();
	while (m->busy) {
		idle_tick();
		if (cyc - last_activity > WATCHDOG) {
			fprintf(stderr, "WATCHDOG: core busy before frame %d at cycle %llu\n", f, (unsigned long long)cyc);
			exit(3);
		}
	}
	m->mb_width = mbw;
	m->mb_height = mbh;
	m->qp = qp_;
	m->slice_type = p;
	m->ref_base = ref_base;
	m->rec_base = rec_base;
	m->idr = idr;
	m->frame_num = frame_num & 15;
	m->idr_pic_id = idr_pic_id & 0xffff;
	m->wd_limit = wd_limit & 0xffffff;
	m->start = 1;
	idle_tick();
	m->start = 0;
	uint64_t t0 = cyc;
	last_activity = cyc;

	size_t bi = 0;          // next input beat
	int wait = feeddelay;   // idle cycles before the next beat
	long bytes = 0;
	rec_beats = 0;
	bool done = false;
	while (!done) {
		// inputs for this cycle
		bool pv = bi < beats.size() && wait == 0;
		m->pix_valid = pv;
		if (pv) {
			m->pix_data = beats[bi].d;
			m->pix_sof = beats[bi].sof;
			m->pix_eol = beats[bi].eol;
		}
		m->nal_ready = !coin(bp);
		mem_drive();
		m->eval();
		// transfers at this edge (sampled before it)
		bool pix_x = pv && m->pix_ready;
		bool nal_x = m->nal_valid && m->nal_ready;
		bool rec_x = m->rec_valid;      // a monitor of the recon blocks p_recwr takes
		bool mem_x = mem_sample();
		if (nal_x) {
			uint32_t d = m->nal_data;
			for (int k = 0; k < 4; k++)
				if (m->nal_keep >> k & 1) {
					fputc((d >> (8 * k)) & 0xff, out);
					bytes++;
				}
		}
		if (rec_x) rec_beat();
		bool dn = m->done;  // registered: a pulse after the edge that ended the frame
		tick();
		if (pix_x) {
			bi++;
			if (bi % 96 == 0) wait = feeddelay;
			if (bi % 4 == 0) wait += gap();
		} else if (wait > 0 && !pv) {
			wait--;
		}
		if (pix_x || nal_x || rec_x || mem_x) last_activity = cyc;
		if (dn) done = true;
		if (cyc - last_activity > WATCHDOG) {
			fprintf(stderr, "WATCHDOG: no input, NAL or recon transfer for %llu cycles at cycle %llu"
			        " (frame %d start %llu, beat %zu/%zu, %ld NAL bytes, %ld recon blocks): core hung\n",
			        (unsigned long long)WATCHDOG, (unsigned long long)cyc, f, (unsigned long long)t0,
			        bi, beats.size(), bytes, rec_beats);
			exit(3);
		}
	}
	uint64_t cycles = cyc - t0;
	if (m->st_dropped) {
		fprintf(stderr, "ERROR: frame %d dropped by the core (watchdog %d, framing %d)\n", f,
		        (int)m->err_watchdog, (int)m->err_framing);
		exit(m->err_watchdog ? 3 : 4);
	}
	if (m->err_framing || m->err_overflow || m->err_unsupported) {
		fprintf(stderr, "ERROR: frame %d: err_framing %d err_overflow %d err_unsupported %d\n", f,
		        (int)m->err_framing, (int)m->err_overflow, (int)m->err_unsupported);
		exit(4);
	}
	if (bi != beats.size() || rec_beats != (long)mbw * mbh * 24) {
		fprintf(stderr, "ERROR: frame %d: %zu/%zu input beats taken, %ld/%ld recon blocks\n", f, bi,
		        beats.size(), rec_beats, (long)mbw * mbh * 24);
		exit(5);
	}
	check_errors("frame end");
	fwrite(yr.data(), 1, yr.size(), rec);
	fwrite(ur.data(), 1, ur.size(), rec);
	fwrite(vr.data(), 1, vr.size(), rec);
	printf("FRAME n=%d bytes=%ld cycles=%llu clk2=%llu qp=%d idr=%d p=%d\n", f, bytes,
	       (unsigned long long)cycles, (unsigned long long)cycles, qp_, (int)idr, (int)p);
	printf("STAT n=%d bits=%u mbs=%u intra=%u skip=%u core_cycles=%u max_mb_cycles=%u\n", f,
	       (unsigned)m->st_bits, (unsigned)m->st_mb_count, (unsigned)m->st_intra_count,
	       (unsigned)m->st_skip_count, (unsigned)m->st_cycles, (unsigned)m->st_max_mb_cycles);
	fflush(stdout);
	frame_num = (frame_num + 1) & 15;
}

void Bench::finish() {
	m->pix_valid = 0;
	m->nal_ready = 1;
	for (int i = 0; i < 16; i++) {
		mem_drive();
		m->eval();
		if (m->nal_valid || m->rec_valid || m->rd_req_valid || m->wr_req_valid || m->wr_valid || !rq.empty()
		    || !wq.empty()) {
			fprintf(stderr, "ERROR: output or memory traffic after the last frame's done\n");
			exit(4);
		}
		mem_sample();
		tick();
	}
	check_errors("end");
	m->final();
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
	if (W <= 0 || H <= 0 || W % 16 || H % 16 || W > 1920 || H > 2032 || qp < 0 || qp > 51 || fd < 0) {
		fprintf(stderr, "bad WIDTH/HEIGHT/QP/FEEDDELAY\n");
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
	b.finish();
	printf("DONE frames=%d\n", n);
	fclose(out);
	fclose(rec);
	fclose(in);
	return 0;
}
