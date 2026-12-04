`default_nettype none

// smolrv64_vmd -- the vector unit's multiplies, divides and shifts (docs/PLAN-2026-11-25-vector.md
// §9): a unit the F stage hands a uop and moves on. vmul, vmulh, vmulhu, vmulhsu, vmacc, vnmsac,
// vmadd, vnmsub, vsmul, the widening vwmul(u/su) and vwmacc(u/su/us), vdiv(u), vrem(u), and the
// shifts: vsll, vsrl, vsra, vssrl, vssra and the narrowing vnsrl, vnsra, vnclipu, vnclip.
//
// It holds up to NQ uops, from start to return, each in a slot: its tag, the register its result
// starts from (vd, which becomes the result), the accumulation's addend, its elements' activity
// (masked, prestart and tail, decided as it starts) and its decode. Results return in the order the
// uops started (rv, res, rtag; ret takes the oldest): a uop starts behind others only at their SEW,
// through the same depth, and a divide or a SEW-64 multiply runs alone.
//
// A multiply takes its whole register at once: a bank of multipliers per SEW at its own widths (16
// of 9 x 9, 8 of 17 x 17, 4 of 33 x 33; the operands sign- or zero-extended as the instruction asks;
// SEW 64's two elements a pass each through the 33 x 33 bank, a half by a half, summed a cycle later)
// forms every element's product, registered as deep as its bank's width needs (bdep: the DSP
// cascades' registers, 1 at SEW 8 and 16, 3 at 32; PIPE at 64, its two passes and the sum), then each
// element's result (the low half, the high half, the accumulation, vsmul's rounding and saturation, a
// widening product) is placed into its slot's register in one cycle: a uop's result is ready bdep + 2
// cycles after it starts, and a uop at the same SEW may start every cycle (SEW 64 every PIPE + 2). A
// divide is one restoring division of the magnitudes at SEW, an element at a time: a cycle to load
// it, a quotient bit a cycle, a cycle to place its result. flush (a redirect) drops every uop.
//
// A SHIFT is a multiply by a power of two, each element's from its amount k (vs1's element, the
// scalar or the immediate, its low log2 W bits at the element's width W): a left shift is the low
// half of x * 2^k; a right shift is vsmul's window of x * 2^(W - 1 - k), bits W - 1 .. 2W - 2 (x
// signed for vsra, vssra, vnsra and vnclip), rounded by vxrm from the bits below it for vssrl, vssra
// and the clips. A narrowing uop (h, r) runs at its bank of W = 2 * SEW: its source register's
// elements, shifted (and clipped to SEW), become half h of destination register r.
module smolrv64_vmd
  #(parameter integer TW = 8)
  (input  wire          clk,
   input  wire          flush,
   input  wire          start,
   input  wire [31:0]   insn,
   input  wire [15:0]   pos,
   input  wire [127:0]  va, vb, vm, vd,
   input  wire [63:0]   s1,
   input  wire [7:0]    vl,
   input  wire [6:0]    vstart_csr,
   input  wire [1:0]    vxrm,
   input  wire [TW-1:0] tag,
   output wire          ready,     // the unit takes the uop offered (insn, pos) this cycle
   output wire          busy,      // a uop is in the unit
   output wire          rv,        // the oldest uop's result is ready ...
   input  wire          ret,       // ... and taken
   output wire [TW-1:0] rtag,
   output wire [127:0]  res,
   output wire          sat);
`include "smolrv64_vdec.vh"
`include "smolrv64_velem.vh"
   localparam integer PIPE = 5;
   localparam integer NQ   = 8;
   localparam integer QB   = $clog2(NQ);                     // a slot's index bits; a pointer has one more
   localparam [QB:0]  P1   = 1;
   // bank b's depth: its products registered bdep(b) times
   function automatic integer bdep(input integer b);
      bdep = (b < 2) ? 1 : (b == 2) ? 3 : PIPE;
   endfunction

   // a narrowing uop's amounts: narrow lanes 0 .. of SEW sw, each into a lane of 2 * SEW
   function automatic [127:0] spr(input [127:0] v, input [1:0] sw);
      integer e;
      begin
         spr = 128'd0;
         if (sw == 2'd0)      for (e = 0; e < 8; e = e + 1) spr[e*16 +: 16] = {8'd0, v[e*8 +: 8]};
         else if (sw == 2'd1) for (e = 0; e < 4; e = e + 1) spr[e*32 +: 32] = {16'd0, v[e*16 +: 16]};
         else                 for (e = 0; e < 2; e = e + 1) spr[e*64 +: 64] = {32'd0, v[e*32 +: 32]};
      end
   endfunction
   // a shift's multiplier: each lane of W = 8 << b bits 2^k (left) or 2^(W - 1 - k), k its low log2 W bits
   function automatic [127:0] ohot(input [127:0] v, input [1:0] b, input lf);
      integer e;
      begin
         ohot = 128'd0;
         if (b == 2'd0)      for (e = 0; e < 16; e = e + 1) ohot[e*8 +: 8]   = 8'd1 << (v[e*8 +: 3] ^ {3{~lf}});
         else if (b == 2'd1) for (e = 0; e < 8; e = e + 1)  ohot[e*16 +: 16] = 16'd1 << (v[e*16 +: 4] ^ {4{~lf}});
         else if (b == 2'd2) for (e = 0; e < 4; e = e + 1)  ohot[e*32 +: 32] = 32'd1 << (v[e*32 +: 5] ^ {5{~lf}});
         else                for (e = 0; e < 2; e = e + 1)  ohot[e*64 +: 64] = 64'd1 << (v[e*64 +: 6] ^ {6{~lf}});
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

   // ---- the uop offered: its operands, decode and elements' activity ----
   wire [2:0]  f3i = insn[14:12];
   wire        oii = (f3i == 3'b000) | (f3i == 3'b100) | (f3i == 3'b011);   // OPIVV / OPIVX / OPIVI
   wire        shi = oii & (insn[31:26] != 6'b100111);       // a shift (else vsmul)
   wire        nri = shi & (insn[31:28] == 4'b1011);         // ...narrowing
   wire        lfi = shi & (insn[31:26] == 6'b100101);       // ...vsll
   wire        sxi = (f3i == 3'b100) | (f3i == 3'b110) | (f3i == 3'b011);   // .vx, .vi
   wire [5:0]  sgi = shi ? {insn[26] & ~lfi, 5'b00000} : sgn(insn[31:26], oii);
   wire        wdi = ~oii & (insn[31:29] == 3'b111);         // widening
   wire        dvi = ~oii & (insn[31:28] == 4'b1000);        // a divide
   wire [1:0]  swi = pos[14:13];
   wire [1:0]  bwi = swi + {1'b0, nri};                      // its bank's SEW
   wire        xi  = dvi | (bwi == 2'd3);                    // it runs alone
   // the scalar (a .vi's unsigned immediate) in every lane of the bank
   wire [63:0]  sci  = (f3i == 3'b011) ? {59'd0, insn[19:15]} : s1;
   wire [127:0] srep = (bwi == 2'd0) ? {16{sci[7:0]}} : (bwi == 2'd1) ? {8{sci[15:0]}} : (bwi == 2'd2) ? {4{sci[31:0]}} : {2{sci}};
   wire [127:0] xs = wdi ? (vb >> {pos[0], 6'd0}) : vb;     // a widening uop's half: narrow lanes 0 ..
   wire [127:0] ys = sxi ? srep : wdi ? (va >> {pos[0], 6'd0}) : nri ? spr(va >> {pos[9], 6'd0}, swi) : va;
   // element e of the uop (at its SEW; a widening uop's e < 8 >> SEW, a narrowing one's at its bank)
   // is element ix0 + e of the instruction: active at or past vstart, below vl and where the mask (or
   // no mask) says
   wire [7:0]   ix0 = nri ? ({4'd0, pos[2:0], pos[9]} << (3'd3 - {1'b0, swi}))
                          : ({5'd0, pos[2:0]} << ((wdi ? 3'd3 : 3'd4) - {1'b0, swi}));
   wire [7:0]   vsi = pos[15] ? 8'd0 : {1'b0, vstart_csr};
   wire [127:0] vmx = vm >> ix0;
   reg  [15:0]  acti;
   integer      j;
   always @* for (j = 0; j < 16; j = j + 1)
      acti[j] = (ix0 + j[7:0] >= vsi) & (ix0 + j[7:0] < vl) & (insn[25] | vmx[j]);

   // ---- the slots: allocated at start (wp), placed (pp), returned (rp) in that order ----
   reg  [QB:0]  wp, pp, rp;
   reg  [TW-1:0] s_tag [0:NQ-1];
   reg  [127:0] s_v [0:NQ-1];                                // vd: the elements the uop leaves keep it
   reg  [127:0] s_r [0:NQ-1];                                // the result
   reg  [127:0] s_a [0:NQ-1];                                // the accumulation's addend
   reg  [15:0]  s_act [0:NQ-1];
   reg  [6:0]   s_dec [0:NQ-1];                              // {widening, vsmul, sgn[3:1], vxrm}
   reg  [5:0]   s_sh [0:NQ-1];                               // a shift's {shift, narrowing, left, rounded, h, signed}
   reg  [NQ-1:0] s_dn, s_sat;                                // placed, and its saturation
   initial begin wp = {(QB+1){1'b0}};  pp = {(QB+1){1'b0}};  rp = {(QB+1){1'b0}};  s_dn = {NQ{1'b0}}; end
   wire [QB-1:0] wi = wp[QB-1:0], pi = pp[QB-1:0], ri = rp[QB-1:0];
   assign busy = (wp != rp);
   assign rv   = s_dn[ri];
   assign rtag = s_tag[ri];
   assign res  = s_r[ri];
   assign sat  = s_sat[ri];

   // ---- the latest uop started (S0): its operands, held while it multiplies or divides ----
   reg  [127:0] m1, m2;
   reg  [5:0]   sg;                                          // sgn's pairing
   reg  [1:0]   sew;                                         // the SEW of every uop in the banks
   reg          x0;                                          // it runs alone
   reg  [1:0]   df;                                          // a divide's {remainder, signed}
   reg  [15:0]  act;
   always @(posedge clk) if (start) begin
      m1 <= sgi[0] ? vd : xs;  m2 <= shi ? ohot(ys, bwi, lfi) : ys;  sg <= sgi;  sew <= bwi;  x0 <= xi;
      df <= insn[27:26];  act <= acti;
   end
   // the unit takes a uop while a slot is free: alone when it runs alone, else behind uops at its SEW
   assign ready = ((wp - rp) != NQ[QB:0]) & ((wp == pp) | (~x0 & ~xi & (bwi == sew)));
   wire [7:0]   nel = 8'd16 >> sew;
   reg  [4:0]   de;                                          // a divide's element
   reg  [6:0]   dc;                                          // ...and its cycle: 0 load, 1 .. SEW bits, then place
   wire [6:0]   dw  = 7'd8 << sew;
   reg          dvr;                                         // a divide runs
   reg          s0v, ps;                                     // S0's products issue (SEW 64: two passes, ps the second)
   reg  [PIPE-1:0] pv;                                       // a uop's products, a bit a stage up to its bank's depth
   initial begin dvr = 1'b0;  s0v = 1'b0;  pv = {PIPE{1'b0}}; end
   wire [PIPE-1:0] pmask = {PIPE{1'b1}} >> (PIPE - bdep(sew));
   wire         mlast = pv[bdep(sew) - 1];                   // a multiply's products at its bank's last
   wire         place = mlast | (dvr & ({3'd0, de} == nel)); // ...or a divide's last element placed
   always @(posedge clk) begin
      if (start) ps <= 1'b0;
      else if (s0v) ps <= 1'b1;
      if (flush) begin
         wp <= {(QB+1){1'b0}};  pp <= {(QB+1){1'b0}};  rp <= {(QB+1){1'b0}};  s_dn <= {NQ{1'b0}};  dvr <= 1'b0;  s0v <= 1'b0;  pv <= {PIPE{1'b0}};
      end else begin
         if (start) begin wp <= wp + P1;  s_dn[wi] <= 1'b0; end
         if (place) begin pp <= pp + P1;  s_dn[pi] <= 1'b1; end
         if (ret) begin rp <= rp + P1;  s_dn[ri] <= 1'b0; end
         dvr <= start ? dvi : dvr & ~place;
         s0v <= start ? ~dvi : s0v & (sew == 2'd3) & ~ps;
         pv  <= {pv[PIPE-2:0], s0v & ~ps} & pmask;
      end
   end
   always @(posedge clk) if (!flush) begin
      if (start & ~ready)
         $fatal(1, "smolrv64_vmd: a uop starts that the unit cannot take (%0d of %0d slots, SEW %0d behind %0d)",
                wp - rp, NQ, swi, sew);
      if (ret & ~rv)
         $fatal(1, "smolrv64_vmd: a return with no result ready");
      if (place & (pp == wp))
         $fatal(1, "smolrv64_vmd: a result placed with no uop started");
      if (place & s_dn[pi])
         $fatal(1, "smolrv64_vmd: a result placed into slot %0d, which holds one", pi);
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
   // the placing uop's slot, read a cycle ahead from pp's next value: a uop places two or more
   // cycles after it starts, so its slot is written before the read
   wire [QB-1:0] pn = flush ? {QB{1'b0}} : pi + {{(QB-1){1'b0}}, place};
   reg  [127:0] pa, pd0;
   reg  [15:0]  pac;
   reg  [6:0]   pdc;
   reg  [5:0]   psh;
   always @(posedge clk) begin pa <= s_a[pn];  pd0 <= s_v[pn];  pac <= s_act[pn];  pdc <= s_dec[pn];  psh <= s_sh[pn]; end
   reg          st1;                                         // a uop started last cycle, into slot wi1
   reg  [QB-1:0] wi1;
   always @(posedge clk) begin st1 <= start & ~flush;  wi1 <= wi; end
   always @(posedge clk) if (!flush & place & st1 & (wi1 == pi))
      $fatal(1, "smolrv64_vmd: slot %0d places a cycle after its uop started (read a cycle ahead)", pi);
   wire         pwd = pdc[6], popi = pdc[5];
   wire [2:0]   psg = pdc[4:2];                              // sgn's {high half, accumulation, subtracts}
   wire [1:0]   prm = pdc[1:0];
   wire         pst = psh[5], pnr = psh[4], plf = psh[3], prd = psh[2], ph = psh[1], psn = psh[0];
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
      localparam integer WN = W / 2;                         // a narrowing uop's destination SEW
      reg  [127:0] r;
      reg          s;
      reg  [2*W-1:0] p, pp2;
      reg  [W-1:0] lo, hi, ac, z;
      reg  [W:0]   pz, t;
      reg  [WN-1:0] zn;
      reg          rnd;
      always @* begin
         r = pd0;  s = 1'b0;  p = {2*W{1'b0}};  pp2 = {2*W{1'b0}};  lo = {W{1'b0}};  hi = {W{1'b0}};
         ac = {W{1'b0}};  z = {W{1'b0}};  pz = {(W+1){1'b0}};  t = {(W+1){1'b0}};  zn = {WN{1'b0}};  rnd = 1'b0;
         if (pwd) begin
            for (e = 0; e < N / 2; e = e + 1) begin
               p   = pd[gb][e*2*W +: 2*W];
               pp2 = pa[e*2*W +: 2*W];
               if (pac[e]) r[e*2*W +: 2*W] = psg[1] ? p + pp2 : p;
            end
         end else begin
            for (e = 0; e < N; e = e + 1) begin
               p   = pd[gb][e*2*W +: 2*W];
               lo  = p[W-1:0];  hi = p[2*W-1:W];  ac = pa[e*W +: W];
               if (popi | (pst & ~plf)) begin
                  // the window (x * y + round) >> (W - 1): vsmul's, where only the most negative
                  // squared saturates, and a right shift's, rounded for vssrl, vssra and the clips
                  pz  = p[2*W-1:W-1];
                  case (prm)
                    2'd0:    rnd = p[W-2];
                    2'd1:    rnd = p[W-2] & ((|p[W-3:0]) | p[W-1]);
                    2'd2:    rnd = 1'b0;
                    default: rnd = ~p[W-1] & (p[W-2] | (|p[W-3:0]));
                  endcase
                  if (pst & ~prd) rnd = 1'b0;
                  z = pz[W-1:0] + {{(W-1){1'b0}}, rnd};
                  if (popi & p[2*W-2] & ~p[2*W-1]) begin z = {1'b0, {(W-1){1'b1}}};  s = s | pac[e]; end
               end else if (pst) z = lo;
               else if (psg[1]) z = psg[0] ? ac - lo : ac + lo;
               else z = psg[2] ? hi : lo;
               if (pnr && (gb > 0)) begin
                  // narrowing: the window at W + 1 bits, clipped (vnclipu, vnclip: the rounded
                  // ones) to SEW unsigned, or signed, into element h * N + e of SEW
                  t  = pz + {{W{1'b0}}, rnd};
                  zn = t[WN-1:0];
                  if (prd & ~psn & (|t[W:WN])) begin zn = {WN{1'b1}};  s = s | pac[e]; end
                  if (prd & psn & ~(&t[W:WN-1]) & (|t[W:WN-1])) begin
                     zn = t[W] ? {1'b1, {(WN-1){1'b0}}} : {1'b0, {(WN-1){1'b1}}};  s = s | pac[e];
                  end
                  if (pac[e]) r[(ph * N + e) * WN +: WN] = zn;
               end else if (pac[e]) r[e*W +: W] = z;
            end
         end
      end
      assign br[gb] = r;
      assign bs[gb] = s;
   end endgenerate
   // a divide's destination, vd with the elements placed as they finish
   reg  [127:0] mr;
   wire         dpl = dvr & (dc > dw);                       // a divide's element is placed
   reg  [63:0]  qq, rr;
   always @(posedge clk) begin
      if (start) mr <= vd;
      else if (dpl & act[de[3:0]]) mr <= ep(mr, sew, de, zx(df[1] ? rr : qq, sew));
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
      else if (dvr) begin
         if (dc == 7'd0) begin
            x  = mx;  y = my;
            xa = sx(x, sew);  ya = sx(y, sew);
            nq <= df[0] & (xa[63] ^ ya[63]);  nr <= df[0] & xa[63];          // vdiv, vrem: signed
            if (df[0] & xa[63]) x = zx(-x, sew);
            if (df[0] & ya[63]) y = zx(-y, sew);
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

   // a slot is written as its uop starts, and its result as it is placed
   always @(posedge clk) if (start) begin
      s_tag[wi] <= tag;  s_v[wi] <= vd;  s_a[wi] <= sgi[0] ? vb : vd;  s_act[wi] <= acti;
      s_dec[wi] <= {wdi, oii & ~shi, sgi[3:1], vxrm};  s_sh[wi] <= {shi, nri, lfi, shi & insn[27], pos[9], sgi[5]};
   end
   always @(posedge clk) if (place) begin s_r[pi] <= dvr ? mr : br[sew];  s_sat[pi] <= ~dvr & bs[sew]; end
endmodule

`default_nettype wire
