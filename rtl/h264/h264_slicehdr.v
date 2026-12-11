// h264_slicehdr: slice-header writer for the new mode A core (S3, Phase 6b
// R1, docs/h264-core.md §1, §4.4). On `start` (accepted when idle) it
// emits one transaction to the packer: the NAL token (start code + NAL
// header: nal_ref_idc 3, type 5 IDR / 1 non-IDR), then slice_header()
// as the core codes it (7.3.3, PPS/SPS of sim/hardh264/h264hdr.py):
// first_mb_in_slice 0, slice_type 0 (P) / 2 (I), pps id 0, frame_num u(4),
// idr_pic_id (IDR), num_ref_idx_active_override_flag 0 and
// ref_pic_list_reordering_flag_l0 0 (P), dec_ref_pic_marking (all 0),
// slice_qp_delta = qp - 26, disable_deblocking_filter_idc 1 if the PPS
// has deblocking_filter_control_present_flag (deblock_off).
// One element per word; s_last on the last one.
`timescale 1ns / 1ps
module h264_slicehdr (
    input             clk,
    input             rst,
    input             start,
    output            busy,
    input             idr,
    input             slice_p,
    input      [3:0]  frame_num,
    input      [15:0] idr_pic_id,
    input      [5:0]  qp,
    input             deblock_off,
    output            s_valid,
    input             s_ready,
    output reg [1:0]  s_cmd,
    output reg [31:0] s_bits,
    output reg [5:0]  s_len,
    output            s_last
);
    // latched fields
    reg        r_idr, r_p, r_dbk;
    reg [3:0]  r_fn;
    reg [15:0] r_id;
    reg [5:0]  r_qp;
    reg [3:0]  el;                  // element index
    reg        act;
    assign busy = act;
    assign s_valid = act;

    wire [16:0] idp1 = {1'b0, r_id} + 17'd1;
    reg  [4:0]  idm;
    integer     k;
    always @* begin
        idm = 5'd0;
        for (k = 0; k < 17; k = k + 1)
            if (idp1[k]) idm = k[4:0];
    end
    wire signed [6:0] qd = $signed({1'b0, r_qp}) - 7'sd26;
    wire [6:0]  qcn = (qd > 0) ? {qd[5:0], 1'b0} - 7'd1 : -{qd[5:0], 1'b0};   // se codeNum
    wire [7:0]  qx = {1'b0, qcn} + 8'd1;
    wire [2:0]  qm = qx[6] ? 3'd6 : qx[5] ? 3'd5 : qx[4] ? 3'd4 : qx[3] ? 3'd3 : qx[2] ? 3'd2 : qx[1] ? 3'd1 : 3'd0;

    // element list: 0 NAL, 1 first_mb, 2 slice_type, 3 pps, 4 frame_num,
    // 5 idr_pic_id, 6 override+reordering (P), 7 marking, 8 qp delta, 9 deblocking
    function present;
        input [3:0] e;
        input       i, p, d;
        begin
            case (e)
                4'd5: present = i;
                4'd6: present = p;
                4'd9: present = d;
                default: present = (e <= 4'd9);
            endcase
        end
    endfunction
    reg [3:0] nx;
    always @* begin
        nx = el + 4'd1;
        if (!present(nx, r_idr, r_p, r_dbk)) nx = nx + 4'd1;
        if (!present(nx, r_idr, r_p, r_dbk)) nx = nx + 4'd1;
    end
    assign s_last = act && (nx > 4'd9);

    always @* begin
        s_cmd = 2'd0;
        s_bits = 32'd0;
        s_len = 6'd1;
        case (el)
            4'd0: begin s_cmd = 2'd1; s_bits = r_idr ? 32'h65 : 32'h61; s_len = 6'd8; end
            4'd1: begin s_bits = 32'd1; s_len = 6'd1; end                       // ue(0)
            4'd2: begin s_bits = r_p ? 32'd1 : 32'd3; s_len = r_p ? 6'd1 : 6'd3; end   // ue(0) / ue(2)
            4'd3: begin s_bits = 32'd1; s_len = 6'd1; end                       // ue(0)
            4'd4: begin s_bits = {28'd0, r_fn}; s_len = 6'd4; end
            4'd5: begin s_bits = {15'd0, idp1}; s_len = {idm, 1'b1}; end        // ue(idr_pic_id)
            4'd6: begin s_bits = 32'd0; s_len = 6'd2; end
            4'd7: begin s_bits = 32'd0; s_len = r_idr ? 6'd2 : 6'd1; end
            4'd8: begin s_bits = {24'd0, qx}; s_len = {2'd0, qm, 1'b1}; end     // se(qp - 26)
            default: begin s_bits = 32'd2; s_len = 6'd3; end                    // ue(1)
        endcase
    end

    always @(posedge clk) begin
        if (rst)
            act <= 1'b0;
        else if (!act && start) begin
            act   <= 1'b1;
            el    <= 4'd0;
            r_idr <= idr;
            r_p   <= slice_p;
            r_dbk <= deblock_off;
            r_fn  <= frame_num;
            r_id  <= idr_pic_id;
            r_qp  <= qp;
        end else if (act && s_ready) begin
            el <= nx;
            if (nx > 4'd9)
                act <= 1'b0;
        end
    end
endmodule
