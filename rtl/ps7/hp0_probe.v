// S_AXI_HP0 probe (Phase 5, PLAN.md §5/§6: first use of an HP port in the open flow): on a
// GP0 command, writes COUNT bursts of (LEN + 1) beats x 8 bytes from ADDR with a known
// pattern, and records the B responses and the time taken. Also carries the probe top's
// control bits: which master owns HP0 (this one or the capture engine) and the synthetic
// audio source for the capture engine (cap_testsrc).
//
// Pattern: the beat at byte address A has [31:0] = A ^ SEED, [63:32] = ~(A ^ SEED).
// ADDR must be aligned to the burst size (bursts then never cross 4 KiB).
//
// Registers (byte offsets in a 256-byte window; at 0x43C01000 in ps7_hp0_probe_top):
//   0x00 MAGIC    RO 0x48503050 "HP0P"
//   0x04 CTRL     RW [0] start (write 1: pulse, reads 0), [1] HP0 owner (0 probe, 1 capture
//                    engine; change only while both are idle), [2] test source enable,
//                    [7:4] AWCACHE (reset 0x3), [10:8] AWPROT (reset 0), [15:12] LEN (beats-1)
//   0x08 ADDR     RW start byte address
//   0x0C COUNT    RW number of bursts
//   0x10 SEED     RW pattern seed
//   0x14 STATUS   RO [0] busy, [1] done, [2] error (a B response was not OKAY),
//                    [5:4] first non-OKAY BRESP, [15:8] outstanding bursts (max seen)
//   0x18 CYCLES   RO clocks from start to the last B response
//   0x1C B_OK     RO OKAY responses
//   0x20 B_ERR    RO non-OKAY responses
//   0x24 AFI      RO [7:0] SAXIHP0WCOUNT, [13:8] SAXIHP0WACOUNT (AFI write FIFO levels)
//   0x28 TS_RATE  RW test source: clocks per word (reset 1894: 48 kHz words at FCLK0 = 90.91 MHz)
//   0x2C TS_BLK   RW [7:0] samples per block (reset 192), [31:16] PTS step (reset 360)
//   0x30 TS_WORDS RO words the test source emitted
//   0x34 TS_STALL RO clocks the test source waited for s_ready
//   0x38 W_STALL  RO clocks with WVALID high and WREADY low
//   0x3C AW_STALL RO clocks with AWVALID high and AWREADY low
`default_nettype none
module hp0_probe (
    input  wire        aclk,
    input  wire        aresetn,
    // GP0 register slave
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
    // HP0 write master
    output reg  [31:0] hp_awaddr,
    output wire [3:0]  hp_awlen,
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
    input  wire [7:0]  afi_wcount,
    input  wire [5:0]  afi_wacount,
    // probe top control
    output reg         sel_cap = 1'b0,
    output reg         ts_en = 1'b0,
    output reg  [15:0] ts_rate = 16'd1894,
    output reg  [7:0]  ts_blk = 8'd192,
    output reg  [15:0] ts_pts_step = 16'd360,
    input  wire [31:0] ts_words,
    input  wire [31:0] ts_stalls,
    // monitor of the owned HP0 write channels (whichever master owns it)
    input  wire        mon_awstall,
    input  wire        mon_wstall
);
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

    reg [3:0]  awcache = 4'b0011, len = 4'd15;
    reg [2:0]  awprot = 3'b000;
    reg [31:0] addr = 32'h0A00_0000, count = 32'd1, seed = 32'h0;
    reg        start = 1'b0;
    assign hp_awcache = awcache;
    assign hp_awprot  = awprot;
    assign hp_awlen   = len;

    reg        busy = 1'b0, done = 1'b0, err = 1'b0;
    reg [1:0]  err_resp = 2'b00;
    reg [31:0] aw_n = 0, w_n = 0, b_n = 0;       // bursts: address issued, data sent, answered
    reg [31:0] cycles = 0, b_ok = 0, b_err = 0, w_stall = 0, aw_stall = 0;
    reg [7:0]  outst_max = 0;
    reg [31:0] w_addr = 0;                       // byte address of the next W beat
    reg [3:0]  beat = 0;
    reg        w_on = 1'b0;
    wire [31:0] pat = w_addr ^ seed;
    wire [31:0] outst = aw_n - b_n;

    assign hp_wvalid = w_on;
    assign hp_wdata  = {~pat, pat};
    assign hp_wstrb  = 8'hff;
    assign hp_wlast  = beat == len;
    assign hp_bready = 1'b1;

    always @(posedge aclk) begin
        start <= 1'b0;
        if (!aresetn) begin
            sel_cap <= 1'b0; ts_en <= 1'b0; ts_rate <= 16'd1894; ts_blk <= 8'd192; ts_pts_step <= 16'd360;
            awcache <= 4'b0011; awprot <= 3'b000; len <= 4'd15;
            addr <= 32'h0A00_0000; count <= 32'd1; seed <= 32'd0;
        end else if (r_wr) case (r_waddr)
            6'h01: begin
                start   <= r_wdata[0] && !busy;
                sel_cap <= r_wdata[1];
                ts_en   <= r_wdata[2];
                awcache <= r_wdata[7:4];
                awprot  <= r_wdata[10:8];
                if (!busy) len <= r_wdata[15:12];
            end
            6'h02: if (!busy) addr  <= r_wdata;
            6'h03: if (!busy) count <= r_wdata;
            6'h04: if (!busy) seed  <= r_wdata;
            6'h0A: ts_rate <= (r_wdata[15:0] == 16'd0) ? 16'd1 : r_wdata[15:0];
            6'h0B: begin ts_blk <= r_wdata[7:0]; ts_pts_step <= r_wdata[31:16]; end
            default: ;
        endcase
    end

    always @(posedge aclk) begin
        if (!aresetn) begin
            busy <= 1'b0; done <= 1'b0; err <= 1'b0; err_resp <= 2'b00;
            hp_awvalid <= 1'b0; w_on <= 1'b0;
            aw_n <= 0; w_n <= 0; b_n <= 0;
            cycles <= 0; b_ok <= 0; b_err <= 0; w_stall <= 0; aw_stall <= 0; outst_max <= 0;
        end else if (start) begin
            busy <= 1'b1; done <= 1'b0; err <= 1'b0; err_resp <= 2'b00;
            aw_n <= 0; w_n <= 0; b_n <= 0; beat <= 0; w_on <= 1'b0;
            cycles <= 0; b_ok <= 0; b_err <= 0; w_stall <= 0; aw_stall <= 0; outst_max <= 0;
            hp_awaddr <= addr;
            w_addr    <= addr;
        end else begin
            if (mon_awstall) aw_stall <= aw_stall + 32'd1;
            if (mon_wstall)  w_stall  <= w_stall + 32'd1;
            if (busy) begin
                cycles <= cycles + 32'd1;
                if (outst[7:0] > outst_max) outst_max <= outst[7:0];
                // AW: up to 8 bursts outstanding
                if (hp_awvalid && hp_awready) begin
                    hp_awvalid <= 1'b0;
                    hp_awaddr  <= hp_awaddr + ({28'd0, len} + 32'd1) * 32'd8;
                end else if (!hp_awvalid && aw_n != count && outst < 32'd8) begin
                    hp_awvalid <= 1'b1;
                    aw_n       <= aw_n + 32'd1;
                end
                // W: data of the bursts whose address has been issued (may lead AW by one)
                if (!w_on) begin
                    if (w_n != aw_n) w_on <= 1'b1;
                end else if (hp_wready) begin
                    w_addr <= w_addr + 32'd8;
                    beat   <= beat + 4'd1;
                    if (beat == len) begin
                        beat <= 0;
                        w_on <= 1'b0;
                        w_n  <= w_n + 32'd1;
                    end
                end
                if (hp_bvalid) begin
                    b_n <= b_n + 32'd1;
                    if (hp_bresp == 2'b00) b_ok <= b_ok + 32'd1;
                    else begin
                        b_err <= b_err + 32'd1;
                        if (!err) err_resp <= hp_bresp;
                        err   <= 1'b1;
                    end
                    if (b_n + 32'd1 == count) begin
                        busy <= 1'b0;
                        done <= 1'b1;
                    end
                end
                if (count == 0) begin
                    busy <= 1'b0;
                    done <= 1'b1;
                end
            end
        end
    end

    always @(*) begin
        case (r_raddr)
            6'h00: r_rdata = 32'h4850_3050;
            6'h01: r_rdata = {16'd0, len, 1'b0, awprot, awcache, 1'b0, ts_en, sel_cap, 1'b0};
            6'h02: r_rdata = addr;
            6'h03: r_rdata = count;
            6'h04: r_rdata = seed;
            6'h05: r_rdata = {16'd0, outst_max, 2'd0, err_resp, 1'b0, err, done, busy};
            6'h06: r_rdata = cycles;
            6'h07: r_rdata = b_ok;
            6'h08: r_rdata = b_err;
            6'h09: r_rdata = {18'd0, afi_wacount, afi_wcount};
            6'h0A: r_rdata = {16'd0, ts_rate};
            6'h0B: r_rdata = {ts_pts_step, 8'd0, ts_blk};
            6'h0C: r_rdata = ts_words;
            6'h0D: r_rdata = ts_stalls;
            6'h0E: r_rdata = w_stall;
            6'h0F: r_rdata = aw_stall;
            default: r_rdata = 32'd0;
        endcase
    end
endmodule
`default_nettype wire
