// s2_qarb: quantiser port arbiter of S2 (Phase 6b R2; docs/h264-core.md
// section 5, "no deadlock by design").
//
// Requesters: 0 AC block (4 rows), 1 luma DC, 2 Cb DC, 3 Cr DC (one Q or D
// transaction each). Fixed priority 1 > 2 > 3 > 0 (DC first, it gates
// reconstruction); a grant is held until the owner's done. A transaction
// may last one cycle (grant and done together: busy is not set).
//
// rq comes from s2_xform with the coefficient-FIFO credit already applied;
// each requester writes the port only under its own grant and pulses done
// with its last row. gnt is combinational from rq while the port is free,
// so the granted requester writes its first row in the grant cycle.
//
// Formal proof: formal/s2_arb/ (one-hot grant, grant only to a requester,
// grant held to the end of the transaction, bounded response).
`timescale 1ps / 1ps
module s2_qarb (
    input             clk,
    input             rst,
    input  [3:0]      rq,
    input  [3:0]      done,
    output [3:0]      gnt,
    output reg        busy,             // a multi-cycle transaction is open
    output reg [3:0]  owner             // its requester (valid while busy)
);
    wire [3:0]  pick = rq[1] ? 4'b0010 : rq[2] ? 4'b0100 : rq[3] ? 4'b1000 : rq[0] ? 4'b0001 : 4'b0000;
`ifdef S2_BROKEN_ARB
    // deliberately broken: the grant is not held (a DC transaction can cut into an AC block)
    assign gnt = pick;
`else
    assign gnt = busy ? owner : pick;
`endif
    always @(posedge clk)
        if (rst)
            busy <= 1'b0;
        else if (!busy) begin
            if (|pick && !(|(pick & done))) begin
                busy <= 1'b1;
                owner <= pick;
            end
        end else if (|(owner & done))
            busy <= 1'b0;
endmodule
