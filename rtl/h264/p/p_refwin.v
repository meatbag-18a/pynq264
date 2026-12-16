// p_refwin: reference window cache, refill controller and aligner (Phase 6b
// Track P, P1; docs/h264-pframes.md P1, docs/h264-core.md §2, §4.2, D6/D7).
// Reference model: sim/h264/models/refstore.py (WindowCache, refill_order,
// first_user, last_user, luma_bank, chroma_bank). Bench:
// sim/h264/test_p_refwin.py (run.py p_refwin, harness tb/refwin_tb.v).
//
// Storage: 3 MB-row slots (reference MB row r' in slot r' mod 3).
//   luma   4 row banks (line mod 4) x 3 column banks (8-px word mod 3),
//          64 bit, word address ((line mod 48) >> 2) * wpl + word / 3,
//          wpl = ceil(2 mb_width / 3) (1080p: 960 words = 2 BRAM36 per bank,
//          24 in all);
//   chroma 2 components x 2 column banks (word mod 2), 64 bit, word address
//          {line mod 24, word >> 1} (stride 64 words: no multiplier; 1,536
//          words = 3 BRAM36 per bank, 12 in all, as refstore.chroma_bank).
//
// Abort (frame dropped by the core): no new requests; a request already
// offered completes and every outstanding tile is received (written into
// the cache, unused); busy until then. The next start resets everything.
//
// Refill (P pictures only; `start` latches the frame registers and resets
// the pointers): tiles in refstore.refill_order (MB rows 0 and 1 column-
// interleaved, then raster), one 384-B read per tile (rd_req_len = 47), at
// most MAX_OUT outstanding. Tile (c, r >= 3) overwrites (c, r - 3) and is
// requested only once S1 has finished last_user(c, r - 3) = (min(c + 2,
// mbw - 1), r - 2). Beats go straight into the cache (rd_ready = 1, no
// refill FIFO); a tile is valid once its last beat is written. There is no
// lead limit beyond the overwrite rule and MAX_OUT.
//
// S1 progress: s1_done pulses once per finished MB (raster order from 0
// after start). win_ok: every tile with first_user <= the next MB has
// arrived (S1 may start it); a function of registers only, so it already
// refers to the next MB in the cycle after s1_done.
//
// Read ports (independent banks, both usable every cycle, no back-pressure,
// fixed latency LAT = 7: request at edge e, *_valid high after edge e + 6
// with the tag):
//   luma   4 lines x 16 px at integer (ly_x, ly_y); with EVEN = 1 (default,
//          v1: even MVs) x and y must be even, EVEN = 0 takes any integer.
//          Picture coordinates, the whole 4 x 16 block inside the picture
//          and inside the window of the current MB (v1 does not clamp at
//          picture edges, docs/h264-pframes.md P1).
//          Pipeline: in reg -> divmod3 / slot -> bank addresses -> BRAM ->
//          BRAM out reg -> per-bank circular byte rotation by x mod 8 ->
//          row select and whole-word rotation by the column bank.
//          Rows come out in row-bank order (ROWBANK = 1, the default, or
//          ODDX = 1): output row j is the picture line with line mod 4 = j,
//          i.e. block row (j - y) mod 4; ly_rot = y mod 4 and ly_rot_rep
//          (per j, (j - y) mod 4) go out with the data, so the users
//          rotate by address (p_me's current-MB store, p_mc's buffer
//          write) and the aligner needs no row rotation: stage 6 is a
//          3-way word select. With ODDX = 1 (odd integer MVs, task Q2;
//          docs/todo-q2-odd-mv.md) x and y are any integer and stage 6
//          also selects by x mod 2 (6 ways; the general EVEN = 0 aligner
//          with ROWBANK = 0 is +2,400 LUTs). ROWBANK = 0 keeps the rows
//          in block order (the aligner rotates them; ly_rot = 0).
//   chroma 8 px of one line of one component at integer (c_x, c_y); with
//          ODDX = 1 a 9th sample (c_data[71:64]) for the bilinear filter.
//
// BUG (broken variants for the bench self-test): 1 no overwrite rule,
// 2 win_ok while the tile whose first user is the next MB is missing, 3 word rotation wrong when word mod 3 = 2,
// 4 tile valid at its first beat, 5 one fanout copy of the byte rotation (row bank 2, word 1) wrong,
// 6 one copy of ly_tag_out[1:0] in ly_tag_rep wrong, 7 one copy in ly_rot_rep wrong.
`timescale 1ps / 1ps
module p_refwin #(
    parameter TW      = 8,
    parameter LDEPTH  = 1024,
    parameter CDEPTH  = 1536,
    parameter MAX_OUT = 4,
    parameter EVEN    = 1,          // luma reads at even x and y only (v1); 0: any integer
    parameter ODDX    = 0,          // 1: any integer x and y, rows in row-bank order (overrides EVEN)
    parameter ROWBANK = 1,          // 1: rows in row-bank order + ly_rot (the users rotate by address);
                                    // 0: rows in block order, ly_rot = 0 (the aligner rotates; EVEN = 0 or 1)
    parameter BUG     = 0
) (
    input              clk,
    input              rst,
    // frame
    input              start,          // P picture start: latch, reset pointers
    input              abort,          // frame aborted: no new requests, in-flight reads drain
    input      [6:0]   mb_width,
    input      [6:0]   mb_height,
    input      [31:0]  ref_base,
    output             busy,           // refill not finished (requests or data pending)
    // S1 progress
    output             win_ok,
    input              s1_done,
    // reference store read channel (spec §4.2)
    output reg         rd_req_valid,
    input              rd_req_ready,
    output reg [31:0]  rd_req_addr,
    output     [5:0]   rd_req_len,
    input              rd_valid,
    output             rd_ready,
    input      [63:0]  rd_data,
    input              rd_last,
    // luma read: 4 x 16 px at (x, y)
    input              ly_req,
    input      [10:0]  ly_x,
    input      [10:0]  ly_y,
    input      [TW-1:0] ly_tag,
    output reg         ly_valid,
    output reg [511:0] ly_data,        // sample 16 r + c at [8 (16 r + c) +: 8]
    output reg [TW-1:0] ly_tag_out,
    output     [7:0]   ly_tag_rep,      // 4 copies of ly_tag_out[1:0] (fanout: p_me's current-MB banks)
    output     [1:0]   ly_rot,          // ROWBANK / ODDX: y mod 4 of the read (output row j = block row (j - y) mod 4)
    output     [7:0]   ly_rot_rep,      // ROWBANK / ODDX: (j - y) mod 4 for row bank j at [2j +: 2]
    // chroma read: 8 px of one line
    input              c_req,
    input              c_comp,         // 0 Cb, 1 Cr
    input      [9:0]   c_x,
    input      [9:0]   c_y,
    input      [TW-1:0] c_tag,
    output reg         c_valid,
    output reg [63+8*ODDX:0] c_data,   // leftmost sample in bits 7:0
    output reg [TW-1:0] c_tag_out
);
    // q = v / 3 for v < 512, as (v * 171) >> 9
    function [7:0] div3; input [8:0] v; reg [17:0] p; begin p = v * 9'd171; div3 = p[16:9]; end endfunction
    // the same as tables of a 7-bit input (LUTs, no multiplier: yosys put the multiplies of
    // wpl and ctr3 on DSP48E1s without registers, which took no floorplan region label and were
    // placed far away, cp29-cp31): wpl_of(w) = ceil(2 w / 3), mod3_7(v) = v mod 3
    function [6:0] wpl_of; input [6:0] w; integer i;
        begin wpl_of = 7'd0; for (i = 0; i < 128; i = i + 1) if (w == i) wpl_of = (2 * i + 2) / 3; end endfunction
    function [1:0] mod3_7; input [6:0] v; integer i;
        begin mod3_7 = 2'd0; for (i = 0; i < 128; i = i + 1) if (v == i) mod3_7 = i % 3; end endfunction

    assign rd_req_len = 6'd47;
    assign rd_ready = 1'b1;

    // ================================================================ frame
    reg  [6:0]  fw, fh;
    reg  [6:0]  wpl;                // ceil(2 mbw / 3)
    reg  [16:0] stride;             // 384 mbw
    always @(posedge clk)
        if (start) begin
            fw <= mb_width;
            fh <= mb_height;
            stride <= {mb_width, 8'd0} + {1'b0, mb_width, 7'd0};
        end
    // wpl from the local fw, one clock after start (first use: refill data or a luma read,
    // both many clocks after start)
    always @(posedge clk)
        wpl <= wpl_of(fw);

    // ================================================================ tile order
    // next tile of refstore.refill_order after (c, r); slot = r mod 3
    function [16:0] nxt;            // {end, slot[1:0], r[6:0], c[6:0]}
        input [6:0] c, r;
        input [1:0] sl;
        input [6:0] w, h;
        reg   [1:0] sl1;
        begin
            sl1 = (sl == 2'd2) ? 2'd0 : sl + 2'd1;
            if (r == 7'd0 && h > 7'd1)
                nxt = {1'b0, 2'd1, 7'd1, c};
            else if (r <= 7'd1 && c + 7'd1 < w)
                nxt = {1'b0, 2'd0, 7'd0, c + 7'd1};
            else if (r <= 7'd1)
                nxt = {h <= 7'd2, 2'd2, 7'd2, 7'd0};
            else if (c + 7'd1 < w)
                nxt = {1'b0, sl, r, c + 7'd1};
            else
                nxt = {r + 7'd1 == h, sl1, r + 7'd1, 7'd0};
        end
    endfunction

    // S1 position: next MB to finish (nx, ny)
    reg  [6:0]  nx, ny;
    always @(posedge clk)
        if (start) begin
            nx <= 7'd0; ny <= 7'd0;
        end else if (s1_done) begin
            if (nx + 7'd1 == fw) begin nx <= 7'd0; ny <= ny + 7'd1; end
            else nx <= nx + 7'd1;
        end

    // ---------------------------------------------------------------- requests
    reg  [6:0]  qc, qr;             // next tile to request
    reg  [1:0]  qs;
    reg         q_end;              // all requested
    reg  [31:0] q_ra;               // address of (qc, 0) during the interleaved rows
    reg  [2:0]  n_out;              // requested, not completely written
    wire [16:0] q_nx = nxt(qc, qr, qs, fw, fh);
    wire [6:0]  lu_c = (qc + 7'd2 < fw) ? qc + 7'd2 : fw - 7'd1;
    wire [6:0]  lu_r = qr - 7'd2;
    wire        ow_ok = qr < 7'd3 || BUG == 1 || lu_r < ny || (lu_r == ny && lu_c < nx);
    wire        req_x = rd_req_valid && rd_req_ready;
    wire        tile_done;
    reg         active;
    reg         ab;                 // aborted: draining

    // request-order FIFO: {slot, c} per outstanding tile
    reg  [8:0]  of [0:MAX_OUT-1];
    reg  [2:0]  of_wp, of_rp;

    always @(posedge clk) begin
        if (rst) begin
            rd_req_valid <= 1'b0;
            active <= 1'b0;
            q_end <= 1'b1;
            n_out <= 3'd0;
            of_wp <= 3'd0;
            ab <= 1'b0;
        end else if (start) begin
            ab <= 1'b0;
            rd_req_valid <= 1'b0;
            active <= 1'b1;
            qc <= 7'd0; qr <= 7'd0; qs <= 2'd0;
            q_end <= 1'b0;
            q_ra <= ref_base;
            rd_req_addr <= ref_base;
            n_out <= 3'd0;
            of_wp <= 3'd0;
        end else begin
            if (!rd_req_valid && !q_end && ow_ok && n_out + (tile_done ? 3'd0 : 3'd1) <= MAX_OUT) begin
                rd_req_valid <= 1'b1;
                of[of_wp[1:0] % MAX_OUT] <= {qs, qc};
            end
            if (req_x) begin
                rd_req_valid <= 1'b0;
                of_wp <= (of_wp + 3'd1) % MAX_OUT;
                {q_end, qs, qr, qc} <= q_nx;
                // address of the next tile
                if (qr == 7'd0 && fh > 7'd1)
                    rd_req_addr <= q_ra + stride;           // (c, 1)
                else if (qr <= 7'd1 && qc + 7'd1 < fw) begin
                    rd_req_addr <= q_ra + 32'd384;          // (c + 1, 0)
                    q_ra <= q_ra + 32'd384;
                end else
                    rd_req_addr <= rd_req_addr + 32'd384;   // raster
            end
            n_out <= n_out + (req_x ? 3'd1 : 3'd0) - (tile_done ? 3'd1 : 3'd0);
            // abort: a pending request still completes (valid/ready), then no more
            if (abort) ab <= 1'b1;
            if (abort || ab) q_end <= 1'b1;
        end
    end

    // ---------------------------------------------------------------- data -> cache
    reg  [5:0]  beat;
    reg  [8:0]  cur;                // {slot, c} of the tile being received
    always @(posedge clk) begin
        if (rst || start) begin
            beat <= 6'd0;
            of_rp <= 3'd0;
        end else if (rd_valid) begin
            beat <= rd_last ? 6'd0 : beat + 6'd1;
            if (rd_last) of_rp <= (of_rp + 3'd1) % MAX_OUT;
        end
    end
    wire [8:0]  tinfo = (beat == 6'd0) ? of[of_rp[1:0] % MAX_OUT] : cur;
    always @(posedge clk) if (rd_valid && beat == 6'd0) cur <= tinfo;

    // write stage 1: decode
    reg         w1_v, w1_last, w1_luma, w1_cr;
    reg  [63:0] w1_d;
    reg  [5:0]  w1_b;
    reg  [1:0]  w1_s;
    reg  [7:0]  w1_q;               // (2c + (b & 1)) / 3
    reg  [1:0]  w1_m;               // (2c + (b & 1)) mod 3
    reg  [6:0]  w1_c;
    wire [7:0]  wq = {tinfo[6:0], rd_valid ? beat[0] : 1'b0};
    wire [7:0]  wq3 = div3({1'b0, wq});
    always @(posedge clk) begin
        w1_v <= !rst && !start && rd_valid;
        w1_last <= rd_valid && rd_last;
        w1_d <= rd_data;
        w1_b <= beat;
        w1_s <= tinfo[8:7];
        w1_c <= tinfo[6:0];
        w1_luma <= beat < 6'd32;
        w1_cr <= beat >= 6'd40;
        w1_q <= wq3;
        w1_m <= wq - {wq3[6:0], 1'b0} - wq3;
    end
    // write stage 2: bank address (luma row bank j = line & 3 = (b >> 1) & 3,
    // column bank k = w1_m; chroma bank k = word & 1) and data, below
    reg         w2_v, w2_last;
    wire [3:0]  w1_lq = {w1_s, w1_b[4:3]};      // (line mod 48) >> 2 = 4 slot + (b >> 3)
    wire [4:0]  w1_cl = {w1_s, 3'd0} + w1_b[2:0];   // chroma line mod 24 = 8 slot + row
    always @(posedge clk) begin
        w2_v <= !rst && !start && w1_v;
        w2_last <= w1_last;
    end
    assign tile_done = (BUG == 4) ? (w1_v && w1_b == 6'd0) : (w2_v && w2_last);
    // Per bank, its write enable, registered (= w2_v and the bank decode
    // below); per bank group (luma row bank j: 3 banks, 6 BRAM36; chroma
    // component: 2 banks, 6 BRAM36) a copy of the data and address, so each
    // group's BRAM inputs come from nearby flip-flops (w2_a / w2_d spanned
    // the die to every BRAM column in P&R run 4; closure step 3)
    reg  [15:0] w2_we;              // luma bank 3j + k at [3j + k], chroma 2 comp + k at [12 + ...]
    integer jw;
    always @(posedge clk)
        for (jw = 0; jw < 16; jw = jw + 1)
            w2_we[jw] <= !rst && !start && w1_v
                         && (jw < 12 ? w1_luma && w1_b[2:1] == jw / 3 && w1_m == jw % 3
                                     : !w1_luma && w1_cr == (jw - 12) / 2 && w1_c[0] == (jw - 12) % 2);
    wire [6*75-1:0] w2_ad;          // group g: {address, data} at [75g +: 75]
    p_refwin_rep #(.W(75), .N(6)) u_w2rep (
        .clk(clk),
        .d({w1_luma ? w1_lq * wpl + w1_q : {w1_cl, w1_c[6:1]}, w1_d}),
        .q(w2_ad));

    // ---------------------------------------------------------------- arrival pointer, win_ok
    reg  [6:0]  ac, ar;             // next tile to arrive
    reg  [1:0]  as_;
    reg         a_end;
    wire [16:0] a_nx = nxt(ac, ar, as_, fw, fh);
    wire [6:0]  fu_x = (ac > 7'd2) ? ac - 7'd2 : 7'd0;
    wire [6:0]  fu_y = (ar > 7'd1) ? ar - 7'd1 : 7'd0;
    // next MB to start = (nx, ny)
    wire [6:0]  sx = nx, sy = ny;
    always @(posedge clk) begin
        if (rst) begin
            a_end <= 1'b1;
        end else if (start) begin
            ac <= 7'd0; ar <= 7'd0; as_ <= 2'd0;
            a_end <= 1'b0;
        end else if (tile_done)
            {a_end, as_, ar, ac} <= a_nx;
    end
    // from registers only (a few comparators): valid in the cycle after s1_done
    assign win_ok = a_end || fu_y > sy || (fu_y == sy && (fu_x > sx || (BUG == 2 && fu_x == sx)));
    assign busy = active && (ab ? (n_out != 3'd0 || rd_req_valid) : !a_end);

    // ================================================================ banks
    // luma bank (j, k) at index 3 j + k; chroma bank (comp, k) at 2 comp + k
    reg  [10:0] l_ra [0:11];
    reg  [10:0] c_ra [0:3];
    wire [63:0] l_q [0:11];
    wire [63:0] c_q [0:3];
    genvar gj;
    generate
        for (gj = 0; gj < 12; gj = gj + 1) begin : lb
            reg [63:0] m [0:LDEPTH-1];
            reg [63:0] q, q2;
            wire [74:0] ad = w2_ad[75 * (gj / 3) +: 75];
            always @(posedge clk) begin
                if (w2_we[gj]) m[ad[74:64]] <= ad[63:0];
                q <= m[l_ra[gj]];
                q2 <= q;
            end
            assign l_q[gj] = q2;
        end
        for (gj = 0; gj < 4; gj = gj + 1) begin : cb
            reg [63:0] m [0:CDEPTH-1];
            reg [63:0] q, q2;
            wire [74:0] ad = w2_ad[75 * (4 + gj / 2) +: 75];
            always @(posedge clk) begin
                if (w2_we[12 + gj]) m[ad[74:64]] <= ad[63:0];
                q <= m[c_ra[gj]];
                q2 <= q;
            end
            assign c_q[gj] = q2;
        end
    endgenerate

    // ================================================================ luma read
    // stage 0: inputs
    reg         l0_v;
    reg  [10:0] l0_x, l0_y;
    reg  [TW-1:0] l0_t;
    always @(posedge clk) begin
        l0_v <= !rst && ly_req;
        l0_x <= ly_x; l0_y <= ly_y; l0_t <= ly_tag;
    end
    // stage 1: word divmod 3, per row bank j the line with line mod 4 = j
    reg  [7:0]  l1_q;
    reg  [1:0]  l1_m, l1_y2;
    reg  [2:0]  l1_x;
    reg  [3:0]  l1_lq [0:3];        // (line_j mod 48) >> 2
    wire [7:0]  l0_w = l0_x[10:3];
    wire [7:0]  l0_w3 = div3({1'b0, l0_w});
    integer j1, j2, k2, i5, i6, k6, i7;    // one loop variable per always block (synthesis)
    reg  [10:0] ln;
    reg  [6:0]  tr, tr3;
    reg  [1:0]  sl;
    always @(posedge clk) begin
        l1_q <= l0_w3;
        l1_m <= l0_w - {l0_w3[6:0], 1'b0} - l0_w3;
        l1_y2 <= l0_y[1:0];
        l1_x <= l0_x[2:0];
        for (j1 = 0; j1 < 4; j1 = j1 + 1) begin
            ln = l0_y + ((j1 - l0_y[1:0]) & 2'd3);
            tr = ln[10:4];
            tr3 = div3({2'b0, tr});
            sl = tr - {tr3[5:0], 1'b0} - tr3;
            l1_lq[j1] <= {sl, ln[3:2]};
        end
    end
    // stage 2: bank addresses lq_j * wpl + q + (k < m)
    reg  [2:0]  l2_x;
    reg  [1:0]  l2_m, l2_y2;
    always @(posedge clk) begin
        for (j2 = 0; j2 < 4; j2 = j2 + 1)
            for (k2 = 0; k2 < 3; k2 = k2 + 1)
                l_ra[3 * j2 + k2] <= l1_lq[j2] * wpl + l1_q + (k2 < l1_m);
        l2_x <= l1_x; l2_m <= l1_m; l2_y2 <= l1_y2;
    end
    // stages 3, 4: BRAM read, BRAM out reg (in the banks)
    reg  [2:0]  l3_x;
    reg  [1:0]  l3_m, l4_m, l3_y2, l4_y2;
    always @(posedge clk) begin
        l3_x <= l2_x; l3_m <= l2_m; l3_y2 <= l2_y2;
        l4_m <= l3_m; l4_y2 <= l3_y2;
    end
    // stage 5: per physical row bank j, its 24 bytes in bank order
    // V_j = {bank (j, 2), bank (j, 1), bank (j, 0)} rotated (circularly) by
    // s = x mod 8 bytes: R_j[p] = V_j[(p + s) mod 24]. With W the 24-px
    // window from word x >> 3 (word t in column bank (m + t) mod 3, m =
    // (x >> 3) mod 3), W[p] = V[(8 m + p) mod 24], so the wanted
    // W[s + c] = R[(8 m + c) mod 24]: stage 6 only rotates by whole words.
    // EVEN: x and y even (v1: even MVs, 4q, 16 mby), so s takes 4 values
    // and the row rotation 2 (constant-zero select bits, removed in synthesis).
    reg  [191:0] l5_r [0:3];
    // {l5_m, l5_y2 (EVEN: bit 1 only, bit 0 is 0)} (see CW), one copy per output
    // row i6 at [CW i6 +: CW] (fanout, closure step 3). Only the
    // bits that vary are copied: yosys cannot see a constant through an
    // FDRE.
    // The byte rotation s (EVEN: bits [2:1] of x, bit 0 is 0), one copy per
    // row bank i5 and output word u at [SW (3 i5 + u) +: SW], as FDRE copies
    // of stage 3's value (closure plan A4: one l4_x had ~900 LUT inputs and
    // was in the CP14 router overuse list; letting yosys duplicate it in
    // run 5 cost ~255 LUTs and was left out then).
    localparam E5 = EVEN || ODDX;       // stage 5 rotates by even s only (ODDX: x mod 2 is stage 6's)
    localparam SW = E5 ? 2 : 3;
    wire [12*SW-1:0] l4_sc;
    reg  [SW-1:0] l4_si;
    reg  [2:0]  l4_s;
    reg  [191:0] l5_n;
    integer u5, q5;
    localparam RB = ROWBANK || ODDX;    // rows in row-bank order: no row select in stage 6
    // stage-6 select copy: {m} (RB), {m, x mod 2} (ODDX), {m, y[1]} (EVEN), {m, y[1:0]}
    localparam CW = RB ? (ODDX ? 3 : 2) : (EVEN ? 3 : 4);
    wire [4*CW-1:0] l5_c;
    reg  [3:0]  l5_ci;
    reg  [383:0] v2;
    always @(posedge clk)
        for (i5 = 0; i5 < 4; i5 = i5 + 1) begin
            v2 = {2{l_q[3 * i5 + 2], l_q[3 * i5 + 1], l_q[3 * i5]}};
            for (u5 = 0; u5 < 3; u5 = u5 + 1) begin
                l4_si = l4_sc[SW * (3 * i5 + u5) +: SW];
                if (BUG == 5 && i5 == 2 && u5 == 1) l4_si = l4_si ^ 1'b1;
                l4_s = E5 ? {l4_si, 1'b0} : l4_si;
                // v2 >> 8 s, as one flat select per word
                l5_n[64 * u5 +: 64] = v2[64 * u5 +: 64];
                for (q5 = 1; q5 < 8; q5 = q5 + 1)
                    if (l4_s == q5) l5_n[64 * u5 +: 64] = v2[64 * u5 + 8 * q5 +: 64];
            end
            l5_r[i5] <= l5_n;
        end
    p_refwin_rep #(.W(SW), .N(12)) u_l4rep (.clk(clk), .d(l3_x[2 -: SW]), .q(l4_sc));
    reg         l4_x0;
    always @(posedge clk) l4_x0 <= l3_x[0];
    wire [3:0]  l5_dw = RB ? (ODDX ? {1'b0, l4_m, l4_x0} : {2'b0, l4_m})
                           : (EVEN ? {1'b0, l4_m, l4_y2[1]} : {l4_m, l4_y2});
    p_refwin_rep #(.W(CW), .N(4)) u_l5rep (.clk(clk), .d(l5_dw[CW-1:0]), .q(l5_c));
    // stage 6: row i from bank (y + i) mod 4, output word u = R word (m + u) mod 3
    reg  [TW-1:0] lt [1:6];
    reg  [6:1]  lv;
    reg  [191:0] rj;
    reg  [1:0]  wu, l5_m, l5_y2;
    reg  [383:0] rj2;
    always @(posedge clk) begin
        for (i6 = 0; i6 < 4; i6 = i6 + 1) begin
            l5_ci = l5_c[CW * i6 +: CW];
            l5_m = l5_ci[CW - 1 -: 2];
            l5_y2 = EVEN ? {l5_ci[0], 1'b0} : l5_ci[1:0];
            rj = l5_r[RB ? i6 : (l5_y2 + i6) & 3];
            rj2 = {rj, rj};
            for (k6 = 0; k6 < 2; k6 = k6 + 1) begin
                wu = (l5_m + k6) % 3;
                if (BUG == 3 && l5_m == 2'd2) wu = k6;
                if (ODDX)       // l5_ci[0] = x mod 2: one more byte of the circular 24
                    ly_data[128 * i6 + 64 * k6 +: 64] <= l5_ci[0] ? rj2[64 * wu + 8 +: 64] : rj2[64 * wu +: 64];
                else
                    ly_data[128 * i6 + 64 * k6 +: 64] <= rj[64 * wu +: 64];
            end
        end
        lv <= rst ? 6'd0 : {lv[5:1], l0_v};
        lt[1] <= l0_t;
        for (i6 = 2; i6 <= 6; i6 = i6 + 1) lt[i6] <= lt[i6 - 1];
        ly_valid <= !rst && lv[5];
        ly_tag_out <= lt[5];
    end
    wire [7:0]  ly_tag_rep_i;
    p_refwin_rep #(.W(2), .N(4)) u_ltrep (.clk(clk), .d(lt[5][1:0]), .q(ly_tag_rep_i));
    assign ly_tag_rep = ly_tag_rep_i ^ ((BUG == 6) ? 8'h04 : 8'h00);
    generate
        if (RB) begin : rot
            // y mod 4 beside the data: l4_y2 is stage 5's input, so one more
            // register reaches stage 6's input and the copies its output
            reg  [1:0] l5_y2r;
            always @(posedge clk) l5_y2r <= l4_y2;
            wire [7:0] rd = {2'd3 - l5_y2r, 2'd2 - l5_y2r, 2'd1 - l5_y2r, 2'd0 - l5_y2r};
            wire [7:0] rq;
            wire [1:0] yq;
            p_refwin_rep #(.W(8), .N(1)) u_rotrep (.clk(clk), .d(rd), .q(rq));
            p_refwin_rep #(.W(2), .N(1)) u_rot (.clk(clk), .d(l5_y2r), .q(yq));
            assign ly_rot_rep = rq ^ ((BUG == 7) ? 8'h10 : 8'h00);
            assign ly_rot = yq;
        end else begin : norot
            assign ly_rot_rep = 8'b11100100;
            assign ly_rot = 2'd0;
        end
    endgenerate

    // ================================================================ chroma read
    reg         c0_v, c0_cr;
    reg  [9:0]  c0_x, c0_y;
    reg  [TW-1:0] c0_t;
    always @(posedge clk) begin
        c0_v <= !rst && c_req;
        c0_cr <= c_comp; c0_x <= c_x; c0_y <= c_y; c0_t <= c_tag;
    end
    reg  [4:0]  c1_l;               // line mod 24
    reg  [6:0]  c1_w;
    reg  [2:0]  c1_x;
    reg         c1_cr;
    reg  [1:0]  csl;
    always @(posedge clk) begin
        csl = mod3_7(c0_y[9:3]);
        c1_l <= {csl, 3'd0} + c0_y[2:0];
        c1_w <= c0_x[9:3];
        c1_x <= c0_x[2:0];
        c1_cr <= c0_cr;
    end
    reg  [2:0]  c2_x, c3_x, c4_x, c5_x;
    reg         c2_odd, c3_odd, c4_odd, c2_cr, c3_cr, c4_cr;
    reg  [127:0] c5_r;
    always @(posedge clk) begin
        // bank k holds the word of parity k: w + (k != w & 1), >> 1
        c_ra[0] <= {c1_l, c1_w[6:1] + c1_w[0]};
        c_ra[1] <= {c1_l, c1_w[6:1]};
        c_ra[2] <= {c1_l, c1_w[6:1] + c1_w[0]};
        c_ra[3] <= {c1_l, c1_w[6:1]};
        c2_x <= c1_x; c2_odd <= c1_w[0]; c2_cr <= c1_cr;
        c3_x <= c2_x; c3_odd <= c2_odd; c3_cr <= c2_cr;
        c4_x <= c3_x; c4_odd <= c3_odd; c4_cr <= c3_cr;
        // first word = bank (w & 1), second = the other
        c5_r <= c4_odd ? {c_q[2 * c4_cr], c_q[2 * c4_cr + 1]} : {c_q[2 * c4_cr + 1], c_q[2 * c4_cr]};
        c5_x <= c4_x;
    end
    reg  [TW-1:0] ct [1:6];
    reg  [6:1]  cv;
    always @(posedge clk) begin
        c_data <= c5_r >> {c5_x, 3'd0};     // ODDX: 72 bits (x mod 8 + 9 <= 16 samples)
        cv <= rst ? 6'd0 : {cv[5:1], c0_v};
        ct[1] <= c0_t;
        for (i7 = 2; i7 <= 6; i7 = i7 + 1) ct[i7] <= ct[i7 - 1];
        c_valid <= !rst && cv[5];
        c_tag_out <= ct[5];
    end

`ifdef SIM
    integer n_err = 0;
    always @(posedge clk) begin
        if (start && busy) begin
            $display("%0t ps: p_refwin: ERROR: start while the refill is busy", $time);
            n_err = n_err + 1;
        end
        if (EVEN && !ODDX && ly_req && (ly_x[0] || ly_y[0])) begin
            $display("%0t ps: p_refwin: ERROR: odd luma read (%0d, %0d) with EVEN = 1", $time, ly_x, ly_y);
            n_err = n_err + 1;
        end
        if (rd_valid && !active) begin
            $display("%0t ps: p_refwin: ERROR: read data without a request", $time);
            n_err = n_err + 1;
        end
        if (!rst && !start && rd_valid && rd_last && beat != 6'd47) begin
            $display("%0t ps: p_refwin: ERROR: rd_last at beat %0d", $time, beat);
            n_err = n_err + 1;
        end
    end
`endif
endmodule

// N registered copies of a W-bit value, copy i at q[W i +: W], for fanout:
// each copy drives one group of loads and the placer puts it near them.
// Xilinx FDRE primitives in synthesis, because yosys merges identical
// inferred flip-flops (keep does not stop opt_merge); plain registers in
// simulation.
module p_refwin_rep #(
    parameter W = 1,
    parameter N = 2
) (
    input              clk,
    input  [W-1:0]     d,
    output [N*W-1:0]   q
);
`ifdef SYNTHESIS
    genvar i;
    generate
        for (i = 0; i < N * W; i = i + 1) begin : f
            FDRE #(.INIT(1'b0)) r (.C(clk), .CE(1'b1), .R(1'b0), .D(d[i % W]), .Q(q[i]));
        end
    endgenerate
`else
    reg  [N*W-1:0] r;
    always @(posedge clk) r <= {N{d}};
    assign q = r;
`endif
endmodule
