`default_nettype none

// smolrv64_vmd -- the vector unit's multiplies and divides (docs/PLAN-2026-11-25-vector.md §9): a
// uop the F stage holds until it is done. vmul, vmulh, vmulhu, vmulhsu, vmacc, vnmsac, vmadd, vnmsub,
// vsmul, the widening vwmul(u/su) and vwmacc(u/su/us), and vdiv(u), vrem(u).
//
// A multiply takes its whole register at once: a bank of multipliers per SEW at its own widths (16
// of 9 x 9, 8 of 17 x 17, 4 of 33 x 33; the operands sign- or zero-extended as the instruction asks;
// SEW 64's two elements a pass each through the 33 x 33 bank, a half by a half, summed a cycle later)
// forms every element's product, registered as deep as its bank's width needs (bdep: the DSP
// cascades' registers, 1 at SEW 8 and 16, 3 at 32; PIPE at 64, its two passes and the sum), then each element's
// result (the low half, the high half, the accumulation, vsmul's rounding and saturation, a widening
// product) is placed into vd as the result, in one cycle (inactive, tail and prestart elements keep
// vd's): done is up bdep + 2 cycles after start. A divide is one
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
   // bank b's depth: its products registered bdep(b) times
   function automatic integer bdep(input integer b);
      bdep = (b < 2) ? 1 : (b == 2) ? 3 : PIPE;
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
   reg  [5:0]  sg;                                           // sgn's pairing, registered at start
   wire [1:0]  sew = p_q[14:13];
   wire [2:0]  pr  = p_q[2:0];
   wire [7:0]  nel = 8'd16 >> sew;
   reg  [4:0]  de;                                           // a divide's element
   reg  [6:0]  dc;                                           // ...and its cycle: 0 load, 1 .. SEW bits, then place
   wire [6:0]  dw  = 7'd8 << sew;
   reg  [PIPE-1:0] pv;                                       // a multiply's products, a bit a stage
   wire        mlast = pv[bdep(sew) - 1];                    // ...at its bank's last
   wire        fin = dv ? ({3'd0, de} == nel) : mlast;       // a divide's last element placed
   // the control: clear first (a kill or a redirect drops the uop) ...
   always @(posedge clk) begin
      if (clear) begin busy <= 1'b0;  done <= 1'b0; end
      else if (start) begin busy <= 1'b1;  done <= 1'b0; end
      else if (busy & fin) begin busy <= 1'b0;  done <= 1'b1; end
   end
   // ... and the data, whatever the control does (a kill gates no enable here)
   always @(posedge clk) begin
      if (start) begin
         i_q <= insn;  p_q <= pos;  sg <= sgi;  vd_q <= vd;  vm_q <= vm;  vl_q <= vl;
         vs_q <= pos[15] ? 8'd0 : {1'b0, vstart_csr};  rm_q <= vxrm;
         m1 <= sgi[0] ? vd : xs;  m2 <= ys;  a1 <= sgi[0] ? vb : vd;     // a divide's: vs2, vs1 (or the scalar)
      end
   end

   // ---- the products: every element at once, a bank per SEW, registered bdep times ----
   reg         iss;                                          // the uop's products issued
   reg         ps;                                           // ...its pass: SEW 64 takes two
   always @(posedge clk) begin
      if (start) begin iss <= 1'b0;  ps <= 1'b0;  pv <= {PIPE{1'b0}}; end
      else begin
         pv <= {pv[PIPE-2:0], busy & ~dv & ~iss};
         if (busy & ~dv) begin ps <= 1'b1;  iss <= (sew != 2'd3) | ps; end
      end
   end
   // a divide's element de, extended
   reg  [63:0] mx, my;
   always @* begin
      mx = eg(m1, sew, de);  my = eg(m2, sew, de);
      mx = sg[5] ? sx(mx, sew) : mx;
      my = sg[4] ? sx(my, sew) : my;
   end
   // SEW 64 runs through the 33 x 33 bank in two passes, an element a pass (ea, eb): multiplier k
   // takes m1's high half when k[1], m2's when k[0] (a low half unsigned), and a pass's four partial
   // products sum into the element's 128-bit product a cycle behind the bank (bank 3's c1, c0)
   wire [63:0]  ea = ps ? m1[127:64] : m1[63:0];
   wire [63:0]  eb = ps ? m2[127:64] : m2[63:0];
   // bank b: n = 16 >> b elements of w = 8 << b bits; element e's 2w-bit product at bits e * 2w of
   // pd[b], and its result: element e at w (or, widening, element e < n / 2 at 2w, of the narrow
   // half the uop took), placed when active, with vsmul's saturation
   wire [255:0] pd [0:3];
   wire [127:0] br [0:3];
   wire [3:0]   bs;
   genvar gb;
   generate for (gb = 0; gb < 4; gb = gb + 1) begin : bank
      localparam integer W = 8 << gb, N = 16 >> gb, P = bdep(gb);
      integer      e, kk;
      if (gb < 3) begin : mul
         reg  [255:0]       q [0:P-1];
         reg  [N*(W+1)-1:0] xo, yo;                          // each multiplier's operands, extended
         always @* begin
            for (e = 0; e < N; e = e + 1) begin
               xo[e*(W+1) +: W+1] = {sg[5] & m1[e*W+W-1], m1[e*W +: W]};
               yo[e*(W+1) +: W+1] = {sg[4] & m2[e*W+W-1], m2[e*W +: W]};
            end
            if ((gb == 2) && (sew == 2'd3))
               for (e = 0; e < 4; e = e + 1) begin
                  xo[e*33 +: 33] = e[1] ? {sg[5] & ea[63], ea[63:32]} : {1'b0, ea[31:0]};
                  yo[e*33 +: 33] = e[0] ? {sg[4] & eb[63], eb[63:32]} : {1'b0, eb[31:0]};
               end
         end
         always @(posedge clk) begin
            for (e = 0; e < N; e = e + 1)
               q[0][e*2*W +: 2*W] <= $signed(xo[e*(W+1) +: W+1]) * $signed(yo[e*(W+1) +: W+1]);
            for (kk = 1; kk < P; kk = kk + 1) q[kk] <= q[kk-1];
         end
         assign pd[gb] = q[P-1];
      end else begin : sum
         // a pass's partials {hh, hl, lh, ll} out of bank 2; a signed half's partial extends its sign
         wire [63:0]  ll = pd[2][63:0], lh = pd[2][127:64], hl = pd[2][191:128], hh = pd[2][255:192];
         wire [127:0] cs = {hh, ll} + {{32{sg[4] & lh[63]}}, lh, 32'd0} + {{32{sg[5] & hl[63]}}, hl, 32'd0};
         reg  [127:0] c0, c1;                                // element 0's, element 1's
         always @(posedge clk) begin c1 <= cs;  c0 <= c1; end
         assign pd[gb] = {c1, c0};
      end
      reg  [127:0] r;
      reg          s;
      reg  [2*W-1:0] p, pa;
      reg  [W-1:0] lo, hi, ac, z;
      reg  [W:0]   ps;
      reg  [7:0]   ix;
      reg          act, rnd;
      always @* begin
         r = vd_q;  s = 1'b0;  p = {2*W{1'b0}};  pa = {2*W{1'b0}};  lo = {W{1'b0}};  hi = {W{1'b0}};
         ac = {W{1'b0}};  z = {W{1'b0}};  ps = {(W+1){1'b0}};  ix = 8'd0;  act = 1'b0;  rnd = 1'b0;
         if (wd) begin
            for (e = 0; e < N / 2; e = e + 1) begin
               p   = pd[gb][e*2*W +: 2*W];
               pa  = a1[e*2*W +: 2*W];
               ix  = ({5'd0, pr} << (3 - gb)) + e[7:0];
               act = (ix >= vs_q) & (ix < vl_q) & (um | vm_q[ix[6:0]]);
               if (act) r[e*2*W +: 2*W] = sg[2] ? p + pa : p;
            end
         end else begin
            for (e = 0; e < N; e = e + 1) begin
               p   = pd[gb][e*2*W +: 2*W];
               lo  = p[W-1:0];  hi = p[2*W-1:W];  ac = a1[e*W +: W];
               ix  = ({5'd0, pr} << (4 - gb)) + e[7:0];
               act = (ix >= vs_q) & (ix < vl_q) & (um | vm_q[ix[6:0]]);
               if (opi) begin
                  // vsmul: (x * y + round) >> (SEW - 1); only the most negative squared saturates
                  ps  = p[2*W-1:W-1];
                  case (rm_q)
                    2'd0:    rnd = p[W-2];
                    2'd1:    rnd = p[W-2] & ((|p[W-3:0]) | p[W-1]);
                    2'd2:    rnd = 1'b0;
                    default: rnd = ~p[W-1] & (p[W-2] | (|p[W-3:0]));
                  endcase
                  z = ps[W-1:0] + {{(W-1){1'b0}}, rnd};
                  if (p[2*W-2] & ~p[2*W-1]) begin z = {1'b0, {(W-1){1'b1}}};  s = s | act; end
               end else if (sg[2]) z = sg[1] ? ac - lo : ac + lo;
               else z = sg[3] ? hi : lo;
               if (act) r[e*W +: W] = z;
            end
         end
      end
      assign br[gb] = r;
      assign bs[gb] = s;
   end endgenerate
   // a divide's destination, vd with the elements placed as they finish
   reg  [127:0] mr;
   wire [7:0]   dei = ({5'd0, pr} << (3'd4 - {1'b0, sew})) + {3'd0, de};
   wire         dpl = busy & dv & (dc > dw);                 // a divide's element is placed
   reg  [63:0]  qq, rr;
   always @(posedge clk) begin
      if (start) mr <= vd;
      else if (dpl & (dei >= vs_q) & (dei < vl_q) & (um | vm_q[dei[6:0]])) mr <= ep(mr, sew, de, zx(f6[1] ? rr : qq, sew));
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

   always @(posedge clk) if (busy & fin) begin res <= dv ? mr : br[sew];  sat <= ~dv & bs[sew]; end
endmodule

`default_nettype wire
