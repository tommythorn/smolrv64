`default_nettype none
// THE QUICK OPERATIONS (smolrv64_vdec.vh is_vq) of one uop, on a whole register in one cycle: add,
// subtract, reverse subtract, min/max, logic, compares, the widening add and subtract, and a gather's
// last pass (the scalar in every element), unmasked. x is vs2's register (vb), y vs1's (va) or the
// scalar (sc: the immediate, VH0's, or VH2's in a gather's last pass) in every element. ONE ADDER
// serves the arithmetic, the compares and min/max: the register's 16 bytes, each followed by a gap
// bit, in two halves (no element crosses the 64-bit boundary). A gap inside an element propagates the
// carry (1 + 0); a gap before an element's first byte starts the element (0 + 0 to add, 1 + 1 for a
// subtract's + 1), and its sum bit is the carry out of the element below it, as the half's last gap's
// (0 + 0) is. A compare and min/max subtract y from x with each element's sign bit flipped when
// signed, so an element's carry out is x >= y. The result keeps the old destination's (vd) bytes of
// elements before vstart (vs) and from vl on; a compare writes its mask bits of the body into vd. pos
// is the uop's place {.., SEW (14:13), .., r (2:0)}; a widening uop's SEW is the destination's, and
// its narrow operands' half of a register is r's low bit.
module smolrv64_vq
  (input  wire [31:0]  insn,
   input  wire [15:0]  pos,
   input  wire [127:0] va, vb, vd,
   input  wire [63:0]  sc,
   input  wire [7:0]   vl, vs,
   output reg  [127:0] res);
   wire [5:0]   op6 = insn[31:26];
   wire [2:0]   f3  = insn[14:12];
   wire [1:0]   sew = pos[14:13];
   wire         wd  = (f3[1:0] == 2'b10) & (op6[5:3] == 3'b110);    // widening (its place's SEW the destination's)
   wire         ws  = op6[0];
   wire [1:0]   ns  = sew - 2'd1;
   function automatic [127:0] half_ext(input [127:0] v, input p, input [1:0] w, input sg);
      reg [63:0] n;  integer q;
      begin
         n = p ? v[127:64] : v[63:0];
         half_ext = 128'd0;
         for (q = 0; q < 8; q = q + 1) if (w == 2'd1) half_ext[q*16 +: 16] = {{8{sg & n[q*8+7]}}, n[q*8 +: 8]};
         for (q = 0; q < 4; q = q + 1) if (w == 2'd2) half_ext[q*32 +: 32] = {{16{sg & n[q*16+15]}}, n[q*16 +: 16]};
         for (q = 0; q < 2; q = q + 1) if (w == 2'd3) half_ext[q*64 +: 64] = {{32{sg & n[q*32+31]}}, n[q*32 +: 32]};
      end
   endfunction
   wire [63:0]  scw = ~wd ? sc : ws ? (ns == 2'd0 ? {{56{sc[7]}}, sc[7:0]} : ns == 2'd1 ? {{48{sc[15]}}, sc[15:0]} : {{32{sc[31]}}, sc[31:0]})
                                    : (ns == 2'd0 ? {56'd0, sc[7:0]} : ns == 2'd1 ? {48'd0, sc[15:0]} : {32'd0, sc[31:0]});
   reg  [127:0] rep;
   always @* case (sew)
      2'd0:    rep = {16{scw[7:0]}};
      2'd1:    rep = {8{scw[15:0]}};
      2'd2:    rep = {4{scw[31:0]}};
      default: rep = {2{scw}};
   endcase
   wire [3:0]   msk = (4'd1 << sew) - 4'd1;
   wire [4:0]   nl  = 5'd4 - {3'd0, sew};
   wire         cmp = (op6[5:3] == 3'b011);
   wire         mm  = (op6[5:2] == 4'b0001);
   wire         rs  = (op6 == 6'b000011);
   wire         sb  = (op6 == 6'b000010) | cmp | mm | (wd & op6[1]);
   wire         sg  = (cmp | mm) & op6[0];
   wire         ci  = sb | rs;
   wire [127:0] x   = (wd & ~op6[2]) ? half_ext(vb, pos[0], sew, ws) : vb;
   wire [127:0] y   = (f3 == 3'b000) ? va : (f3 == 3'b010) ? half_ext(va, pos[0], sew, ws) : rep;
   reg  [127:0] sm, p, q, nw, mres;
   reg  [143:0] a, b;
   reg  [15:0]  eqb, eqt, ct, lt, ce;
   reg  [7:0]   ei;
   integer      i, k;
   always @* begin
      for (i = 0; i < 16; i = i + 1) sm[i*8 +: 8] = {sg & ((i[3:0] & msk) == msk), 7'd0};
      p = rs ? y : x ^ sm;
      q = rs ? ~x : sb ? ~(y ^ sm) : y;
      for (i = 0; i < 16; i = i + 1) begin
         a[i*9 +: 8] = p[i*8 +: 8];  b[i*9 +: 8] = q[i*8 +: 8];
         if ((i == 7) | (i == 15)) begin a[i*9+8] = 1'b0;  b[i*9+8] = 1'b0; end
         else if (((i[3:0] + 4'd1) & msk) == 4'd0) begin a[i*9+8] = ci;  b[i*9+8] = ci; end
         else begin a[i*9+8] = 1'b1;  b[i*9+8] = 1'b0; end
      end
   end
   wire [71:0]  slo = a[71:0] + b[71:0] + {71'd0, ci};
   wire [71:0]  shi = a[143:72] + b[143:72] + {71'd0, ci};
   wire [143:0] s   = {shi, slo};
   always @* begin
      for (i = 0; i < 16; i = i + 1) eqb[i] = (vb[i*8 +: 8] == y[i*8 +: 8]);
      for (i = 0; i < 16; i = i + 1) begin
         eqt[i] = 1'b1;
         for (k = 0; k < 16; k = k + 1) if ((k[3:0] & ~msk) == (i[3:0] & ~msk)) eqt[i] = eqt[i] & eqb[k];
         ct[i] = s[i*9+8];
         case (op6[2:0])
           3'b000:         ce[i] = eqt[i];
           3'b001:         ce[i] = ~eqt[i];
           3'b010, 3'b011: ce[i] = ~ct[i];
           3'b100, 3'b101: ce[i] = ~ct[i] | eqt[i];
           default:        ce[i] = ct[i] & ~eqt[i];
         endcase
      end
      for (i = 0; i < 16; i = i + 1) lt[i] = ~ct[i[3:0] | msk];
      for (i = 0; i < 16; i = i + 1)
         case (op6)
           6'b000000, 6'b000010, 6'b000011, 6'b110000, 6'b110001, 6'b110010, 6'b110011,
           6'b110100, 6'b110101, 6'b110110, 6'b110111: nw[i*8 +: 8] = s[i*9 +: 8];
           6'b000100, 6'b000101: nw[i*8 +: 8] = lt[i] ? vb[i*8 +: 8] : y[i*8 +: 8];
           6'b000110, 6'b000111: nw[i*8 +: 8] = lt[i] ? y[i*8 +: 8] : vb[i*8 +: 8];
           6'b001001:            nw[i*8 +: 8] = vb[i*8 +: 8] & y[i*8 +: 8];
           6'b001010:            nw[i*8 +: 8] = vb[i*8 +: 8] | y[i*8 +: 8];
           6'b001011:            nw[i*8 +: 8] = vb[i*8 +: 8] ^ y[i*8 +: 8];
           default:              nw[i*8 +: 8] = rep[i*8 +: 8];          // a gather's last pass
         endcase
      for (i = 0; i < 128; i = i + 1)
         mres[i] = ((i[7:0] >= vs) & (i[7:0] < vl) & ((i[7:0] >> nl) == {5'd0, pos[2:0]}))
                 ? ce[((i[3:0] << sew) | msk) & 4'd15] : vd[i];
      for (i = 0; i < 16; i = i + 1) begin
         ei = {1'b0, pos[2:0], i[3:0]} >> sew;
         res[i*8 +: 8] = ((ei >= vs) & (ei < vl)) ? nw[i*8 +: 8] : vd[i*8 +: 8];
      end
      if (cmp) res = mres;
   end
endmodule
