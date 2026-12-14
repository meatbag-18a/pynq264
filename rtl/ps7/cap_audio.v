// Phase 5 capture engine for the audio stream: aud_fifo's read stream -> DDR ring through
// S_AXI_HP0, an index FIFO of completed blocks, and the GP0 register block that the PS
// (sw/pump) drives. Interface: docs/capture-interface.md, sw/pump/capture_regs.h.
// One clock (`aclk` = FCLK0, also SAXIHP0ACLK and M_AXI_GP0's clock); the audio FIFO's read
// side runs in this clock too (aud_fifo's read side takes any clock).
//
// Stream (aud_fifo.v): 64-bit words; a header word ([63] = 1) starts each block of at most
// BLK samples. Words are written to the ring in order as a little-endian byte stream (one
// word = one 8-byte beat), the ring wraps at RING_SIZE.
//
// Blocks: a block opens at its header and closes at the next header, after BLK samples, or
// when capture is disabled. At the header the whole block is accepted or dropped: it is
// accepted only if the ring has room for a maximum-size block (BLK + 1 words) beyond the
// data the PS has not released (RD_PTR), and the index has room for its entry. A dropped
// block is skipped whole (never written) and counted; the next accepted block's entry
// carries the count and the discontinuity flag. Samples outside a block (after enable,
// reset, an oversize block) are skipped and counted, and also flag a discontinuity.
// The engine never back-pressures beyond its data FIFO: s_ready is low only while that is
// full (an HP0 stall), and aud_fifo drops and counts on its own if that lasts.
//
// Writes: AXI3 INCR bursts of up to 16 beats x 8 bytes, never crossing a 128-byte (hence
// never a 4 KiB) boundary of the ring offset; RING_BASE is 4 KiB aligned and RING_SIZE a
// power of two >= 4 KiB, so the ring wraps at a burst boundary. A burst is issued when the
// data up to the next 128-byte boundary is in the data FIFO, or to flush a closed block.
// W may run ahead of AW (AXI3 allows it). Up to 8 bursts outstanding; one ID (0), so B
// responses come back in order. A block's index entry is pushed only after the B responses
// of all its beats have arrived, so the PS never sees a block before its data is in DDR.
//
// AWPROT[1] (non-secure) is forced to 0: ps7_init leaves TZ_DDR_RAM = 0 (all DDR secure) and
// the DDRC answers non-secure HP0 writes with DECERR, writing nothing (board, 2026-12-11).
//
// Pointers are free-running byte counts (mod 2^32): ring offset = count & (RING_SIZE - 1).
// WR_PTR = end of the last committed block; the PS releases data by writing RD_PTR (bytes
// consumed, in order, = sum of 8 x length of the entries it has finished with).
`default_nettype none
module cap_audio #(
    parameter integer BLK       = 192,           // max samples per block (aud_fifo BLK)
    parameter integer IDX_AW    = 9,             // index FIFO: 2^IDX_AW entries (+1 head)
    parameter integer DAT_AW    = 6,             // data FIFO: 2^DAT_AW words
    parameter [31:0]  BASE_RST  = 32'h0A00_0000,
    parameter [31:0]  SIZE_RST  = 32'h0010_0000,
    parameter [15:0]  VERSION   = 16'd1,
    parameter integer STATS     = 1,             // 0: DROP_RING..IN_WORDS (0x34-0x4C) read 0
    parameter integer EXT_ST    = 0              // 1: ext_st at 0x58-0x64 (bring-up status)
) (
    input  wire        aclk,
    input  wire        aresetn,
    // GP0 register slave (AXI3, 32-bit, single beats)
    input  wire [11:0] awid,   input  wire [31:0] awaddr, input  wire [3:0] awlen,
    input  wire        awvalid, output wire       awready,
    input  wire [31:0] wdata,  input  wire [3:0]  wstrb,  input  wire       wlast,
    input  wire        wvalid,  output wire       wready,
    output wire [11:0] bid,    output wire [1:0]  bresp,  output wire       bvalid,
    input  wire        bready,
    input  wire [11:0] arid,   input  wire [31:0] araddr, input  wire [3:0] arlen,
    input  wire        arvalid, output wire       arready,
    output wire [11:0] rid,    output wire [31:0] rdata,  output wire [1:0] rresp,
    output wire        rlast,  output wire        rvalid, input  wire       rready,
    // input stream (aud_fifo read side, first-word-fall-through)
    input  wire        s_valid,
    input  wire [63:0] s_data,
    output wire        s_ready,
    // S_AXI_HP0 master, write channels (AXI3, 64-bit)
    output reg  [31:0] hp_awaddr,
    output reg  [3:0]  hp_awlen,
    output wire [3:0]  hp_awcache,
    output wire [2:0]  hp_awprot,
    output reg         hp_awvalid,
    input  wire        hp_awready,
    output wire [63:0] hp_wdata,
    output wire [7:0]  hp_wstrb,
    output wire        hp_wlast,
    output wire        hp_wvalid,
    input  wire        hp_wready,
    input  wire [1:0]  hp_bresp,
    input  wire        hp_bvalid,
    output wire        hp_bready,
    output wire        irq,
    input  wire [32:0] pts_now,      // current 90 kHz PTS in aclk (pts_sync'd; 0 if none)
    // EXT_ST: four status words from other clock domains (rtl/hdmi/hdmi_gp0_status.v), each
    // bit a slow level, synchronised here bit by bit; ext_clr toggles on a write to 0x58
    input  wire [127:0] ext_st,
    output wire        ext_clr
);
    localparam integer MAXW  = BLK + 1;          // words in a maximum-size block
    localparam [31:0]  NEED  = (MAXW + 2) * 8;   // room needed at a header (2 words margin)
    localparam integer IDX_N = 1 << IDX_AW;
    localparam integer PQ_AW = 5;                // blocks waiting for their B responses (RAM32)
    localparam integer PQ_N  = 1 << PQ_AW;
    localparam [31:0]  MAGIC = 32'h5643_4150;    // "VCAP"
    localparam [7:0]   IDX_AW8 = IDX_AW;

    // ------------------------------------------------------------------ registers
    wire        r_wr, r_rd;
    wire [7:2]  r_waddr, r_raddr;
    wire [31:0] r_wdata;
    reg  [31:0] r_rdata;
    axi_regif #(.AB(8)) regif (.aclk(aclk), .aresetn(aresetn),
        .awid(awid), .awaddr(awaddr), .awlen(awlen), .awvalid(awvalid), .awready(awready),
        .s_wdata(wdata), .wstrb(wstrb), .wlast(wlast), .wvalid(wvalid), .wready(wready),
        .bid(bid), .bresp(bresp), .bvalid(bvalid), .bready(bready),
        .arid(arid), .araddr(araddr), .arlen(arlen), .arvalid(arvalid), .arready(arready),
        .rid(rid), .s_rdata(rdata), .rresp(rresp), .rlast(rlast), .rvalid(rvalid), .rready(rready),
        .wr(r_wr), .waddr(r_waddr), .wdata(r_wdata), .rd(r_rd), .raddr(r_raddr), .rdata(r_rdata));

    reg         en = 1'b0, irq_en = 1'b0;
    reg  [3:0]  awcache = 4'b0011;
    reg  [2:0]  awprot  = 3'b000;
    reg  [31:12] ring_base = BASE_RST[31:12];
    reg  [31:0] ring_size = SIZE_RST;
    reg  [31:0] rd_ptr = 32'd0;
    reg         rst_busy = 1'b0;                 // soft reset requested, waiting for AXI idle
    reg         clr = 1'b1;                      // one-clock clear of the whole engine
    wire [31:0] mask = ring_size - 32'd1;
    assign hp_awcache = awcache;
    assign hp_awprot  = awprot;

    // ------------------------------------------------------------------ state
    localparam [1:0] S_WAIT = 2'd0, S_IN = 2'd1, S_DROP = 2'd2;
    reg  [1:0]  st = S_WAIT;
    reg  [31:0] alloc_b = 0;                     // bytes pushed into the data FIFO (= allocated)
    reg  [31:3] sent_w = 0;                      // words covered by issued AW
    reg  [31:3] close_w = 0;                     // alloc at the latest block close
    reg  [31:3] bdone_w = 0;                     // words with a B response
    reg  [31:0] commit_b = 0;                    // WR_PTR
    reg  [31:0] blk_start = 0;
    reg  [63:0] blk_hdr = 0;
    reg  [7:0]  blk_drop = 0;
    reg         blk_disc = 1'b0;
    reg  [7:0]  blk_words = 0;
    reg  [7:0]  pend_drop = 0;
    reg         pend_disc = 1'b1;
    reg  [IDX_AW+1:0] res = 0;                   // blocks accepted and not yet popped
    reg  [PQ_AW:0]    pq_res = 0;                // blocks accepted and not yet committed
    reg  [31:0] c_drop_ring = 0, c_drop_idx = 0, c_skip = 0, c_blocks = 0, c_axi_err = 0, c_in = 0;
    reg         berr_sticky = 1'b0, berr_pend = 1'b0;
    reg  [31:3] berr_s = 0, berr_e = 0;          // word range of failed bursts not yet reported
    reg         space_ok = 1'b0;

    // ------------------------------------------------------------------ data FIFO
    wire        d_full, d_valid;
    wire [63:0] d_dout;
    wire        d_pop;
    reg         d_push;
    reg  [63:0] d_din;
    wire [DAT_AW+1:0] d_level;
    reg         d_full_m = 1'b0;                 // FIFO (nearly) full: stop taking words
    cap_fifo #(.W(64), .AW(DAT_AW), .BRAM(1)) dfifo (.clk(aclk), .clr(clr), .push(d_push), .din(d_din), .full(d_full),
        .pop(d_pop), .dout(d_dout), .valid(d_valid), .level(d_level));
    // s_ready comes from a registered level and the push is registered (timing): up to three
    // words are on their way into the FIFO when it reacts, so it stops 4 words early
    assign s_ready = !clr && !d_full_m;

    // ------------------------------------------------------------------ pending queue
    reg [31:0] pq_start [0:PQ_N-1];
    reg [31:0] pq_end   [0:PQ_N-1];
    reg [63:0] pq_hdr   [0:PQ_N-1];
    reg [8:0]  pq_fl    [0:PQ_N-1];              // {disc, dropped}
    reg [PQ_AW:0] pq_w = 0, pq_r = 0;
    wire        pq_any  = pq_w != pq_r;
    wire [31:0] pq_end_h = pq_end[pq_r[PQ_AW-1:0]];
    wire [31:3] pq_left  = pq_end_h[31:3] - bdone_w;
    // commit in two steps (timing: LUTRAM head read -> 29-bit compare -> index BRAM write
    // missed FCLK0): `commit_q` registers the decision and the entry, the push and pq_r
    // advance follow a clock later; a decision is not taken while one is in flight, so at
    // most one entry every two clocks
    reg          commit_q = 1'b0;
    wire         commit   = pq_any && (pq_left == 0 || pq_left[31]) && !commit_q;

    // ------------------------------------------------------------------ index FIFO
    wire         i_valid;
    wire [127:0] i_dout;
    wire [IDX_AW+1:0] i_level;
    wire [31:0]  c_start = pq_start[pq_r[PQ_AW-1:0]];
    wire [8:0]   c_fl    = pq_fl[pq_r[PQ_AW-1:0]];
    wire [31:0]  c_len_b = pq_end_h - c_start;
    // error flag: the block overlaps a burst whose B response was not OKAY
    wire [31:3]  c_es    = pq_end_h[31:3] - berr_s;
    wire [31:3]  c_ee    = pq_end_h[31:3] - berr_e;
    wire         c_err   = berr_pend && c_es != 0 && !c_es[31];
    wire         c_eclr  = commit && berr_pend && !c_ee[31];     // range fully reported
    reg          c_eclr_q = 1'b0;
    reg  [127:0] i_din_q;
    reg  [31:0]  c_end_q;
    wire [127:0] i_din   = {pq_hdr[pq_r[PQ_AW-1:0]],
                            6'd0, c_err, c_fl[8], c_fl[7:0], c_len_b[18:3],
                            c_start & mask};
    wire         i_pop   = r_wr && r_waddr == 6'h0C && i_valid;
    always @(posedge aclk) begin
        commit_q <= commit && !clr;
        c_eclr_q <= c_eclr && !clr && !(hp_bvalid && hp_bresp != 2'b00);
        i_din_q  <= i_din;
        c_end_q  <= pq_end_h;
    end
    cap_fifo #(.W(128), .AW(IDX_AW)) ififo (.clk(aclk), .clr(clr), .push(commit_q), .din(i_din_q), .full(),
        .pop(i_pop), .dout(i_dout), .valid(i_valid), .level(i_level));
    assign irq = irq_en && i_valid;

    // ------------------------------------------------------------------ input side
    wire acc    = s_valid && s_ready;
    wire is_hdr = s_data[63];
    wire active = en && !rst_busy;
    wire can_accept = active && space_ok && res < IDX_N && pq_res < PQ_N;
    reg  close;
    reg  [31:0] close_end;

    always @(posedge aclk) begin
        space_ok  <= (alloc_b - rd_ptr) <= ring_size - NEED && ring_size >= NEED;
        d_full_m  <= d_level >= (1 << DAT_AW) - 3;
    end

    always @(*) begin
        close     = 1'b0;
        close_end = alloc_b;
        if (st == S_IN) begin
            if (!active)
                close = 1'b1;
            else if (acc && is_hdr)
                close = 1'b1;
            else if (acc && blk_words == MAXW - 1) begin
                close = 1'b1;
                close_end = alloc_b + 32'd8;
            end
        end
    end

    always @(posedge aclk) begin
        d_push <= 1'b0;
        d_din  <= s_data;
        if (clr) begin
            st <= S_WAIT;
            alloc_b <= 0; close_w <= 0;
            pend_drop <= 0; pend_disc <= 1'b1;
            res <= 0; pq_res <= 0; pq_w <= 0;
            c_drop_ring <= 0; c_drop_idx <= 0; c_skip <= 0; c_in <= 0;
        end else begin
            if (acc) c_in <= c_in + 32'd1;
            if (close) begin
                pq_start[pq_w[PQ_AW-1:0]] <= blk_start;
                pq_end[pq_w[PQ_AW-1:0]]   <= close_end;
                pq_hdr[pq_w[PQ_AW-1:0]]   <= blk_hdr;
                pq_fl[pq_w[PQ_AW-1:0]]    <= {blk_disc, blk_drop};
                pq_w    <= pq_w + 1'b1;
                close_w <= close_end[31:3];
            end
            if (!active) begin
                if (st != S_WAIT || acc) pend_disc <= 1'b1;   // block cut or words discarded
                st <= S_WAIT;
            end else if (acc) begin
                if (is_hdr) begin
                    if (can_accept) begin
                        st        <= S_IN;
                        d_push    <= 1'b1;
                        alloc_b   <= alloc_b + 32'd8;
                        blk_start <= alloc_b;
                        blk_hdr   <= s_data;
                        blk_drop  <= pend_drop;
                        blk_disc  <= pend_disc || pend_drop != 0;
                        blk_words <= 8'd1;
                        pend_drop <= 0;
                        pend_disc <= 1'b0;
                    end else begin
                        st        <= S_DROP;
                        pend_drop <= (pend_drop == 8'hff) ? 8'hff : pend_drop + 8'd1;
                        pend_disc <= 1'b1;
                        if (active && space_ok) c_drop_idx  <= c_drop_idx + 32'd1;
                        else                    c_drop_ring <= c_drop_ring + 32'd1;
                    end
                end else if (st == S_IN) begin
                    d_push    <= 1'b1;
                    alloc_b   <= alloc_b + 32'd8;
                    blk_words <= blk_words + 8'd1;
                    if (close) st <= S_WAIT;            // block full
                end else if (st == S_WAIT) begin
                    c_skip    <= c_skip + 32'd1;
                    pend_disc <= 1'b1;
                end
                // S_DROP: the dropped block's samples go nowhere
            end
            // reservations: +1 at accept, -1 at pop (res) / commit (pq_res)
            res    <= res + (active && acc && is_hdr && can_accept) - i_pop;
            pq_res <= pq_res + (active && acc && is_hdr && can_accept) - commit_q;
        end
    end

    // ------------------------------------------------------------------ AW
    reg  [4:0]  bq [0:7];                        // burst lengths (beats), AW -> W -> B
    reg  [3:0]  aw_p = 0, w_p = 0, b_p = 0;
    // avail = alloc_b[31:3] - sent_w and fl = close_w - sent_w kept as registers, updated with
    // the same events as alloc_b / close_w / sent_w (timing: the two subtractors in front of
    // big / flush / issue were the FCLK0 limiters of the wide-region routes). Same values in
    // every clock (checked in simulation below).
    reg  [31:3] avail_r = 0, fl_r = 0;
    wire        alloc_inc = !clr && active && acc && (is_hdr ? can_accept : st == S_IN);
    wire        close_inc = st == S_IN && active && acc && !is_hdr && blk_words == MAXW - 1;
    wire [31:3] avail = avail_r;
    wire [4:0]  room  = 5'd16 - {1'b0, sent_w[6:3]};
    wire [31:3] fl    = fl_r;
    wire        flush = fl != 0 && !fl[31];
    wire        big   = avail >= room;
    wire [4:0]  blen  = big ? room : avail[7:3];
    wire        outst_ok = (aw_p - b_p) < 4'd8;
    wire        issue = !hp_awvalid && !clr && !rst_busy && outst_ok && (big || (flush && avail != 0));
    wire [31:3] sent_inc = issue ? {24'd0, blen} : 29'd0;
    always @(posedge aclk)
        if (clr) begin
            avail_r <= 0;
            fl_r    <= 0;
        end else begin
            avail_r <= avail_r + {28'd0, alloc_inc} - sent_inc;
            fl_r    <= (close ? avail_r + {28'd0, close_inc} : fl_r) - sent_inc;
        end
`ifdef SIM
    always @(posedge aclk)
        if (avail_r !== alloc_b[31:3] - sent_w || fl_r !== close_w - sent_w)
            $fatal(1, "cap_audio: avail_r / fl_r out of step");
`endif
    always @(posedge aclk) begin
        if (clr) begin
            hp_awvalid <= 1'b0;
            sent_w <= 0; aw_p <= 0;
        end else begin
            if (hp_awvalid && hp_awready)
                hp_awvalid <= 1'b0;
            if (issue) begin
                hp_awvalid <= 1'b1;
                hp_awaddr  <= {ring_base, 12'd0} + ({sent_w, 3'd0} & mask);
                hp_awlen   <= blen - 5'd1;
                bq[aw_p[2:0]] <= blen;
                aw_p       <= aw_p + 4'd1;
                sent_w     <= sent_w + blen;
            end
        end
    end

    // ------------------------------------------------------------------ W
    reg        w_act = 1'b0;
    reg  [4:0] w_cnt = 0;
    assign hp_wvalid = w_act && d_valid;
    assign hp_wdata  = d_dout;
    assign hp_wstrb  = 8'hff;
    assign hp_wlast  = w_cnt == 5'd1;
    assign d_pop     = hp_wvalid && hp_wready;
    always @(posedge aclk) begin
        if (clr) begin
            w_act <= 1'b0; w_p <= 0;
        end else if (!w_act) begin
            if (w_p != aw_p) begin
                w_act <= 1'b1;
                w_cnt <= bq[w_p[2:0]];
            end
        end else if (d_pop) begin
            w_cnt <= w_cnt - 5'd1;
            if (w_cnt == 5'd1) begin
                w_act <= 1'b0;
                w_p   <= w_p + 4'd1;
            end
        end
    end

    // ------------------------------------------------------------------ B, commit
    assign hp_bready = 1'b1;
    always @(posedge aclk) begin
        if (clr) begin
            b_p <= 0; bdone_w <= 0; commit_b <= 0; pq_r <= 0;
            berr_sticky <= 1'b0; berr_pend <= 1'b0; c_axi_err <= 0; c_blocks <= 0;
            berr_s <= 0; berr_e <= 0;
        end else begin
            if (hp_bvalid) begin
                b_p     <= b_p + 4'd1;
                bdone_w <= bdone_w + bq[b_p[2:0]];
                if (hp_bresp != 2'b00) begin
                    c_axi_err   <= c_axi_err + 32'd1;
                    berr_sticky <= 1'b1;
                end
            end
            if (commit_q) begin
                pq_r     <= pq_r + 1'b1;
                commit_b <= c_end_q;
                c_blocks <= c_blocks + 32'd1;
            end
            // failed bursts: report every block that overlaps them (union of the ranges
            // while some are unreported)
            if (hp_bvalid && hp_bresp != 2'b00) begin
                berr_pend <= 1'b1;
                berr_e    <= bdone_w + bq[b_p[2:0]];
                if (!berr_pend || c_eclr_q)
                    berr_s <= bdone_w;
            end else if (c_eclr_q)
                berr_pend <= 1'b0;
        end
    end

    // ------------------------------------------------------------------ soft reset, register writes
    wire axi_idle = aw_p == b_p && !hp_awvalid && !w_act;
    always @(posedge aclk) begin
        clr <= 1'b0;
        if (!aresetn) begin
            en <= 1'b0; irq_en <= 1'b0; awcache <= 4'b0011; awprot <= 3'b000;
            ring_base <= BASE_RST[31:12]; ring_size <= SIZE_RST; rd_ptr <= 0;
            rst_busy <= 1'b0; clr <= 1'b1;
        end else begin
            if (rst_busy && axi_idle) begin
                rst_busy <= 1'b0;
                clr      <= 1'b1;
                rd_ptr   <= 0;
            end
            if (r_wr) case (r_waddr)
                6'h02: begin                         // 0x08 CTRL
                    en      <= r_wdata[0];
                    irq_en  <= r_wdata[1];
                    if (r_wdata[8]) rst_busy <= 1'b1;
                    awcache <= r_wdata[19:16];
                    awprot  <= {r_wdata[22], 1'b0, r_wdata[20]};   // [1] = 0: secure
                end
                6'h04: ring_base <= r_wdata[31:12];  // 0x10
                6'h05: ring_size <= r_wdata;         // 0x14
                6'h06: rd_ptr    <= {r_wdata[31:3], 3'd0};   // 0x18
                default: ;
            endcase
        end
    end

    // ------------------------------------------------------------------ PTS now
    // reading PTS_LO (0x50) latches bit 32 for the following PTS_HI (0x54) read, so the pair
    // is one consistent 33-bit value
    reg pts_hi = 1'b0;
    always @(posedge aclk)
        if (r_rd && r_raddr == 6'h14)
            pts_hi <= pts_now[32];

    // ------------------------------------------------------------------ bring-up status words
    // (EXT_ST; HDMI_ST 0x58, HDMI_MODE 0x5C, HDMI_TOTAL 0x60, HDMI_CLK 0x64). Two flops per
    // bit; the source's constant bits cost nothing after synthesis.
    wire [127:0] xst;
    generate if (EXT_ST) begin : xs
        reg [127:0] x1 = 128'd0, x2 = 128'd0;
        reg         ctog = 1'b0;
        always @(posedge aclk) begin
            x1 <= ext_st;
            x2 <= x1;
            if (r_wr && r_waddr == 6'h16)
                ctog <= ~ctog;
        end
        assign xst     = x2;
        assign ext_clr = ctog;
    end else begin : noxs
        assign xst     = 128'd0;
        assign ext_clr = 1'b0;
    end endgenerate

    // ------------------------------------------------------------------ register reads
    always @(*) begin
        case (r_raddr)
            6'h00: r_rdata = MAGIC;
            6'h01: r_rdata = {8'd0, IDX_AW8, VERSION};
            6'h02: r_rdata = {9'd0, awprot, awcache, 7'd0, rst_busy, 6'd0, irq_en, en};
            6'h03: r_rdata = {{(14 - IDX_AW){1'b0}}, i_level, 12'd0, irq, berr_sticky, rst_busy, active};
            6'h04: r_rdata = {ring_base, 12'd0};
            6'h05: r_rdata = ring_size;
            6'h06: r_rdata = rd_ptr;
            6'h07: r_rdata = commit_b;
            6'h08: r_rdata = i_dout[31:0];
            6'h09: r_rdata = {i_valid, i_dout[62:32]};
            6'h0A: r_rdata = i_dout[95:64];
            6'h0B: r_rdata = i_dout[127:96];
            // statistics (jtag/capture.tcl; sw/pump reads none of them): with STATS = 0 the
            // counters have no load and are pruned
            6'h0D: r_rdata = STATS ? c_drop_ring : 32'd0;
            6'h0E: r_rdata = STATS ? c_drop_idx : 32'd0;
            6'h0F: r_rdata = STATS ? c_skip : 32'd0;
            6'h10: r_rdata = STATS ? c_blocks : 32'd0;
            6'h11: r_rdata = STATS ? c_axi_err : 32'd0;
            6'h12: r_rdata = STATS ? alloc_b - rd_ptr : 32'd0;
            6'h13: r_rdata = STATS ? c_in : 32'd0;
            6'h14: r_rdata = pts_now[31:0];
            6'h15: r_rdata = {31'd0, pts_hi};
            6'h16: r_rdata = xst[31:0];
            6'h17: r_rdata = xst[63:32];
            6'h18: r_rdata = xst[95:64];
            6'h19: r_rdata = xst[127:96];
            default: r_rdata = 32'd0;
        endcase
    end
endmodule
`default_nettype wire
