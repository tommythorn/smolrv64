`default_nettype none

// smolrv64_vu -- THE VECTOR UNIT's operations (docs/PLAN-2026-11-25-vector.md §9): one uop, one
// 128-bit register of a group, an element a cycle, at the F stage, which holds the uop (and so these
// sources) until done. The uop is its instruction's word and its place (smolrv64_vdec.vh: {vz, SEW,
// LMUL, h, x, q, r}); its sources are the F stage's: the vector registers va (rs1's), vb (rs2's), vm
// (v0, for a masked uop or a carry), the old destination vd, the scalar s1 (VH0's moved-in x-register,
// or VH2, a reduction's running value), vl and vstart (0 at vz). It returns the new destination (res:
// every byte it does not write keeps vd's: the agnostic policies are undisturbed), or a scalar (xr when
// xsel: an x-register's or VH2's), and whether a fixed-point element saturated (sat: vxsat's sticky
// bit). The moves, the packs and extracts of the memory accesses and the unit-stride end stay
// smolrv64_core's.
//
// Element e of a group of SEW (1 << sew bytes) is element e mod n of register e / n, n = 16 >> sew;
// uop r writes register r. An element is ACTIVE when it is at or past vstart, below vl and, for a
// masked uop (vm = 0), its v0 bit is set. The n x n classes (slides, gathers, vcompress) are a uop
// per destination register r and source register q (vb is vs2's register q): each writes the
// elements of r whose source is in q, and the q = 0 uop also the ones whose source is past the group.
//
// THE WALK: step j (a cycle) is the register's element j (a widening or narrowing uop's j of n / 2),
// in two stages: the operand stage extracts element j's operands into registers, and the step
// computes and places element jq a cycle behind. The destination so far, the running value (a
// reduction's, viota's or vcompress's count) and the saturation are registers between steps, their
// initial values the first step's. A class whose result is the register at once (the moves to and
// from element 0, an element-wise access's uop, the mask-logical operations, vcpop, vfirst,
// vmsbf/vmsof/vmsif, a reduction's last pass) is one step. start is the uop's first cycle in F (its
// operand stage's first); done holds the result until clear.
module smolrv64_vu
  (input  wire         clk,
   input  wire         start,
   input  wire         clear,
   input  wire [31:0]  insn_in,
   input  wire [15:0]  pos_in,
   input  wire [127:0] va, vb, vm, vd,
   input  wire [63:0]  s1, s2,
   input  wire [7:0]   vl,
   input  wire [6:0]   vstart_csr,
   input  wire [1:0]   vxrm,
   output reg          done,
   output wire [127:0] res,
   output reg  [63:0]  xr,
   output reg          xsel,
   output reg          sat);
`include "smolrv64_vdec.vh"
`include "smolrv64_velem.vh"
   // the uop, registered at start: its decode is this unit's, a cycle before its walk
   reg  [31:0]  insn;
   reg  [15:0]  pos;
   always @(posedge clk) if (start) begin insn <= insn_in;  pos <= pos_in; end

   wire [6:0] op  = insn[6:0];
   wire [2:0] f3  = insn[14:12];
   wire [5:0] f6  = insn[31:26];
   wire       um  = insn[25];
   wire [4:0] f1  = insn[19:15];
   wire       opv = (op == 7'b1010111);
   wire       opi = opv & ((f3 == 3'b000) | (f3 == 3'b011) | (f3 == 3'b100));
   wire       opm = opv & ((f3 == 3'b010) | (f3 == 3'b110));
   wire       fvv = (f3 == 3'b000) | (f3 == 3'b010);
   wire       fvi = (f3 == 3'b011);
   wire       vz  = pos[15];
   wire [1:0] sew = pos[14:13];
   wire [2:0] lmul = pos[12:10];
   wire       ph  = pos[9];
   wire       px  = pos[8];
   wire [2:0] pq  = pos[5:3];
   wire [2:0] pr  = pos[2:0];
   wire [7:0] vst = vz ? 8'd0 : {1'b0, vstart_csr};
   wire [7:0] vlmax = vlmax_of({2'b00, sew, lmul});

   wire c_mask = opi & ((f6[5:3] == 3'b011) | (f6 == 6'b010001) | (f6 == 6'b010011));  // compares, vmadc, vmsbc
   // an element-wise access's uops (smolrv64_vdec.vh vel_*): role pos[12:11] (ADDR, CTRL, -, INSERT or
   // EXTRACT), field pos[9:7], element pos[6:0]
   wire c_vel  = is_vel(insn, 1'b0) | is_vel(insn, 1'b1);
   wire [1:0] e_rl = pos[12:11];
   wire [2:0] e_f  = pos[9:7];
   wire [6:0] e_e  = pos[6:0];
   wire [1:0] e_w  = vel_ix(insn) ? sew : vus_eew(insn);              // the data's log2 bytes
   wire [3:0] e_nf = {1'b0, insn[31:29]} + 4'd1;
   wire c_madc = opi & ((f6 == 6'b010001) | (f6 == 6'b010011));
   wire c_mm   = opm & (f3 == 3'b010) & (f6[5:3] == 3'b011);
   wire c_wx   = opm & (f3 == 3'b010) & (f6 == 6'b010000);
   wire c_mun  = opm & (f3 == 3'b010) & (f6 == 6'b010100);
   wire c_xun  = opm & (f3 == 3'b010) & (f6 == 6'b010010);
   wire c_ext  = c_xun & (f1[4:3] == 2'b00);
   wire c_red  = opm & (f3 == 3'b010) & (f6[5:3] == 3'b000);
   wire c_wred = opi & (f3 == 3'b000) & (f6[5:1] == 5'b11000);
   wire c_wsll = opi & (f6 == 6'b110101);
   wire c_wide = (opm & (f6[5:3] == 3'b110)) | c_wsll;
   wire c_wv   = opm & (f6[5:2] == 4'b1101);                       // a .w form: vs2 is wide
   wire c_nar  = opi & (f6[5:2] == 4'b1011);
   wire c_slup = opi & ~fvv & (f6 == 6'b001110);
   wire c_sldn = opi & ~fvv & (f6 == 6'b001111);
   wire ffv    = opv & (f3 == 3'b101);                             // OPFVF: an f-register scalar
   wire c_s1up = (opm & (f3 == 3'b110) | ffv) & (f6 == 6'b001110);
   wire c_s1dn = (opm & (f3 == 3'b110) | ffv) & (f6 == 6'b001111);
   wire c_fmv  = opv & (f6 == 6'b010000) & ((f3 == 3'b001) | ffv);  // vfmv.f.s, vfmv.s.f
   wire c_gat  = opi & (f6 == 6'b001100);
   wire c_gei  = opi & fvv & (f6 == 6'b001110);
   wire c_cmpr = opm & (f6 == 6'b010111);
   // the immediate is unsigned for the shifts, clips, slides, gathers and rotates
   wire        imu = (f6[5:3] == 3'b101) | (f6 == 6'b100101) | (f6 == 6'b001110) | (f6 == 6'b001111)
                   | (f6 == 6'b001100) | (f6[5:1] == 5'b01010) | c_wsll;
   // an f-register scalar not NaN-boxed to SEW is the canonical NaN
   wire [63:0] fs1  = ((sew == 2'd2) & (s1[63:32] != 32'hffff_ffff)) ? 64'h7fc0_0000
                    : ((sew == 2'd1) & (s1[63:16] != 48'hffff_ffff_ffff)) ? 64'h7e00 : s1;
   wire [63:0] ss1  = ffv ? fs1 : s1;
   wire [63:0] scal = fvi ? (imu ? {59'd0, f1} : {{59{f1[4]}}, f1}) : ss1;
   wire [8:0]  offs = (scal > 64'd255) ? 9'h1ff : {1'b0, scal[7:0]};   // a slide's or gather's, past any group at 256

   // the rounding increment of v >> d, by vxrm (the spec's roundoff)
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
   function automatic [6:0] ctzw(input [63:0] v, input [1:0] w);
      integer b;
      begin
         ctzw = 7'd8 << w;
         for (b = 63; b >= 0; b = b - 1) if ((b < (8 << w)) && v[b]) ctzw = b[6:0];
      end
   endfunction
   function automatic [6:0] clzw(input [63:0] v, input [1:0] w);
      integer b;
      begin
         clzw = 7'd8 << w;
         for (b = 0; b < 64; b = b + 1) if ((b < (8 << w)) && v[b]) clzw = (7'd8 << w) - 7'd1 - b[6:0];
      end
   endfunction
   function automatic [6:0] popw(input [63:0] v);
      integer b;
      begin popw = 7'd0; for (b = 0; b < 64; b = b + 1) popw = popw + {6'd0, v[b]}; end
   endfunction
   function automatic [63:0] brevw(input [63:0] v, input [1:0] w);
      integer b;
      begin brevw = 64'd0; for (b = 0; b < 64; b = b + 1) if (b < (8 << w)) brevw[(8 << w) - 1 - b] = v[b]; end
   endfunction
   function automatic [63:0] brev8(input [63:0] v);
      integer b;
      begin for (b = 0; b < 64; b = b + 1) brev8[b] = v[(b & ~7) | (7 - (b & 7))]; end
   endfunction
   function automatic [63:0] rev8w(input [63:0] v, input [1:0] w);
      integer b;
      begin rev8w = 64'd0; for (b = 0; b < 8; b = b + 1) if (b < (1 << w)) rev8w[8*((1 << w) - 1 - b) +: 8] = v[8*b +: 8]; end
   endfunction
   // {saturated, result} of an element-wise operation at width w (x vs2's element, y the second
   // operand's, both zero-extended), c v0's bit (a carry or borrow in, vmerge's select)
   function automatic [64:0] alu(input [5:0] f, input m, input vi, input [1:0] w, input [63:0] x, input [63:0] y,
                                 input c, input [1:0] rm);
      reg [63:0]  sxx, syy, mx, mn;
      reg [64:0]  s;
      reg [6:0]   n, wb;
      reg         lt, ltu, ov, hi, lo;
      begin
         wb = 7'd8 << w;
         sxx = sx(x, w);  syy = sx(y, w);
         mx = zx(~64'd0, w) >> 1;  mn = sx(mx + 64'd1, w);
         n  = {1'b0, y[5:0]} & (wb - 7'd1);
         lt = $signed(sxx) < $signed(syy);  ltu = x < y;
         alu = 65'd0;
         if (~m) case (f)
           6'b000000: alu[63:0] = x + y;
           6'b000001: alu[63:0] = x & ~y;
           6'b000010: alu[63:0] = x - y;
           6'b000011: alu[63:0] = y - x;
           6'b000100: alu[63:0] = ltu ? x : y;
           6'b000101: alu[63:0] = lt ? x : y;
           6'b000110: alu[63:0] = ltu ? y : x;
           6'b000111: alu[63:0] = lt ? y : x;
           6'b001001: alu[63:0] = x & y;
           6'b001010: alu[63:0] = x | y;
           6'b001011: alu[63:0] = x ^ y;
           6'b010000: alu[63:0] = x + y + {63'd0, c};
           6'b010010: alu[63:0] = x - y - {63'd0, c};
           6'b010100, 6'b010101: begin
              // vror (vror.vi's amount is {funct6[0], imm}), vrol
              n = vi ? ({1'b0, f[0], y[4:0]} & (wb - 7'd1)) : n;
              alu[63:0] = (~vi & f[0]) ? ((x << n) | (x >> (wb - n))) : ((x >> n) | (x << (wb - n)));
              if (n == 7'd0) alu[63:0] = x;
           end
           6'b010111: alu[63:0] = c ? y : x;
           6'b100000: begin s = {1'b0, x} + {1'b0, y};  ov = (s >> wb) != 65'd0;  alu = {ov, ov ? zx(~64'd0, w) : s[63:0]}; end
           6'b100001: begin s = {sxx[63], sxx} + {syy[63], syy};
                         hi = $signed(s) > $signed({1'b0, mx});  lo = $signed(s) < $signed({mn[63], mn});
                         alu = {hi | lo, hi ? mx : lo ? mn : s[63:0]}; end
           6'b100010: begin ov = x < y;  alu = {ov, ov ? 64'd0 : x - y}; end
           6'b100011: begin s = {sxx[63], sxx} - {syy[63], syy};
                         hi = $signed(s) > $signed({1'b0, mx});  lo = $signed(s) < $signed({mn[63], mn});
                         alu = {hi | lo, hi ? mx : lo ? mn : s[63:0]}; end
           6'b100101: alu[63:0] = x << n;
           6'b101000: alu[63:0] = x >> n;
           6'b101001: alu[63:0] = $signed(sxx) >>> n;
           6'b101010: alu[63:0] = (x >> n) + {63'd0, rinc(x, n[5:0], rm)};
           6'b101011: begin s = {sxx[63], $signed(sxx) >>> n};                       // arithmetic, then the rounding
                         alu[63:0] = s[63:0] + {63'd0, rinc(sxx, n[5:0], rm)}; end
           default:   alu[63:0] = 64'd0;
         endcase
         else case (f)
           6'b001000: begin s = {1'b0, x} + {1'b0, y};  alu[63:0] = s[64:1] + {63'd0, rinc(s[63:0], 6'd1, rm)}; end
           6'b001001: begin s = {sxx[63], sxx} + {syy[63], syy};  alu[63:0] = s[64:1] + {63'd0, rinc(s[63:0], 6'd1, rm)}; end
           6'b001010: begin s = {1'b0, x} - {1'b0, y};  alu[63:0] = s[64:1] + {63'd0, rinc(s[63:0], 6'd1, rm)}; end
           6'b001011: begin s = {sxx[63], sxx} - {syy[63], syy};  alu[63:0] = s[64:1] + {63'd0, rinc(s[63:0], 6'd1, rm)}; end
           default:   alu[63:0] = 64'd0;
         endcase
         alu[63:0] = zx(alu[63:0], w);
      end
   endfunction
   function automatic cmpb(input [5:0] f, input [1:0] w, input [63:0] x, input [63:0] y, input cin);
      reg [64:0] s;
      begin
         case (f)
           6'b011000: cmpb = x == y;
           6'b011001: cmpb = x != y;
           6'b011010: cmpb = x < y;
           6'b011011: cmpb = $signed(sx(x, w)) < $signed(sx(y, w));
           6'b011100: cmpb = x <= y;
           6'b011101: cmpb = $signed(sx(x, w)) <= $signed(sx(y, w));
           6'b011110: cmpb = x > y;
           6'b011111: cmpb = $signed(sx(x, w)) > $signed(sx(y, w));
           6'b010001: begin s = {1'b0, x} + {1'b0, y} + {64'd0, cin};  cmpb = s[7'd8 << w]; end
           default:   begin s = {1'b0, x} - {1'b0, y} - {64'd0, cin};  cmpb = s[7'd8 << w]; end   // vmsbc: borrow
         endcase
      end
   endfunction
   // the active set bits of a 128-bit mask, a tree of sums
   function automatic [7:0] pop128(input [127:0] v);
      reg [1023:0] t;
      integer      i, n;
      begin
         t = 1024'd0;
         for (i = 0; i < 128; i = i + 1) t[i*8 +: 8] = {7'd0, v[i]};
         for (n = 64; n >= 1; n = n / 2)
            for (i = 0; i < n; i = i + 1) t[i*8 +: 8] = t[2*i*8 +: 8] + t[(2*i+1)*8 +: 8];
         pop128 = t[7:0];
      end
   endfunction

   wire [4:0]   nl   = 5'd4 - {3'd0, sew};                         // log2 n
   wire [7:0]   base = {5'd0, pr} << nl;                           // register pr's first element
   wire [4:0]   ne   = 5'd16 >> sew;                               // n
   // the bits of the elements in the body, and of the active ones
   reg  [127:0] bd, am;                                            // registered at start
   integer      e;
   always @(posedge clk) if (start)
      for (e = 0; e < 128; e = e + 1) begin
         bd[e] <= (e >= (pos_in[15] ? 8'd0 : {1'b0, vstart_csr})) & (e < vl);
         am[e] <= (e >= (pos_in[15] ? 8'd0 : {1'b0, vstart_csr})) & (e < vl) & (insn_in[25] | vm[e]);
      end
   wire         c_one = c_vel | c_fmv | c_mm | c_wx | (c_mun & ~f1[4]) | ((c_red | c_wred) & px);
   wire [4:0]   nst   = c_one ? 5'd1 : (c_wide | c_nar) ? ne >> 1 : ne;   // the steps

   // ---- the walk: the operand stage takes element j, the step element jq a cycle behind ----
   reg          busy, ev, pl;             // walking; the step holds an element; its last write is placed next
   reg  [4:0]   j, jq;
   reg  [127:0] r_q;
   reg  [63:0]  a_q;
   reg  [7:0]   n_q;
   reg          s_q;
   initial begin busy = 1'b0;  done = 1'b0;  ev = 1'b0;  j = 5'd0; end
   wire         run   = busy;                                        // the walk starts a cycle after start
   wire         first = (jq == 5'd0);
   wire         last  = (jq == nst - 5'd1);
   // the first step's running values: the reduction's (VH2's, or vs1's element 0 at pr = 0), viota's
   // count of the active set bits of vs2 below the register, vcompress's of the set bits of vs1 below vl
   // and register pq
   wire [1:0]   rw    = c_wred ? sew + 2'd1 : sew;
   wire [63:0]  a_0   = (pr == 3'd0) ? eg(va, rw, 5'd0) : s1;
   wire [127:0] blw_b = ~(~128'd0 << base);
   wire [127:0] blw_q = ~(~128'd0 << ({5'd0, pq} << nl));
   wire [7:0]   n_0   = pop128(c_cmpr ? (va & blw_q & ~(~128'd0 << vl)) : (am & vb & blw_b));
   wire [63:0]  a_in  = first ? a_0 : a_q;
   reg  [7:0]   n0_q;                                              // ...registered by the operand stage
   wire [7:0]   n_in  = first ? n0_q : n_q;
   wire         s_in  = ~first & s_q;
   // vmsbf, vmsif, vmsof: the first active set bit (x & -x) and the bits below it
   // (mb | -mb is every bit from the first up: its complement the bits below it, all of them when
   // there is none); mb is the operand stage's register
   reg  [127:0] mb;
   wire [127:0] mng   = ~mb + 128'd1;
   wire [127:0] mf    = mb & mng;
   wire [127:0] mbl   = ~(mb | mng);
   reg  [6:0]   mfi;                                               // vfirst: the first one's index
   integer      k;
   always @* begin
      mfi = 7'd0;
      for (k = 0; k < 7; k = k + 1) for (e = 0; e < 128; e = e + 1) if (((e >> k) & 1) != 0) mfi[k] = mfi[k] | mf[e];
   end
   wire         c_cy = (opi & ((f6 == 6'b010111) | (f6 == 6'b010000) | (f6 == 6'b010010))) | (ffv & (f6 == 6'b010111));

   // ---- the operand stage: element j's operands at the class's index and width ----
   // x: vs2's element (a slide's or gather's: the value its destination element takes; vzext/vsext's:
   // the narrow one, extended); y: the second operand; b: the class's bit (v0's, vs2's for viota,
   // vcompress's "it moves", a slide's "it is written")
   reg [63:0]  ox, oy, oz;
   reg [7:0]   oei;
   reg [4:0]   oix;
   reg         oact, obody, ob;
   reg [8:0]   gi;
   reg [1:0]   nw;
   always @* begin
      ox = 64'd0;  oy = 64'd0;  oz = 64'd0;  oix = j;  ob = 1'b0;  gi = 9'd0;  nw = 2'd0;
      oei = (c_wide ? (base >> 1) : base) + {3'd0, j};
      if (c_wide) oix = ({pr[0], 3'd0} >> sew) | j;
      if (c_nar) begin oix = ({ph, 3'd0} >> sew) | j;  oei = base + {3'd0, oix}; end
      if (c_cmpr) oei = ({5'd0, pq} << nl) + {3'd0, j};
      obody = bd[oei[6:0]];
      oact  = am[oei[6:0]];
      ox    = (c_wide & ~c_wv) ? eg(vb, sew, oix) : eg(vb, (c_wide | c_nar) ? sew + 2'd1 : sew, j);
      oy    = fvv ? eg(va, sew, oix) : zx(scal, sew);
      if (c_mask) begin
         oact = obody & (um | vm[oei[6:0]] | c_madc);  ob = vm[oei[6:0]];
      end else if (c_wide & ~c_wsll) begin
         if (~c_wv) ox = f6[0] ? sx(ox, sew) : ox;
         oy = f6[0] ? sx(oy, sew) : oy;
      end else if (c_slup | c_sldn | c_s1up | c_s1dn | c_gat | c_gei) begin
         // element oei takes the group's element gi: from vb when register pq holds it
         oz = c_gei ? eg(va, 2'd1, {2'b00, oei[2:0]}) : eg(va, sew, j);            // an index
         if (c_gei | (c_gat & fvv)) gi = (oz > 64'd255) ? 9'h1ff : {1'b0, oz[7:0]};
         else if (c_gat) gi = offs;
         else if (c_slup) gi = {1'b0, oei} - offs;
         else if (c_s1up) gi = {1'b0, oei} - 9'd1;
         else if (c_sldn) gi = (offs == 9'h1ff) ? 9'h1ff : {1'b0, oei} + offs;
         else gi = {1'b0, oei} + 9'd1;
         // a vrgatherei16 at SEW 8 holds a register's indices in two: uop ph takes elements ph * 8 ..
         if (oact & ~(c_gei & (sew == 2'd0) & (j[3] != ph))) begin
            if ((c_slup & ({1'b0, oei} < offs)) | (c_s1up & (oei == 8'd0))) begin
               ob = c_s1up & (pq == 3'd0);  ox = zx(ss1, sew);
            end else if (c_s1dn & ({1'b0, oei} == {1'b0, vl} - 9'd1)) begin
               ob = (pq == 3'd0);  ox = zx(ss1, sew);
            end else if (gi >= {1'b0, vlmax}) begin
               ob = ~(c_slup | c_s1up) & (pq == 3'd0);  ox = 64'd0;
            end else if ((gi >> nl) == {6'd0, pq}) begin
               ob = 1'b1;  ox = eg(vb, sew, gi[4:0] & ((5'd16 >> sew) - 5'd1));
            end
         end
      end else if (c_cmpr) begin
         ob = (oei < vl) & va[oei[6:0]];
      end else if (c_ext) begin
         // vzext/vsext.vf8 (vs1 0001x), vf4 (0010x), vf2 (0011x): element oei of the group at SEW / f,
         // in vs2's register oei / (n * f) (vb)
         nw = sew - ((f1[2:1] == 2'b01) ? 2'd3 : (f1[2:1] == 2'b10) ? 2'd2 : 2'd1);
         oz = eg(vb, nw, oei[4:0] & ((5'd16 >> nw) - 5'd1));
         ox = f1[0] ? sx(oz, nw) : oz;
      end else if (c_mun & (f1 == 5'b10000)) begin
         ob = vb[oei[6:0]];                                                       // viota
      end else if (c_cy) begin
         ob = um | vm[oei[6:0]];                                                  // vmerge's select, vadc's carry
      end
   end
   reg [63:0]  x_q, y_q, sp_q;                                    // sp_q: a strided access's stride * element
   reg [7:0]   ei_q;
   reg [4:0]   ix_q;
   reg         act_q, body_q, b_q;

   // ---- the step: element jq, from the operand stage's registers ----
   // the step's write, placed into r_q the next cycle: an element (pw_*), a mask destination's bit
   // (pb_*) or the whole register (pf_*)
   reg         pw_v, pb_v, pb_b, pf_v;
   reg [1:0]   pw_w;
   reg [4:0]   pw_i;
   reg [63:0]  pw_z;
   reg [6:0]   pb_i;
   reg [127:0] pf_d;
   task automatic wput(input [1:0] w, input [4:0] i, input [63:0] z);
      begin pw_v = 1'b1;  pw_w = w;  pw_i = i;  pw_z = z; end
   endtask
   reg [63:0]  a_n, xr_n;
   reg [7:0]   n_n;
   reg         s_n, xs_n, act;
   reg [63:0]  x, y, z;
   reg [64:0]  a;
   reg [64:0]  w5, hm, sm;
   reg [6:0]   sh;
   reg [4:0]   ix;
   always @* begin
      pw_v = 1'b0;  pw_w = 2'd0;  pw_i = 5'd0;  pw_z = 64'd0;  pb_v = 1'b0;  pb_i = 7'd0;  pb_b = 1'b0;
      pf_v = 1'b0;  pf_d = vd;
      a_n = a_in;  n_n = n_in;  s_n = s_in;  xr_n = 64'd0;  xs_n = 1'b0;
      act = 1'b0;  x = x_q;  y = y_q;  z = 64'd0;  a = 65'd0;
      w5 = 65'd0;  hm = 65'd0;  sm = 65'd0;  sh = 7'd0;  ix = 5'd0;
      if (c_vel) begin
         // ADDR: the base (VH1) + the element's offset; CTRL: {element, active}; INSERT: VH0 into the
         // element of vd; EXTRACT: the element of vs3 into VH0
         case (e_rl)
           2'd0: begin
              case (insn[27:26])
                2'b00:   z = (({57'd0, e_e} * {60'd0, e_nf}) + {61'd0, e_f}) << e_w;        // unit-stride segments
                2'b10:   z = sp_q + ({61'd0, e_f} << e_w);                                   // strided
                default: z = eg(vb, vus_eew(insn), e_e[4:0] & ((5'd16 >> vus_eew(insn)) - 5'd1))   // indexed
                           + ({61'd0, e_f} << e_w);
              endcase
              xr_n = s1 + z;  xs_n = 1'b1;
           end
           2'd1: begin
              act = ({1'b0, e_e} >= vst) & ({1'b0, e_e} < vl) & (um | vm[e_e]) & ({1'b0, e_f} < e_nf);
              xr_n = {56'd0, e_e, act};  xs_n = 1'b1;
           end
           default: begin
              ix = e_e[4:0] & ((5'd16 >> e_w) - 5'd1);
              if (insn[5]) begin xr_n = eg(vb, e_w, ix);  xs_n = 1'b1; end
              else if (({1'b0, e_e} >= vst) & ({1'b0, e_e} < vl) & (um | vm[e_e]) & ({1'b0, e_f} < e_nf))
                 wput(e_w, ix, s1);
           end
         endcase
      end else if (c_fmv) begin
         // vfmv.f.s: element 0, NaN-boxed into the f-register; vfmv.s.f: the scalar into element 0
         if (ffv) begin if ((vl != 8'd0) & (vst < vl)) wput(sew, 5'd0, fs1); end
         else begin
            x    = eg(vb, sew, 5'd0);
            xr_n = (sew == 2'd2) ? {32'hffff_ffff, x[31:0]} : (sew == 2'd1) ? {48'hffff_ffff_ffff, x[15:0]} : x;  xs_n = 1'b1;
         end
      end else if (c_mm) begin
         pf_v = 1'b1;
         for (e = 0; e < 128; e = e + 1)
            if (bd[e])
               case (f6[2:0])
                 3'b000:  pf_d[e] = vb[e] & ~va[e];
                 3'b001:  pf_d[e] = vb[e] & va[e];
                 3'b010:  pf_d[e] = vb[e] | va[e];
                 3'b011:  pf_d[e] = vb[e] ^ va[e];
                 3'b100:  pf_d[e] = vb[e] | ~va[e];
                 3'b101:  pf_d[e] = ~(vb[e] & va[e]);
                 3'b110:  pf_d[e] = ~(vb[e] | va[e]);
                 default: pf_d[e] = ~(vb[e] ^ va[e]);
               endcase
      end else if (c_wx) begin
         // vcpop.m, vfirst.m (vmv.x.s is smolrv64_core's)
         xr_n = f1[0] ? ((mb != 128'd0) ? {57'd0, mfi} : ~64'd0) : {56'd0, pop128(mb)};  xs_n = 1'b1;
      end else if (c_mun & ~f1[4]) begin
         // vmsbf (bits below the first), vmsof (the first), vmsif (both), of the active elements
         pf_v = 1'b1;  pf_d = (vd & ~am) | (am & ((f1[1:0] == 2'b01) ? mbl : (f1[1:0] == 2'b10) ? mf : (mbl | mf)));
      end else if (c_mask) begin
         // ---- a mask destination: the bit of element jq ----
         if (act_q) begin pb_v = 1'b1;  pb_i = ei_q[6:0];  pb_b = cmpb(f6, sew, x, y, ~um & b_q); end
      end else if (c_red | c_wred) begin
         // uop pr: VH2's value (s1; vs1's element 0 at pr = 0) op this register's active elements, into
         // VH2; the last pass (px) writes it into vd's element 0
         if (px) begin
            if (vst < vl) wput(rw, 5'd0, s1);
         end else begin
            if (act_q) begin
               if (c_wred) a_n = zx(a_in + (f6[0] ? sx(x, sew) : x), sew + 2'd1);
               else case (f6[2:0])
                 3'b000:  a_n = zx(a_in + x, sew);
                 3'b001:  a_n = a_in & x;
                 3'b010:  a_n = a_in | x;
                 3'b011:  a_n = a_in ^ x;
                 3'b100:  a_n = (x < zx(a_in, sew)) ? x : zx(a_in, sew);
                 3'b101:  a_n = ($signed(sx(x, sew)) < $signed(sx(a_in, sew))) ? x : zx(a_in, sew);
                 3'b110:  a_n = (x > zx(a_in, sew)) ? x : zx(a_in, sew);
                 default: a_n = ($signed(sx(x, sew)) > $signed(sx(a_in, sew))) ? x : zx(a_in, sew);
               endcase
            end
            xr_n = a_n;  xs_n = 1'b1;
         end
      end else if (c_wide) begin
         // register pr of the 2 * LMUL group of 2 * SEW: its n / 2 elements are the narrow sources'
         // elements (pr % 2) * n / 2 .. of their register pr / 2 (a .w form's vs2 is register pr)
         if (c_wsll) z = x << (y[6:0] & ((7'd16 << sew) - 7'd1));
         else z = f6[1] ? x - y : x + y;
         if (act_q) wput(sew + 2'd1, jq, zx(z, sew + 2'd1));
      end else if (c_nar) begin
         // register pr's elements ph * n / 2 .. of SEW, from the wide source vs2 + 2 pr + ph (vb); the
         // wide element is at most 64 bits (SEW 32): the shift, the rounding and the clip at 65
         sh  = {1'b0, y[5:0] & ((6'd16 << sew) - 6'd1)};
         z   = f6[0] ? sx(x, sew + 2'd1) : x;
         w5  = {f6[0] & z[63], z};
         if (f6[0]) w5 = $signed(w5) >>> sh;          // (a ?: with an unsigned arm would shift logically)
         else       w5 = w5 >> sh;
         if (f6[1]) begin
            // clipped: unsigned, any bit at or past SEW; signed, the bits from SEW - 1 up not all its sign
            w5 = w5 + {64'd0, rinc(z, sh[5:0], vxrm)};
            hm = {1'b1, ~zx(~64'd0, sew)};
            sm = {1'b1, ~(zx(~64'd0, sew) >> 1)};
            if (~f6[0]) begin
               if ((w5 & hm) != 65'd0) begin w5 = {1'b0, zx(~64'd0, sew)};  if (act_q) s_n = 1'b1; end
            end else if (((w5 & sm) != 65'd0) & ((w5 & sm) != sm)) begin
               w5 = w5[64] ? {1'b1, ~(zx(~64'd0, sew) >> 1)} : {1'b0, zx(~64'd0, sew) >> 1};  if (act_q) s_n = 1'b1;
            end
         end
         if (act_q) wput(sew, ix_q, zx(w5[63:0], sew));
      end else if (c_slup | c_sldn | c_s1up | c_s1dn | c_gat | c_gei) begin
         if (b_q) wput(sew, jq, x);
      end else if (c_cmpr) begin
         // vcompress, uop (pr, pq): register pq's element jq, when its vs1 bit is set (below vl), goes to
         // its place among the set bits (the count so far); written when that is in register pr
         if (b_q) begin
            if ((n_in >> nl) == {5'd0, pr}) wput(sew, n_in[4:0] & (ne - 5'd1), x);
            n_n = n_in + 8'd1;
         end
      end else begin
         // ---- element-wise, single width ----
         if (c_xun & ~c_ext) begin
            case (f1)
              5'b01000: z = brev8(x);
              5'b01001: z = rev8w(x, sew);
              5'b01010: z = brevw(x, sew);
              5'b01100: z = {57'd0, clzw(x, sew)};
              5'b01101: z = {57'd0, ctzw(x, sew)};
              default:  z = {57'd0, popw(x)};
            endcase
            if (act_q) wput(sew, jq, zx(z, sew));
         end else if (c_ext) begin
            if (act_q) wput(sew, jq, zx(x, sew));
         end else if (c_mun & (f1 == 5'b10001)) begin
            if (act_q) wput(sew, jq, {56'd0, ei_q});                    // vid
         end else if (c_mun & (f1 == 5'b10000)) begin
            if (act_q) wput(sew, jq, {56'd0, n_in});                    // viota
            n_n = n_in + {7'd0, act_q & b_q};
         end else if (c_cy) begin
            // vmerge, vadc, vsbc (and vfmerge): every body element, v0's bit the select or the carry
            a = alu(f6, 1'b0, fvi, sew, x, y, b_q, vxrm);
            if (body_q) wput(sew, jq, a[63:0]);
         end else begin
            a = alu(f6, opm, fvi, sew, x, y, 1'b0, vxrm);
            if (act_q) begin wput(sew, jq, a[63:0]);  s_n = s_n | a[64]; end
         end
      end
   end

   // the walk's control: clear first (a kill or a redirect drops the uop) ...
   always @(posedge clk) begin
      if (clear) begin busy <= 1'b0;  done <= 1'b0;  ev <= 1'b0;  j <= 5'd0;  pl <= 1'b0; end
      else if (start) begin busy <= 1'b1;  done <= 1'b0;  ev <= 1'b0;  j <= 5'd0;  pl <= 1'b0; end
      else if (run & ~done) begin
         if (j < nst) begin ev <= 1'b1;  j <= j + 5'd1; end
         else ev <= 1'b0;
         if (ev & last) begin ev <= 1'b0;  j <= 5'd0;  pl <= 1'b1; end
         if (pl) begin busy <= 1'b0;  done <= 1'b1;  pl <= 1'b0; end      // the last write placed
      end
   end
   // ... and its data, whatever the control does (a kill gates no enable here)
   always @(posedge clk) if (run & ~done) begin
      if (j < nst) begin
         jq <= j;
         x_q <= ox;  y_q <= oy;  ei_q <= oei;  ix_q <= oix;  act_q <= oact;  body_q <= obody;  b_q <= ob;
         mb <= vb & am;  n0_q <= n_0;  sp_q <= s2 * {57'd0, e_e};
      end
      if (ev) begin
         a_q <= a_n;  n_q <= n_n;  s_q <= s_n;
         if (last) begin xr <= xr_n;  xsel <= xs_n;  sat <= s_n; end
      end
   end
   // the place stage: the step's write into the destination, which starts as vd
   reg         wv_q, bv_q, bb_q, fv_q;
   reg [1:0]   ww_q;
   reg [4:0]   wi_q;
   reg [63:0]  wz_q;
   reg [6:0]   bi_q;
   reg [127:0] fd_q;
   always @(posedge clk) begin
      wv_q <= ev & pw_v;  bv_q <= ev & pb_v;  fv_q <= ev & pf_v;
      ww_q <= pw_w;  wi_q <= pw_i;  wz_q <= pw_z;  bi_q <= pb_i;  bb_q <= pb_b;  fd_q <= pf_d;
      if (start) r_q <= vd;
      else if (wv_q) r_q <= ep(r_q, ww_q, wi_q, wz_q);
      else if (bv_q) r_q[bi_q] <= bb_q;
      else if (fv_q) r_q <= fd_q;
   end
   assign res = r_q;
   always @(posedge clk) if (start & (busy | done))
      $fatal(1, "smolrv64_vu: a uop starts while one is held (busy %b done %b)", busy, done);
endmodule

`default_nettype wire
