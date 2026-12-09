module top_override (input x, output y);
  g #(.N(2)) u (.x(x), .y(y));
endmodule
