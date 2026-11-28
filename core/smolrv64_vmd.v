`default_nettype none

// smolrv64_vmd -- the vector unit's multiplies and divides (docs/PLAN-2026-11-25-vector.md §9): a
// uop the F stage holds until it is done. vmul, vmulh, vmulhu, vmulhsu, vmacc, vnmsac, vmadd, vnmsub,
// vsmul, the widening vwmul(u/su) and vwmacc(u/su/us), and vdiv(u), vrem(u).
//
// A multiply walks its register an element a cycle through one signed 65 x 65 multiplier (the
// operands sign- or zero-extended as the instruction asks), registered PIPE times (the DSP cascades'
// registers) with the element's index, accumulator and activity beside it, then the element's result
// (the low half, the high half, the accumulation, vsmul's rounding and saturation, a widening
// product) placed into vd (inactive, tail and prestart elements keep vd's). A divide is one
// restoring division of the magnitudes at SEW, an element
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
   localparam integer PIPE = 5;

   // the rounding increment of v >> d (d < 64), by vxrm
   function automatic rinc(input [63:0] v, input [5:0] d, input [1:0] rm);
      reg       lsb, half, rest;
      reg [5:0] d1;
      begin
         d1   = d - 6'd1;
         lsb  = v[d];
         half = (d == 6'd0) ? 1'b0 : v[d1];
         rest = (d <= 6'd1) ? 1'b0 : |(v & ~(~64'd0 << d1));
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
   reg [127:0] vd_q, vm_q, m1, m2, a1;
   reg [7:0]   vl_q, vs_q;
   reg [1:0]   rm_q;
   reg         busy;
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
   reg         mfin;                                         // a multiply's last element placed
   wire        fin = dv ? ({3'd0, de} == nel) : mfin;        // ...or a divide's
   // the control: clear first (a kill or a redirect drops the uop) ...
   always @(posedge clk) begin
      if (clear) begin busy <= 1'b0;  done <= 1'b0; end
      else if (start) begin busy <= 1'b1;  done <= 1'b0; end
      else if (busy & fin) begin busy <= 1'b0;  done <= 1'b1; end
   end
   // ... and the data, whatever the control does (a kill gates no enable here)
   always @(posedge clk) begin
      if (start) begin
         i_q <= insn;  p_q <= pos;  vd_q <= vd;  vm_q <= vm;  vl_q <= vl;
         vs_q <= pos[15] ? 8'd0 : {1'b0, vstart_csr};  rm_q <= vxrm;
         m1 <= sgi[0] ? vd : xs;  m2 <= ys;  a1 <= sgi[0] ? vb : vd;     // a divide's: vs2, vs1 (or the scalar)
      end
   end

   // ---- the products: element mi a cycle, its product registered PIPE times ----
   wire [7:0]  neo = wd ? nel >> 1 : nel;                    // the elements a uop writes
   wire [1:0]  wo  = wd ? sew + 2'd1 : sew;                  // ...at this width
   reg  [4:0]  mi;
   reg  [63:0] mx, my;
   reg  [7:0]  mei;
   always @* begin
      mx  = eg(m1, sew, dv ? de : mi);  my = eg(m2, sew, dv ? de : mi);   // a divide's element de, unsigned
      mx  = sg[5] ? sx(mx, sew) : mx;
      my  = sg[4] ? sx(my, sew) : my;
      mei = (wd ? (({5'd0, pr} << (3'd4 - {1'b0, sew})) >> 1) : ({5'd0, pr} << (3'd4 - {1'b0, sew}))) + {3'd0, mi};
   end
   reg  [127:0] pp  [0:PIPE-1];
   reg  [63:0]  pac [0:PIPE-1];
   reg  [4:0]   pj  [0:PIPE-1];
   reg  [PIPE-1:0] pv, pa;
   integer k;
   always @(posedge clk) begin
      if (start) begin mi <= 5'd0;  pv <= {PIPE{1'b0}}; end
      else begin
         pv <= {pv[PIPE-2:0], busy & ~dv & ({3'd0, mi} < neo)};
         if (busy & ~dv & ({3'd0, mi} < neo)) mi <= mi + 5'd1;
      end
      pp[0]  <= $signed({sg[5] & mx[63], mx}) * $signed({sg[4] & my[63], my});
      pac[0] <= eg(a1, wo, mi);  pj[0] <= mi;
      pa[0]  <= (mei >= vs_q) & (mei < vl_q) & (um | vm_q[mei[6:0]]);
      for (k = 1; k < PIPE; k = k + 1) begin pp[k] <= pp[k-1];  pac[k] <= pac[k-1];  pj[k] <= pj[k-1];  pa[k] <= pa[k-1]; end
   end

   // ---- the element's result, placed: the last stage's product pw, 2 * SEW bits ----
   wire [127:0] pw = pp[PIPE-1];
   wire [6:0]   wb = 7'd8 << sew;
   reg  [127:0] ph;
   reg  [63:0]  lo, hi, ac, z, ps;
   reg  [6:0]   tb;
   reg          s_e;
   always @* begin
      lo = zx(pw[63:0], sew);  ph = pw >> wb;  hi = zx(ph[63:0], sew);  ac = pac[PIPE-1];  s_e = 1'b0;
      ps = 64'd0;  tb = {wb[5:0], 1'b0} - 7'd2;
      if (wd) z = sg[2] ? pw[63:0] + ac : pw[63:0];
      else if (opi) begin
         // vsmul: (x * y + round) >> (SEW - 1); only the most negative squared saturates
         ps = (pw[63:0] >> (wb - 7'd1)) | (pw[127:64] << (7'd65 - wb));
         z  = zx(ps + {63'd0, rinc(pw[63:0], wb[5:0] - 6'd1, rm_q)}, sew);
         if (pw[tb] & ~pw[tb + 7'd1]) begin z = zx(~64'd0, sew) >> 1;  s_e = 1'b1; end
      end else if (sg[2]) z = sg[1] ? ac - lo : ac + lo;
      else z = sg[3] ? hi : lo;
   end
   // THE DESTINATION, vd with the elements placed as they finish (a multiply's or a divide's)
   reg  [127:0] mr;
   reg          msat;
   wire [7:0]   dei = ({5'd0, pr} << (3'd4 - {1'b0, sew})) + {3'd0, de};
   wire         dpl = busy & dv & (dc > dw);                 // a divide's element is placed
   reg  [63:0]  qq, rr;
   always @(posedge clk) begin
      if (start) begin mr <= vd;  msat <= 1'b0;  mfin <= 1'b0; end
      else if (dpl) begin
         if ((dei >= vs_q) & (dei < vl_q) & (um | vm_q[dei[6:0]])) mr <= ep(mr, sew, de, zx(f6[1] ? rr : qq, sew));
      end else if (pv[PIPE-1]) begin
         if (pa[PIPE-1]) begin mr <= ep(mr, wo, pj[PIPE-1], zx(z, wo));  msat <= msat | s_e; end
         if ({3'd0, pj[PIPE-1]} == neo - 8'd1) mfin <= 1'b1;
      end
   end

   // ---- the division: the magnitudes of element de, a quotient bit a cycle at SEW ----
   reg [63:0]  dq, dr, dd;                                   // the quotient (the dividend shifting out), remainder, divisor
   reg         nq, nr;                                       // the quotient's and the remainder's signs to restore
   reg [63:0]  x, y, xa, ya;
   reg [64:0]  t;
   always @* begin
      qq = nq ? -dq : dq;
      rr = nr ? -dr : dr;
      if (dd == 64'd0) qq = ~64'd0;                         // by zero: all ones; the remainder the dividend
   end
   always @(posedge clk) begin
      if (start) begin de <= 5'd0;  dc <= 7'd0; end
      else if (busy & dv) begin
         if (dc == 7'd0) begin
            x  = mx;  y = my;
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
            de <= de + 5'd1;  dc <= 7'd0;                    // placed (dpl)
         end
      end
   end

   always @(posedge clk) if (busy & fin) begin res <= mr;  sat <= ~dv & msat; end
endmodule

`default_nettype wire
