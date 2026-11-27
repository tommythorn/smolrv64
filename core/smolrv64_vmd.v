`default_nettype none

// smolrv64_vmd -- the vector unit's multiplies and divides (docs/PLAN-2026-11-25-vector.md §9): a
// uop the F stage holds until it is done. vmul, vmulh, vmulhu, vmulhsu, vmacc, vnmsac, vmadd, vnmsub,
// vsmul, the widening vwmul(u/su) and vwmacc(u/su/us), and vdiv(u), vrem(u).
//
// A multiply takes every element's product at once, a signed (SEW+1) x (SEW+1) product a lane of
// its SEW's multiplier (the operands sign- or zero-extended as the instruction asks; 2 * SEW bits
// kept), registered PIPE times (the DSP cascades' registers), then the element's result (the low
// half, the high half, the accumulation, vsmul's rounding and saturation) merged into vd (inactive,
// tail and prestart elements keep vd's), at the constant width of each SEW's copy of that logic,
// the uop's SEW picking one. A divide is one restoring division of the magnitudes at SEW, an element
// at a time: a cycle to load it, a quotient bit a cycle, a cycle to place its result. start loads a
// uop (its first cycle in F); done holds its result until clear (the F stage takes it, or drops it:
// a kill or a redirect).
module smolrv64_vmd
  (input  wire         clk,
   input  wire         start,
   input  wire         clear,
   input  wire [31:0]  insn,
   input  wire [15:0]  pos,
   input  wire [127:0] va, vb, vm, vd,
   input  wire [63:0]  s1,
   input  wire [7:0]   vl,
   input  wire [6:0]   vstart_csr,
   input  wire [1:0]   vxrm,
   output reg          done,
   output reg  [127:0] res,
   output reg          sat);
`include "smolrv64_vdec.vh"
`include "smolrv64_velem.vh"
   localparam integer PIPE = 3;

   function automatic rinc(input [127:0] v, input [6:0] d, input [1:0] rm);
      reg lsb, half, rest;
      begin
         lsb  = v[d];
         half = (d == 7'd0) ? 1'b0 : v[d - 7'd1];
         rest = (d <= 7'd1) ? 1'b0 : |(v & ((128'd1 << (d - 7'd1)) - 128'd1));
         case (rm)
           2'd0:    rinc = half;
           2'd1:    rinc = half & (rest | lsb);
           2'd2:    rinc = 1'b0;
           default: rinc = ~lsb & (half | rest);
         endcase
      end
   endfunction
   // the operands' pairing: {m1 signed, m2 signed, the high half, an accumulation, it subtracts, m1 is vd}
   function automatic [5:0] sgn(input [5:0] f, input oi);
      if (oi) sgn = 6'b110000;                               // vsmul
      else case (f)
        6'b100100: sgn = 6'b001000;                          // vmulhu
        6'b100101: sgn = 6'b110000;                          // vmul
        6'b100110: sgn = 6'b101000;                          // vmulhsu: vs2 signed, vs1 unsigned
        6'b100111: sgn = 6'b111000;                          // vmulh
        6'b101001: sgn = 6'b110101;                          // vmadd: vs1 * vd + vs2
        6'b101011: sgn = 6'b110111;                          // vnmsub: -(vs1 * vd) + vs2
        6'b101101: sgn = 6'b110100;                          // vmacc: vs1 * vs2 + vd
        6'b101111: sgn = 6'b110110;                          // vnmsac: -(vs1 * vs2) + vd
        6'b111000: sgn = 6'b000000;                          // vwmulu
        6'b111010: sgn = 6'b100000;                          // vwmulsu: vs2 signed
        6'b111011: sgn = 6'b110000;                          // vwmul
        6'b111100: sgn = 6'b000100;                          // vwmaccu
        6'b111101: sgn = 6'b110100;                          // vwmacc
        6'b111110: sgn = 6'b100100;                          // vwmaccus: vs2 signed, rs1 unsigned
        6'b111111: sgn = 6'b010100;                          // vwmaccsu: vs1 signed, vs2 unsigned
        default:   sgn = 6'b000000;
      endcase
   endfunction

   // ---- the uop as it starts: its operands ----
   wire [2:0]  f3i = insn[14:12];
   wire        oii = (f3i == 3'b000) | (f3i == 3'b100);      // OPIVV / OPIVX: vsmul
   wire        sxi = (f3i == 3'b100) | (f3i == 3'b110);      // .vx
   wire [5:0]  sgi = sgn(insn[31:26], oii);
   wire        wdi = ~oii & (insn[31:29] == 3'b111);         // widening
   wire [1:0]  swi = pos[14:13];
   // the scalar in every lane
   wire [127:0] srep = (swi == 2'd0) ? {16{s1[7:0]}} : (swi == 2'd1) ? {8{s1[15:0]}} : (swi == 2'd2) ? {4{s1[31:0]}} : {2{s1}};
   wire [127:0] xs = wdi ? (vb >> {pos[0], 6'd0}) : vb;     // a widening uop's half: narrow lanes 0 ..
   wire [127:0] ys = sxi ? srep : wdi ? (va >> {pos[0], 6'd0}) : va;
   integer     j;

   // ---- the held uop ----
   reg [31:0]  i_q;
   reg [15:0]  p_q;
   reg [127:0] vd_q, vm_q, m1, m2, a1, dvb, dva;
   reg [7:0]   vl_q, vs_q;
   reg [1:0]   rm_q;
   reg         busy;
   reg [6:0]   cyc;
   initial begin busy = 1'b0;  done = 1'b0; end
   wire [5:0]  f6  = i_q[31:26];
   wire [2:0]  f3  = i_q[14:12];
   wire        um  = i_q[25];
   wire        opi = (f3 == 3'b000) | (f3 == 3'b100);
   wire        dv  = ~opi & (f6[5:2] == 4'b1000);
   wire        wd  = ~opi & (f6[5:3] == 3'b111);
   wire [5:0]  sg  = sgn(f6, opi);
   wire [1:0]  sew = p_q[14:13];
   wire [2:0]  pr  = p_q[2:0];
   wire [7:0]  nel = 8'd16 >> sew;
   reg  [4:0]  de;                                           // a divide's element
   reg  [6:0]  dc;                                           // ...and its cycle: 0 load, 1 .. SEW bits, then place
   wire [6:0]  dw  = 7'd8 << sew;
   wire        fin = dv ? ({3'd0, de} == nel) : (cyc == PIPE[6:0] + 7'd2);   // a divide: its last element placed
   // the control: clear first (a kill or a redirect drops the uop) ...
   always @(posedge clk) begin
      if (clear) begin busy <= 1'b0;  done <= 1'b0; end
      else if (start) begin busy <= 1'b1;  done <= 1'b0; end
      else if (busy & fin) begin busy <= 1'b0;  done <= 1'b1; end
   end
   // ... and the data, whatever the control does (a kill gates no enable here)
   always @(posedge clk) begin
      cyc <= start ? 7'd0 : cyc + 7'd1;
      if (start) begin
         i_q <= insn;  p_q <= pos;  vd_q <= vd;  vm_q <= vm;  vl_q <= vl;
         vs_q <= pos[15] ? 8'd0 : {1'b0, vstart_csr};  rm_q <= vxrm;
         m1 <= sgi[0] ? vd : xs;  m2 <= ys;  a1 <= sgi[0] ? vb : vd;  dvb <= vb;  dva <= ys;
      end
   end

   // ---- the products: a lane of each SEW's multiplier, registered PIPE times ----
   reg [15:0]  p8  [0:PIPE-1][0:15];
   reg [31:0]  p16 [0:PIPE-1][0:7];
   reg [63:0]  p32 [0:PIPE-1][0:3];
   reg [127:0] p64 [0:PIPE-1][0:1];
   integer k;
   always @(posedge clk) begin
      for (j = 0; j < 16; j = j + 1)
         p8[0][j] <= $signed({sg[5] & m1[8*j+7], m1[8*j +: 8]}) * $signed({sg[4] & m2[8*j+7], m2[8*j +: 8]});
      for (j = 0; j < 8; j = j + 1)
         p16[0][j] <= $signed({sg[5] & m1[16*j+15], m1[16*j +: 16]}) * $signed({sg[4] & m2[16*j+15], m2[16*j +: 16]});
      for (j = 0; j < 4; j = j + 1)
         p32[0][j] <= $signed({sg[5] & m1[32*j+31], m1[32*j +: 32]}) * $signed({sg[4] & m2[32*j+31], m2[32*j +: 32]});
      for (j = 0; j < 2; j = j + 1)
         p64[0][j] <= $signed({sg[5] & m1[64*j+63], m1[64*j +: 64]}) * $signed({sg[4] & m2[64*j+63], m2[64*j +: 64]});
      for (k = 1; k < PIPE; k = k + 1) begin
         for (j = 0; j < 16; j = j + 1) p8[k][j] <= p8[k-1][j];
         for (j = 0; j < 8; j = j + 1)  p16[k][j] <= p16[k-1][j];
         for (j = 0; j < 4; j = j + 1)  p32[k][j] <= p32[k-1][j];
         for (j = 0; j < 2; j = j + 1)  p64[k][j] <= p64[k-1][j];
      end
   end

   // ---- the division: the magnitudes of element de, a quotient bit a cycle at SEW ----
   reg [63:0]  dq, dr, dd;                                   // the quotient (the dividend shifting out), remainder, divisor
   reg         nq, nr;                                       // the quotient's and the remainder's signs to restore
   reg [127:0] dres;                                         // the elements placed so far
   reg [63:0]  x, y, xa, ya, qq, rr;
   reg [64:0]  t;
   reg [7:0]   dei;
   always @(posedge clk) begin
      if (start) begin de <= 5'd0;  dc <= 7'd0;  dres <= vd; end
      else if (busy & dv) begin
         if (dc == 7'd0) begin
            x  = eg(dvb, sew, de);
            y  = eg(dva, sew, de);
            xa = sx(x, sew);  ya = sx(y, sew);
            nq <= f6[0] & (xa[63] ^ ya[63]);  nr <= f6[0] & xa[63];          // vdiv, vrem: signed
            if (f6[0] & xa[63]) x = zx(-x, sew);
            if (f6[0] & ya[63]) y = zx(-y, sew);
            dq <= x << (7'd64 - dw);                         // top-aligned: its bits shift out
            dd <= y;  dr <= 64'd0;  dc <= 7'd1;
         end else if (dc <= dw) begin
            t = {dr, dq[63]} - {1'b0, dd};
            if (~t[64]) begin dr <= t[63:0];  dq <= {dq[62:0], 1'b1}; end
            else begin dr <= {dr[62:0], dq[63]};  dq <= {dq[62:0], 1'b0}; end
            dc <= dc + 7'd1;
         end else begin
            dei = ({5'd0, pr} << (3'd4 - {1'b0, sew})) + {3'd0, de};
            qq  = nq ? -dq : dq;
            rr  = nr ? -dr : dr;
            if (dd == 64'd0) qq = ~64'd0;                   // by zero: all ones; the remainder the dividend
            if ((dei >= vs_q) & (dei < vl_q) & (um | vm_q[dei[6:0]])) dres <= ep(dres, sew, de, zx(f6[1] ? rr : qq, sew));
            de <= de + 5'd1;  dc <= 7'd0;
         end
      end
   end

   // ---- the result, merged, registered as the sequence finishes: a copy per SEW ----
   wire [127:0] w_r [0:3];
   wire [3:0]   w_s;
   genvar gw;
   generate for (gw = 0; gw < 4; gw = gw + 1) begin : sw
      localparam [1:0] SW = gw;
      localparam [6:0] WB = 7'd8 << gw;
      localparam integer NE = 16 >> gw;
      reg [127:0] r_e, pw, ph, ps;
      reg [63:0]  lo, hi, ac, z;
      reg [7:0]   ei;
      reg         act, s_e;
      integer     jj;
      always @* begin
         r_e = vd_q;  s_e = 1'b0;  lo = 64'd0;  hi = 64'd0;  ac = 64'd0;  z = 64'd0;
         pw = 128'd0;  ph = 128'd0;  ps = 128'd0;  ei = 8'd0;  act = 1'b0;
         for (jj = 0; jj < NE; jj = jj + 1) begin
            // lane jj's product, 2 * SEW bits
            pw = (gw == 0) ? {112'd0, p8[PIPE-1][jj]} : (gw == 1) ? {96'd0, p16[PIPE-1][jj & 7]}
               : (gw == 2) ? {64'd0, p32[PIPE-1][jj & 3]} : p64[PIPE-1][jj & 1];
            if (wd) begin
               // register pr of the 2 * SEW group: its n / 2 wide elements, the products of lanes 0 ..
               if ((jj < NE / 2) && (gw < 3)) begin
                  ei  = (({5'd0, pr} << (4 - gw)) >> 1) + jj[7:0];
                  act = (ei >= vs_q) & (ei < vl_q) & (um | vm_q[ei[6:0]]);
                  z   = pw[63:0];
                  if (sg[2]) z = z + eg(a1, SW + 2'd1, jj[4:0]);
                  if (act) r_e = ep(r_e, SW + 2'd1, jj[4:0], zx(z, SW + 2'd1));
               end
            end else begin
               ei  = ({5'd0, pr} << (4 - gw)) + jj[7:0];
               act = (ei >= vs_q) & (ei < vl_q) & (um | vm_q[ei[6:0]]);
               lo  = zx(pw[63:0], SW);
               ph  = pw >> WB;
               hi  = zx(ph[63:0], SW);
               if (opi) begin
                  // vsmul: (x * y + round) >> (SEW - 1); only the most negative squared saturates
                  ps = (pw >> (WB - 7'd1)) + {127'd0, rinc(pw, WB - 7'd1, rm_q)};
                  z  = zx(ps[63:0], SW);
                  if (pw[2 * WB - 2] & ~pw[2 * WB - 1]) begin z = zx(~64'd0, SW) >> 1;  if (act) s_e = 1'b1; end
               end else if (sg[2]) begin
                  ac = eg(a1, SW, jj[4:0]);
                  z  = sg[1] ? ac - lo : ac + lo;
               end else z = sg[3] ? hi : lo;
               if (act) r_e = ep(r_e, SW, jj[4:0], zx(z, SW));
            end
         end
      end
      assign w_r[gw] = r_e;  assign w_s[gw] = s_e;
   end endgenerate
   always @(posedge clk) if (busy & fin) begin res <= dv ? dres : w_r[sew];  sat <= ~dv & w_s[sew]; end
endmodule

`default_nettype wire
