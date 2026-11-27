`default_nettype none

// smolrv64_vu -- THE VECTOR UNIT's operations (docs/PLAN-2026-11-25-vector.md §9): one uop, one
// 128-bit register of a group, combinationally, at the F stage. The uop is its instruction's word
// and its place (smolrv64_vdec.vh: {vz, SEW, LMUL, h, x, q, r}); its sources are the F stage's: the
// vector registers va (rs1's), vb (rs2's), vm (v0, for a masked uop or a carry), the old destination
// vd, the scalar s1 (VH0's moved-in x-register, or VH2, a reduction's running value), vl and vstart
// (0 at vz). It returns the new destination (res: every byte it does not write keeps vd's: the
// agnostic policies are undisturbed), or a scalar (xr when xsel: an x-register's or VH2's), and
// whether a fixed-point element saturated (sat: vxsat's sticky bit). The moves, the packs and
// extracts of the memory accesses and the unit-stride end stay smolrv64_core's.
//
// Element e of a group of SEW (1 << sew bytes) is element e mod n of register e / n, n = 16 >> sew;
// uop r writes register r. An element is ACTIVE when it is at or past vstart, below vl and, for a
// masked uop (vm = 0), its v0 bit is set. The n x n classes (slides, gathers, vcompress) are a uop
// per destination register r and source register q (vb is vs2's register q): each writes the
// elements of r whose source is in q, and the q = 0 uop also the ones whose source is past the group.
module smolrv64_vu
  (input  wire [31:0]  insn,
   input  wire [15:0]  pos,
   input  wire [127:0] va, vb, vm, vd,
   input  wire [63:0]  s1, s2,
   input  wire [7:0]   vl,
   input  wire [6:0]   vstart_csr,
   input  wire [1:0]   vxrm,
   output reg  [127:0] res,
   output reg  [63:0]  xr,
   output reg          xsel,
   output reg          sat);
`include "smolrv64_vdec.vh"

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

   function automatic [63:0] sx(input [63:0] v, input [1:0] w);
      sx = (w == 2'd0) ? {{56{v[7]}}, v[7:0]} : (w == 2'd1) ? {{48{v[15]}}, v[15:0]}
         : (w == 2'd2) ? {{32{v[31]}}, v[31:0]} : v;
   endfunction
   function automatic [63:0] zx(input [63:0] v, input [1:0] w);
      zx = (w == 2'd0) ? {56'd0, v[7:0]} : (w == 2'd1) ? {48'd0, v[15:0]} : (w == 2'd2) ? {32'd0, v[31:0]} : v;
   endfunction
   function automatic [7:0] eb(input [4:0] i, input [1:0] w);   // element i's bit offset at width w
      eb = {i, 3'b000} << w;
   endfunction
   function automatic [63:0] eg(input [127:0] v, input [1:0] w, input [4:0] i);
      reg [127:0] t;
      begin t = v >> eb(i, w);  eg = zx(t[63:0], w); end
   endfunction
   function automatic [127:0] ep(input [127:0] v, input [1:0] w, input [4:0] i, input [63:0] x);
      reg [127:0] m;
      begin
         m  = {64'd0, zx(~64'd0, w)} << eb(i, w);
         ep = (v & ~m) | (({64'd0, x} << eb(i, w)) & m);
      end
   endfunction
   // the rounding increment of v >> d, by vxrm (the spec's roundoff)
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
      reg [127:0] t;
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
           6'b101010: begin t = {64'd0, x};  alu[63:0] = (x >> n) + {63'd0, rinc(t, n, rm)}; end
           6'b101011: begin t = {{64{sxx[63]}}, sxx};  s = {sxx[63], $signed(sxx) >>> n};   // arithmetic, then the rounding
                         alu[63:0] = s[63:0] + {63'd0, rinc(t, n, rm)}; end
           default:   alu[63:0] = 64'd0;
         endcase
         else case (f)
           6'b001000: begin s = {1'b0, x} + {1'b0, y};  t = {63'd0, s};  alu[63:0] = s[64:1] + {63'd0, rinc(t, 7'd1, rm)}; end
           6'b001001: begin s = {sxx[63], sxx} + {syy[63], syy};  t = {{63{s[64]}}, s};
                         alu[63:0] = s[64:1] + {63'd0, rinc(t, 7'd1, rm)}; end
           6'b001010: begin s = {1'b0, x} - {1'b0, y};  t = {{63{s[64]}}, s};  alu[63:0] = s[64:1] + {63'd0, rinc(t, 7'd1, rm)}; end
           6'b001011: begin s = {sxx[63], sxx} - {syy[63], syy};  t = {{63{s[64]}}, s};
                         alu[63:0] = s[64:1] + {63'd0, rinc(t, 7'd1, rm)}; end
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

   wire [4:0] nl   = 5'd4 - {3'd0, sew};                          // log2 n
   wire [7:0] base = {5'd0, pr} << nl;                             // register pr's first element
   integer     e, j;
   reg [127:0] r_e, wv, wx;
   reg         s_e, act, body, found;
   reg [7:0]   ei, cnt, fst;
   reg [63:0]  x, y, z, acc;
   reg [64:0]  a;
   reg [8:0]   gi;
   reg [6:0]   sh;
   reg [1:0]   nw;
   reg [4:0]   ix;
   always @* begin
      res = vd;  xr = 64'd0;  xsel = 1'b0;  sat = 1'b0;
      r_e = vd;  s_e = 1'b0;  wv = 128'd0;  wx = 128'd0;  act = 1'b0;  body = 1'b0;  found = 1'b0;
      ei = 8'd0;  cnt = 8'd0;  fst = 8'd0;  x = 64'd0;  y = 64'd0;  z = 64'd0;  acc = 64'd0;  a = 65'd0;
      gi = 9'd0;  sh = 7'd0;  nw = 2'd0;  ix = 5'd0;
      if (c_vel) begin
         // ADDR: the base (VH1) + the element's offset; CTRL: {element, active}; INSERT: VH0 into the
         // element of vd; EXTRACT: the element of vs3 into VH0
         case (e_rl)
           2'd0: begin
              case (insn[27:26])
                2'b00:   acc = (({57'd0, e_e} * {60'd0, e_nf}) + {61'd0, e_f}) << e_w;      // unit-stride segments
                2'b10:   begin                                                              // strided
                            acc = {61'd0, e_f} << e_w;
                            for (e = 0; e < 7; e = e + 1) if (e_e[e]) acc = acc + (s2 << e);
                         end
                default: begin                                                              // indexed
                            x   = eg(vb, vus_eew(insn), e_e[4:0] & ((5'd16 >> vus_eew(insn)) - 5'd1));
                            acc = x + ({61'd0, e_f} << e_w);
                         end
              endcase
              xr = s1 + acc;  xsel = 1'b1;
           end
           2'd1: begin
              act = ({1'b0, e_e} >= vst) & ({1'b0, e_e} < vl) & (um | vm[e_e]) & ({1'b0, e_f} < e_nf);
              xr = {56'd0, e_e, act};  xsel = 1'b1;
           end
           default: begin
              ix = e_e[4:0] & ((5'd16 >> e_w) - 5'd1);
              if (insn[5]) begin xr = eg(vb, e_w, ix);  xsel = 1'b1; end
              else if (({1'b0, e_e} >= vst) & ({1'b0, e_e} < vl) & (um | vm[e_e]) & ({1'b0, e_f} < e_nf))
                 res = ep(vd, e_w, ix, s1);
           end
         endcase
      end else if (c_fmv) begin
         // vfmv.f.s: element 0, NaN-boxed into the f-register; vfmv.s.f: the scalar into element 0
         if (ffv) begin if ((vl != 8'd0) & (vst < vl)) res = ep(vd, sew, 5'd0, fs1); end
         else begin
            x  = eg(vb, sew, 5'd0);
            xr = (sew == 2'd2) ? {32'hffff_ffff, x[31:0]} : (sew == 2'd1) ? {48'hffff_ffff_ffff, x[15:0]} : x;  xsel = 1'b1;
         end
      end else if (c_mask) begin
         // ---- a mask destination: the bits of this register's elements ----
         for (j = 0; j < 16; j = j + 1) if (j < (16 >> sew)) begin
            ei = base + j[7:0];
            x  = eg(vb, sew, j[4:0]);
            y  = fvv ? eg(va, sew, j[4:0]) : zx(scal, sew);
            if ((ei >= vst) & (ei < vl) & (um | vm[ei[6:0]] | c_madc))
               r_e[ei[6:0]] = cmpb(f6, sew, x, y, ~um & vm[ei[6:0]]);
         end
         res = r_e;
      end else if (c_mm) begin
         for (e = 0; e < 128; e = e + 1)
            if ((e >= vst) & (e < vl))
               case (f6[2:0])
                 3'b000:  res[e] = vb[e] & ~va[e];
                 3'b001:  res[e] = vb[e] & va[e];
                 3'b010:  res[e] = vb[e] | va[e];
                 3'b011:  res[e] = vb[e] ^ va[e];
                 3'b100:  res[e] = vb[e] | ~va[e];
                 3'b101:  res[e] = ~(vb[e] & va[e]);
                 3'b110:  res[e] = ~(vb[e] | va[e]);
                 default: res[e] = ~(vb[e] ^ va[e]);
               endcase
      end else if (c_wx) begin
         // vcpop.m, vfirst.m (vmv.x.s is smolrv64_core's)
         cnt = 8'd0;  found = 1'b0;  fst = 8'd0;
         for (e = 127; e >= 0; e = e - 1)
            if ((e >= vst) & (e < vl) & vb[e] & (um | vm[e])) begin cnt = cnt + 8'd1;  found = 1'b1;  fst = e[7:0]; end
         xr = f1[0] ? (found ? {56'd0, fst} : ~64'd0) : {56'd0, cnt};  xsel = 1'b1;
      end else if (c_mun & ~f1[4]) begin
         // vmsbf, vmsof, vmsif
         found = 1'b0;
         for (e = 0; e < 128; e = e + 1)
            if ((e >= vst) & (e < vl) & (um | vm[e])) begin
               case (f1[1:0])
                 2'b01:   res[e] = ~found & ~vb[e];
                 2'b10:   res[e] = ~found & vb[e];
                 default: res[e] = ~found;
               endcase
               if (vb[e]) found = 1'b1;
            end
      end else if (c_red | c_wred) begin
         // uop pr: VH2's value (s1; vs1's element 0 at pr = 0) op this register's active elements, into
         // VH2; the last pass (px) writes it into vd's element 0
         if (px) begin
            if (vst < vl) res = ep(vd, c_wred ? sew + 2'd1 : sew, 5'd0, s1);
         end else begin
            acc = (pr == 3'd0) ? eg(va, c_wred ? sew + 2'd1 : sew, 5'd0) : s1;
            for (j = 0; j < 16; j = j + 1) if (j < (16 >> sew)) begin
               ei = base + j[7:0];
               x  = eg(vb, sew, j[4:0]);
               if ((ei >= vst) & (ei < vl) & (um | vm[ei[6:0]])) begin
                  if (c_wred) acc = zx(acc + (f6[0] ? sx(x, sew) : x), sew + 2'd1);
                  else case (f6[2:0])
                    3'b000:  acc = zx(acc + x, sew);
                    3'b001:  acc = acc & x;
                    3'b010:  acc = acc | x;
                    3'b011:  acc = acc ^ x;
                    3'b100:  acc = (x < zx(acc, sew)) ? x : zx(acc, sew);
                    3'b101:  acc = ($signed(sx(x, sew)) < $signed(sx(acc, sew))) ? x : zx(acc, sew);
                    3'b110:  acc = (x > zx(acc, sew)) ? x : zx(acc, sew);
                    default: acc = ($signed(sx(x, sew)) > $signed(sx(acc, sew))) ? x : zx(acc, sew);
                  endcase
               end
            end
            xr = acc;  xsel = 1'b1;
         end
      end else if (c_wide) begin
         // register pr of the 2 * LMUL group of 2 * SEW: its n / 2 elements are the narrow sources'
         // elements (pr % 2) * n / 2 .. of their register pr / 2 (a .w form's vs2 is register pr)
         for (j = 0; j < 8; j = j + 1) if (j < (8 >> sew)) begin
            ei  = (base >> 1) + j[7:0];
            act = (ei >= vst) & (ei < vl) & (um | vm[ei[6:0]]);
            ix  = ({pr[0], 3'd0} >> sew) | j[4:0];
            x   = c_wv ? eg(vb, sew + 2'd1, j[4:0]) : eg(vb, sew, ix);
            y   = fvv ? eg(va, sew, ix) : zx(scal, sew);
            if (c_wsll) z = x << (y[6:0] & ((7'd16 << sew) - 7'd1));
            else begin
               if (~c_wv) x = f6[0] ? sx(x, sew) : x;
               y = f6[0] ? sx(y, sew) : y;
               z = f6[1] ? x - y : x + y;
            end
            if (act) r_e = ep(r_e, sew + 2'd1, j[4:0], zx(z, sew + 2'd1));
         end
         res = r_e;
      end else if (c_nar) begin
         // register pr's elements ph * n / 2 .. of SEW, from the wide source vs2 + 2 pr + ph (vb)
         for (j = 0; j < 8; j = j + 1) if (j < (8 >> sew)) begin
            ix  = ({ph, 3'd0} >> sew) | j[4:0];
            ei  = base + {3'd0, ix};
            act = (ei >= vst) & (ei < vl) & (um | vm[ei[6:0]]);
            x   = eg(vb, sew + 2'd1, j[4:0]);
            y   = fvv ? eg(va, sew, ix) : zx(scal, sew);
            sh  = y[6:0] & ((7'd16 << sew) - 7'd1);
            z   = sx(x, sew + 2'd1);
            wx  = f6[0] ? {{64{z[63]}}, z} : {64'd0, x};
            if (f6[0]) wv = $signed(wx) >>> sh;          // (a ?: with an unsigned arm would shift logically)
            else       wv = wx >> sh;
            if (f6[1]) begin
               wv = wv + {127'd0, rinc(wx, sh, vxrm)};
               if (~f6[0]) begin
                  if (wv > {64'd0, zx(~64'd0, sew)}) begin wv = {64'd0, zx(~64'd0, sew)};  if (act) s_e = 1'b1; end
               end else if ($signed(wv) > $signed({64'd0, zx(~64'd0, sew) >> 1})) begin
                  wv = {64'd0, zx(~64'd0, sew) >> 1};  if (act) s_e = 1'b1;
               end else if ($signed(wv) < $signed({{64{1'b1}}, sx((zx(~64'd0, sew) >> 1) + 64'd1, sew)})) begin
                  wv = {{64{1'b1}}, sx((zx(~64'd0, sew) >> 1) + 64'd1, sew)};  if (act) s_e = 1'b1;
               end
            end
            if (act) r_e = ep(r_e, sew, ix, zx(wv[63:0], sew));
         end
         res = r_e;  sat = s_e;
      end else if (c_slup | c_sldn | c_s1up | c_s1dn | c_gat | c_gei) begin
         // element ei takes the group's element gi: from vb when register pq holds it
         for (j = 0; j < 16; j = j + 1) if (j < (16 >> sew)) begin
            ei  = base + j[7:0];
            act = (ei >= vst) & (ei < vl) & (um | vm[ei[6:0]]);
            z = c_gei ? eg(va, 2'd1, {2'b00, ei[2:0]}) : eg(va, sew, j[4:0]);              // an index
            if (c_gei | (c_gat & fvv)) gi = (z > 64'd255) ? 9'h1ff : {1'b0, z[7:0]};
            else if (c_gat) gi = offs;
            else if (c_slup) gi = {1'b0, ei} - offs;
            else if (c_s1up) gi = {1'b0, ei} - 9'd1;
            else if (c_sldn) gi = (offs == 9'h1ff) ? 9'h1ff : {1'b0, ei} + offs;
            else gi = {1'b0, ei} + 9'd1;
            // a vrgatherei16 at SEW 8 holds a register's indices in two: uop ph takes elements ph * 8 ..
            if (act & ~(c_gei & (sew == 2'd0) & (j[3] != ph))) begin
               if ((c_slup & ({1'b0, ei} < offs)) | (c_s1up & (ei == 8'd0))) begin
                  if (c_s1up & (pq == 3'd0)) r_e = ep(r_e, sew, j[4:0], zx(ss1, sew));
               end else if (c_s1dn & ({1'b0, ei} == {1'b0, vl} - 9'd1)) begin
                  if (pq == 3'd0) r_e = ep(r_e, sew, j[4:0], zx(ss1, sew));
               end else if (gi >= {1'b0, vlmax}) begin
                  if (~(c_slup | c_s1up) & (pq == 3'd0)) r_e = ep(r_e, sew, j[4:0], 64'd0);
               end else if ((gi >> nl) == {6'd0, pq})
                  r_e = ep(r_e, sew, j[4:0], eg(vb, sew, gi[4:0] & ((5'd16 >> sew) - 5'd1)));
            end
         end
         res = r_e;
      end else if (c_cmpr) begin
         // vcompress, uop (pr, pq): register pq's elements whose vs1 bit is set (below vl) go to their
         // place among the set bits; those that land in register pr are written
         cnt = 8'd0;
         for (e = 0; e < 128; e = e + 1) if ((e < vl) & va[e] & ((e >> nl) < pq)) cnt = cnt + 8'd1;
         for (j = 0; j < 16; j = j + 1) if (j < (16 >> sew)) begin
            ei = ({5'd0, pq} << nl) + j[7:0];
            if ((ei < vl) & va[ei[6:0]]) begin
               if ((cnt >> nl) == {5'd0, pr}) r_e = ep(r_e, sew, cnt[4:0] & ((5'd16 >> sew) - 5'd1), eg(vb, sew, j[4:0]));
               cnt = cnt + 8'd1;
            end
         end
         res = r_e;
      end else begin
         // ---- element-wise, single width ----
         for (j = 0; j < 16; j = j + 1) if (j < (16 >> sew)) begin
            ei   = base + j[7:0];
            body = (ei >= vst) & (ei < vl);
            act  = body & (um | vm[ei[6:0]]);
            x    = eg(vb, sew, j[4:0]);
            y    = fvv ? eg(va, sew, j[4:0]) : zx(scal, sew);
            if ((opi & ((f6 == 6'b010111) | (f6 == 6'b010000) | (f6 == 6'b010010))) | (ffv & (f6 == 6'b010111))) begin
               // vmerge, vadc, vsbc: every body element, v0's bit the select or the carry
               a = alu(f6, 1'b0, fvi, sew, x, y, um | vm[ei[6:0]], vxrm);
               if (body) r_e = ep(r_e, sew, j[4:0], a[63:0]);
            end else if (c_xun & ~c_ext) begin
               case (f1)
                 5'b01000: z = brev8(x);
                 5'b01001: z = rev8w(x, sew);
                 5'b01010: z = brevw(x, sew);
                 5'b01100: z = {57'd0, clzw(x, sew)};
                 5'b01101: z = {57'd0, ctzw(x, sew)};
                 default:  z = {57'd0, popw(x)};
               endcase
               if (act) r_e = ep(r_e, sew, j[4:0], zx(z, sew));
            end else if (c_ext) begin
               // vzext/vsext.vf8 (vs1 0001x), vf4 (0010x), vf2 (0011x): element ei of the group at SEW / f,
               // in vs2's register ei / (n * f) (vb)
               nw = sew - ((f1[2:1] == 2'b01) ? 2'd3 : (f1[2:1] == 2'b10) ? 2'd2 : 2'd1);
               z  = eg(vb, nw, ei[4:0] & ((5'd16 >> nw) - 5'd1));
               if (act) r_e = ep(r_e, sew, j[4:0], zx(f1[0] ? sx(z, nw) : z, sew));
            end else if (c_mun & (f1 == 5'b10001)) begin
               if (act) r_e = ep(r_e, sew, j[4:0], {56'd0, ei});                        // vid
            end else if (c_mun & (f1 == 5'b10000)) begin
               cnt = 8'd0;                                                               // viota
               for (e = 0; e < 128; e = e + 1) if ((e < ei) & (e >= vst) & (e < vl) & vb[e] & (um | vm[e])) cnt = cnt + 8'd1;
               if (act) r_e = ep(r_e, sew, j[4:0], {56'd0, cnt});
            end else begin
               a = alu(f6, opm, fvi, sew, x, y, 1'b0, vxrm);
               if (act) begin r_e = ep(r_e, sew, j[4:0], a[63:0]);  s_e = s_e | a[64]; end
            end
         end
         res = r_e;  sat = s_e;
      end
   end
endmodule

`default_nettype wire
