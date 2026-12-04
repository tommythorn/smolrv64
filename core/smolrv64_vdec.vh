// The vector decode state and what the cracker knows of an instruction, defined once for the
// predecode (smolrv64_frontend), the slot decoders (smolrv64_dslot) and the F stage (smolrv64_core).
// Included inside a module.
//
// THE DECODE STATE (VST_W bits) is {vz, vtype[8:0], vl version[4:0]}: vtype is {vill, vma, vta,
// vsew[2:0], vlmul[2:0]} (vill alone set when it is), the version names the VL file's entry (its low
// 4 bits) that holds vl, one bit wider than the ring so a distance between two is exact (rule B8).
// vz says a vector instruction has been predecoded since the last refetch, so vstart is 0; else
// vstart is the CSR's, which only a refetching write or a trap changes. VLEN is 128.
`include "smolrv64_irec.vh"
localparam integer VST_W = `SMOLRV64_VST_W;
localparam integer UX_W  = `SMOLRV64_UX_W;         // a uop's index within its instruction (up to 128)
localparam integer VS_VZ = VST_W - 1;              // the decode state's vz bit
localparam [8:0]   VT_VILL = 9'h100;
localparam [VST_W-1:0] VST_RESET = {1'b0, VT_VILL, 5'd0};

function automatic is_opv(input [31:0] i);         // OP-V: arithmetic and the configuration ops
   is_opv = (i[6:0] == 7'b1010111);
endfunction
// a vector instruction: OP-V, or a LOAD-FP/STORE-FP of a vector width (not FLW/FLD/FLH/FLQ's)
function automatic is_vecins(input [31:0] i);
   is_vecins = is_opv(i) | (((i[6:2] == 5'b00001) | (i[6:2] == 5'b01001))
                            & ((i[14:12] == 3'b000) | (i[14] & (i[13:12] != 2'b00))));
endfunction
function automatic is_vset(input [31:0] i);        // vsetvli, vsetivli, vsetvl
   is_vset = is_opv(i) & (i[14:12] == 3'b111);
endfunction
function automatic is_vsetvl(input [31:0] i);      // vtype from a register (funct7 1000000)
   is_vsetvl = is_vset(i) & (i[31:25] == 7'b1000000);
endfunction
function automatic is_vseti(input [31:0] i);       // vsetivli: AVL is the 5-bit immediate in rs1
   is_vseti = is_vset(i) & (i[31:30] == 2'b11);
endfunction
function automatic is_vsetx(input [31:0] i);       // vsetvli: vtype is an immediate, AVL a register
   is_vsetx = is_vset(i) & ~i[31];
endfunction

// VLMAX of a legal 8-bit vtype at VLEN 128: (VLEN / SEW) * LMUL, 0 when vlmul is reserved, SEW is
// above 64 or a fractional LMUL leaves no element
function automatic [7:0] vlmax_of(input [7:0] vt);
   reg [7:0] e;                                    // VLEN / SEW
   begin
      e = (vt[5:3] == 3'd0) ? 8'd16 : (vt[5:3] == 3'd1) ? 8'd8 : (vt[5:3] == 3'd2) ? 8'd4
        : (vt[5:3] == 3'd3) ? 8'd2 : 8'd0;
      case (vt[2:0])
        3'd0: vlmax_of = e;        3'd1: vlmax_of = e << 1;
        3'd2: vlmax_of = e << 2;   3'd3: vlmax_of = e << 3;
        3'd5: vlmax_of = e >> 3;   3'd6: vlmax_of = e >> 2;   3'd7: vlmax_of = e >> 1;
        default: vlmax_of = 8'd0;                  // vlmul 100 is reserved
      endcase
   end
endfunction
// the vtype a vsetvli's or vsetivli's immediate asks for, legalized as Simmerv does: vill alone
// when a reserved bit is set or VLMAX would be 0
function automatic [8:0] vset_vtype(input [31:0] i);
   reg [10:0] z;
   begin
      z = is_vseti(i) ? {1'b0, i[29:20]} : i[30:20];
      vset_vtype = ((z[10:8] != 3'd0) || (vlmax_of(z[7:0]) == 8'd0)) ? VT_VILL : {1'b0, z[7:0]};
   end
endfunction
// vsetvli x0, x0 with a legal vtype keeps vl: no version, one uop
function automatic vset_keep(input [31:0] i);
   reg [8:0] t;
   begin
      t = vset_vtype(i);
      vset_keep = is_vsetx(i) & (i[19:15] == 5'd0) & (i[11:7] == 5'd0) & ~t[8];
   end
endfunction
// a vset that writes vl from its immediates allocates the next version
function automatic vset_alloc(input [31:0] i);
   vset_alloc = is_vset(i) & ~is_vsetvl(i) & ~vset_keep(i);
endfunction

// THE MOVES, the vector unit's instructions (unmasked: vm = 1). vmv.v.v/.x/.i (vs2 is not read, as
// Simmerv), vmv<nr>r.v (nr = 1, 2, 4 or 8, neither group past v31), vmv.s.x (vs2 = 0) and vmv.x.s
// (vs1 = 0). The vector unit's other operations are vop_* below.
function automatic is_vmvv(input [31:0] i);        // vmv.v.v (OPIVV), vmv.v.i (OPIVI), vmv.v.x (OPIVX)
   is_vmvv = is_opv(i) & (i[31:25] == 7'b0101111)
           & ((i[14:12] == 3'b000) | (i[14:12] == 3'b011) | (i[14:12] == 3'b100));
endfunction
function automatic is_vmvr(input [31:0] i);        // vmv<nr>r.v: OPIVI, nr - 1 in the immediate
   reg [5:0] nr;
   begin
      nr = {1'b0, i[19:15]} + 6'd1;
      is_vmvr = is_opv(i) & (i[31:25] == 7'b1001111) & (i[14:12] == 3'b011)
              & ((i[19:15] == 5'd0) | (i[19:15] == 5'd1) | (i[19:15] == 5'd3) | (i[19:15] == 5'd7))
              & (({1'b0, i[11:7]} + nr) <= 6'd32) & (({1'b0, i[24:20]} + nr) <= 6'd32);
   end
endfunction
function automatic is_vmvsx(input [31:0] i);       // vmv.s.x: OPMVX
   is_vmvsx = is_opv(i) & (i[31:25] == 7'b0100001) & (i[14:12] == 3'b110) & (i[24:20] == 5'd0);
endfunction
function automatic is_vmvxs(input [31:0] i);       // vmv.x.s: OPMVV
   is_vmvxs = is_opv(i) & (i[31:25] == 7'b0100001) & (i[14:12] == 3'b010) & (i[19:15] == 5'd0);
endfunction
// the moves: one uop a register they write
function automatic is_vmv(input [31:0] i);
   is_vmv = is_vmvv(i) | is_vmvr(i) | is_vmvsx(i) | is_vmvxs(i);
endfunction
// A SCALAR FROM AN X REGISTER (the .vx forms, OPIVX and OPMVX): uop 0 moves it into the hidden
// register VH0 (an FMV.D.X, through a lane like any int-to-FP op), the vector uops read it there.
// x0's needs no move-in: the uops read no rs1, and the F stage's scalar is zero (vx_zero)
function automatic vx_zero(input [31:0] i);
   vx_zero = (i[6:0] == 7'b1010111) & ((i[14:12] == 3'b100) | (i[14:12] == 3'b110)) & (i[19:15] == 5'd0);
endfunction
// a move whose scalar is moved in
function automatic vmv_x(input [31:0] i);
   vmv_x = ((is_vmvv(i) & (i[14:12] == 3'b100)) | is_vmvsx(i)) & ~vx_zero(i);
endfunction
localparam [6:0] VH0 = 7'd96;                      // the first hidden register
localparam [6:0] VH1 = 7'd97;                      // ...the second: a unit-stride access's base
localparam [6:0] VH2 = 7'd98;                      // ...the third: a reduction's running value
localparam [6:0] VH3 = 7'd99;                      // ...the fourth: an element-wise access's stride
localparam [6:0] XH1 = 7'd105;                     // an element-wise access's element address
localparam [6:0] XH4 = 7'd108;                     // ...and its {element, active}
localparam [6:0] XH0 = 7'd104;                     // the integer-kind hidden register (smolrv64_areg.vh)
// the registers one writes: nr, LMUL (1 for a fractional one), or 1
function automatic [3:0] vmv_regs(input [31:0] i, input [VST_W-1:0] s);
   vmv_regs = is_vmvr(i) ? {1'b0, i[17:15]} + 4'd1
            : (is_vmvv(i) & ~s[7]) ? (4'd1 << s[6:5]) : 4'd1;
endfunction

// THE WHOLE-REGISTER LOADS AND STORES, vl<nf>re<eew>.v and vs<nf>r.v (nf = 1, 2, 4 or 8, the group
// not past v31; vtype and vl are not read, so vill does not trap them). Each register is two 8-byte
// chunks through VH0, a chunk two uops: a load's FLD of the chunk into VH0 and its pack into the
// register (prestart bytes keep the old ones), a store's extract of the chunk into VH0 and its FSD.
// Position p of the uops is {register, chunk, second}: a fault at a chunk leaves the chunks before
// it written, and a retry cracks from the chunk vstart is in, every chunk before it done.
function automatic is_vwr(input [31:0] i, input st);   // st: a store's
   reg [5:0] nf;
   begin
      nf = {2'b00, i[31:29]} + 6'd1;
      is_vwr = (i[6:0] == (st ? 7'b0100111 : 7'b0000111))
             & ((i[14:12] == 3'b000) | (i[14] & (i[13:12] != 2'b00)))      // a vector width
             & (i[28:26] == 3'b000) & (i[24:20] == 5'b01000)                // mew 0, unit-stride, whole
             & ((i[31:29] == 3'd0) | (i[31:29] == 3'd1) | (i[31:29] == 3'd3) | (i[31:29] == 3'd7))
             & (({1'b0, i[11:7]} + nf) <= 6'd32);
   end
endfunction
function automatic is_vlr(input [31:0] i); is_vlr = is_vwr(i, 1'b0); endfunction
function automatic is_vsr(input [31:0] i); is_vsr = is_vwr(i, 1'b1); endfunction
// the position a whole-register access cracks from, and its uops: four a register, less the two
// of each chunk wholly before vstart (vstart counts elements of the encoding's EEW, i[13:12] its
// log2 bytes). Past the last element it is one uop that changes nothing: the last register's
// pack of nothing, or its second extract.
function automatic [6:0] vwr_c(input [31:0] i, input [6:0] vs);   // vstart's chunk
   reg [9:0] b;                                    // vstart in bytes
   begin
      b = {3'd0, vs} << i[13:12];
      vwr_c = b[9:3];
   end
endfunction
function automatic vwr_past(input [31:0] i, input [6:0] vs);
   vwr_past = vwr_c(i, vs) >= {2'b00, i[31:29], 1'b0} + 7'd2;
endfunction
function automatic [UX_W:0] vwr_s0(input [31:0] i, input [6:0] vs);
   reg [6:0] c;
   begin
      c = vwr_c(i, vs);
      vwr_s0 = ~vwr_past(i, vs) ? ({{(UX_W-6){1'b0}}, c} << 1)
             : {{(UX_W-4){1'b0}}, i[31:29], 2'b00} + (is_vlr(i) ? 3 : 2);
   end
endfunction

// THE UNIT-STRIDE LOADS AND STORES, vle<eew>.v, vle<eew>ff.v and vse<eew>.v (vm = 1, nf = 1, lumop 0
// or a load's 10000, mew 0), of EMUL = EEW / SEW * LMUL registers (one for a fractional EMUL), through
// the scalar LSU a doubleword at a time (docs/PLAN-2026-11-25-vector.md §8): the base b moves into VH1,
// then the end uop writes XH0 = {o + vstart * EEW, o + vl * EEW} (o = b mod 8, bytes from b - o), and
// doubleword k of the access, [b - o + 8k, + 8), aligned, k = 0 .. 2 * EMUL, takes the active bytes of
// that range. An aligned doubleword lies in one page, so a fault-only-first load's fault in one is at
// the element of its first active byte; past element 0 it is the trim (smolrv64_core's sy_ff).
function automatic is_vus(input [31:0] i, input st);
   is_vus = (i[6:0] == (st ? 7'b0100111 : 7'b0000111))
          & ((i[14:12] == 3'b000) | (i[14] & (i[13:12] != 2'b00)))           // a vector width
          & (i[31:25] == 7'b0000001)                                         // nf 1, mew 0, unit-stride, vm 1
          & ((i[24:20] == 5'd0) | (~st & (i[24:20] == 5'b10000))             // or fault-only-first
             | ((i[24:20] == 5'b01011) & (i[14:12] == 3'b000)));             // or vlm.v / vsm.v
endfunction
function automatic is_vlm(input [31:0] i);           // vlm.v, vsm.v: ceil(vl / 8) bytes, one register
   is_vlm = (i[24:20] == 5'b01011);
endfunction
function automatic [1:0] vus_eew(input [31:0] i);  // log2 of its element's bytes
   vus_eew = i[14] ? i[13:12] : 2'd0;
endfunction
// its registers, EMUL (one for a fractional EMUL), or 0: illegal (EMUL above 8 or below 1/8, vill, the
// group past v31; a segment access's nf groups of one)
function automatic [3:0] vus_regs(input [31:0] i, input [VST_W-1:0] s);
   reg signed [4:0] el;
   reg [3:0]        n;
   begin
      el = $signed({3'b000, vus_eew(i)}) - $signed({3'b000, s[9:8]}) + $signed({s[7], s[7], s[7:5]});
      n  = (el <= 0) ? 4'd1 : (4'd1 << el[1:0]);
      vus_regs = (s[13] | (el > 3) | (el < -3) | (({1'b0, i[11:7]} + {2'b00, n} + {3'b000, i[31:29]}) > 6'd32)) ? 4'd0 : n;
      if (is_vlm(i)) vus_regs = s[13] ? 4'd0 : 4'd1;
   end
endfunction
// a load's uop ux, {kind, k, r}: kind 0 the base's move-in, 1 the end, 2 doubleword k's load into VH0,
// 3 its pack into register r of the group. Each doubleword's packs follow its load: k = 0 and
// k = 2 * EMUL into one register, an odd k into register (k - 1) / 2, an even one into the registers
// k / 2 - 1 and k / 2. 5 * EMUL + 3 uops.
function automatic [9:0] vle_at(input [UX_W-1:0] ux);
   reg [UX_W-1:0] t, q6;
   reg [2:0]      m, q;
   integer        j;
   begin
      t = ux - 4;  m = 3'd0;
      for (j = 1; j < 8; j = j + 1) if ({26'd0, t} >= 5 * j) m = j[2:0];
      q6 = t - ({{(UX_W-5){1'b0}}, m, 2'b00} + {{(UX_W-3){1'b0}}, m});   // t - 5m
      q  = q6[2:0];
      if (ux < 2)      vle_at = {ux[1:0], 8'd0};
      else if (ux < 4) vle_at = {ux[0] ? 2'd3 : 2'd2, 8'd0};
      else case (q)
        3'd0:    vle_at = {2'd2, {1'b0, m, 1'b1}, 3'd0};         // load 2m + 1
        3'd1:    vle_at = {2'd3, {1'b0, m, 1'b1}, m};            // ...its pack into m
        3'd2:    vle_at = {2'd2, {1'b0, m, 1'b0} + 5'd2, 3'd0};  // load 2m + 2
        3'd3:    vle_at = {2'd3, {1'b0, m, 1'b0} + 5'd2, m};     // ...its pack into m
        default: vle_at = {2'd3, {1'b0, m, 1'b0} + 5'd2, m + 3'd1};   // ...and into m + 1
      endcase
   end
endfunction
// a store's uop ux, {kind, k, ra, rb}: kind 0 the base's move-in, 1 the end, 2 doubleword k's
// extract into VH0 from registers ra and rb of the group (the doubleword's bytes are in [ra, rb]), 3
// its store. 4 * EMUL + 4 uops.
function automatic [12:0] vse_at(input [UX_W-1:0] ux, input [3:0] e);
   reg [UX_W-1:0] t;
   reg [4:0]      k;
   reg [2:0]      ra, rb;
   begin
      t  = ux - 2;  k = t[5:1];
      ra = (k == 5'd0) ? 3'd0 : k[3:1] - {2'd0, ~k[0]};                   // (k - 1) >> 1
      rb = (k[0] | (k == 5'd0) | (k == {e, 1'b0})) ? ra : ra + 3'd1;
      vse_at = (ux < 2) ? {ux[1:0], 11'd0} : {t[0] ? 2'd3 : 2'd2, k, ra, rb};
   end
endfunction

// THE UNIT-STRIDE SEGMENT ACCESSES, vlseg<nf>e<eew>.v, vlseg<nf>e<eew>ff.v and vsseg<nf>e<eew>.v (nf
// 2 .. 8, vm = 1, mew 0), as unit-stride accesses of the segments' bytes, one a register of the
// field groups: chunk j = 0 .. EMUL - 1 (one for a fractional EMUL) is segments [j * n, j * n + n),
// n = 16 >> EEW, bytes [o + 16 * nf * j, o + 16 * nf * (j + 1)) of the access [o, o + vl * nf * EEW)
// (it cracks so at vz alone: vstart is 0), its end bounding it to those, and its doubleword k = 0 ..
// 2 * nf (the access's 2 * nf * j + k) into or from register j of field f's group, vd + f * EMUL + j,
// whose byte q is the chunk's byte ((q >> EEW) * nf + f) << EEW | q mod EEW. Its uops are a
// unit-stride access's kinds (vsg_at), in runs of S = 2^vsg_ls (nf + 1 rounded up, so a uop's index
// splits by shifts; the spare ones are ALU nops), and carry the instruction's word with mew set
// (vsg_word), which no instruction is. A masked one, or one not at vz, is element-wise.
function automatic is_vsgi(input [31:0] i, input st);   // the instruction
   is_vsgi = (i[6:0] == (st ? 7'b0100111 : 7'b0000111))
           & ((i[14:12] == 3'b000) | (i[14] & (i[13:12] != 2'b00)))
           & (i[31:29] != 3'd0) & (i[28:25] == 4'b0001)
           & ((i[24:20] == 5'd0) | (~st & (i[24:20] == 5'b10000)));
endfunction
function automatic [1:0] vsg_el(input [31:0] i, input [VST_W-1:0] s);   // log2 of its chunks
   reg signed [4:0] el;
   begin
      el = $signed({3'b000, vus_eew(i)}) - $signed({3'b000, s[9:8]}) + $signed({s[7], s[7], s[7:5]});
      vsg_el = (el <= 0) ? 2'd0 : el[1:0];
   end
endfunction
function automatic [31:0] vsg_word(input [31:0] i);
   vsg_word = i | 32'h1000_0000;
endfunction
function automatic is_vsg(input [31:0] i, input st);   // a uop's word
   is_vsg = (i[6:0] == (st ? 7'b0100111 : 7'b0000111))
          & ((i[14:12] == 3'b000) | (i[14] & (i[13:12] != 2'b00)))
          & (i[31:29] != 3'd0) & (i[28:25] == 4'b1001);
endfunction
function automatic [2:0] vsg_ls(input [31:0] i);      // log2 of a doubleword's uops
   vsg_ls = (i[31:29] <= 3'd2) ? 3'd2 : (i[31:29] <= 3'd6) ? 3'd3 : 3'd4;
endfunction
// uop ux, in a unit-stride access's encodings (vle_at, vse_at): group g = ux >> vsg_ls of S uops, chunk
// j's G = 2 * nf + 2 of them; its group 0 is the move-in (chunk 0's; a spare in the others), the end,
// then spares; its group k + 1 is doubleword k's: a load's spares, its load, then a pack into each field
// f; a store's spares, an extract from each field f, then its store. A spare is an ALU nop.
// EMUL * (2 * nf + 2) * S uops.
function automatic [17:0] vsg_at(input [31:0] i, input [UX_W-1:0] ux);   // {spare, kind, k, f, j, K}, kind as vle_at's
   reg [UX_W-1:0] g;
   reg [6:0]      gg, g1, g2, g3, gl, kk;
   reg [4:0]      sl, s0, sm, k;
   reg [1:0]      j;
   begin
      sm = (5'd1 << vsg_ls(i)) - 5'd1;
      g  = ux >> vsg_ls(i);  sl = ux[4:0] & sm;
      gg = {3'b000, i[31:29], 1'b0} + 7'd4;                  // G
      g1 = (g[6:0] >= gg) ? gg : 7'd0;                       // ...times j: the chunk's first group
      g2 = (g[6:0] >= {gg[5:0], 1'b0}) ? {gg[5:0], 1'b0} : g1;
      g3 = (g[6:0] >= {gg[5:0], 1'b0} + gg) ? {gg[5:0], 1'b0} + gg : g2;
      j  = {1'b0, g[6:0] >= gg} + {1'b0, g[6:0] >= {gg[5:0], 1'b0}} + {1'b0, g[6:0] >= {gg[5:0], 1'b0} + gg};
      gl = g[6:0] - g3;
      k  = gl[4:0] - 5'd1;
      kk = g[6:0] - {4'd0, j, 1'b0} - 7'd1;                  // the access's doubleword, 2 * nf * j + k
      s0 = sm - ({2'b00, i[31:29]} + 5'd1);                  // a load's load, a store's first extract
      if (gl == 7'd0)                           vsg_at = {(sl > 5'd1) | ((sl == 5'd0) & (j != 2'd0)), sl == 5'd1 ? 2'd1 : 2'd0, 8'd0, j, 5'd0};
      else if (sl < s0)                         vsg_at = {1'b1, 2'd0, 15'd0};
      else if (i[5] ? (sl == sm) : (sl == s0))  vsg_at = {1'b0, i[5] ? 2'd3 : 2'd2, k, 3'd0, j, kk[4:0]};
      else                                      vsg_at = {1'b0, i[5] ? 2'd2 : 2'd3, k, i[5] ? sl[2:0] - s0[2:0] : sl[2:0] - s0[2:0] - 3'd1, j, kk[4:0]};
   end
endfunction
// THE ELEMENT-WISE ACCESSES: strided (mop 10), indexed (01, 11), the segments (nf > 1) and a masked
// unit-stride one, fault-only-first (lumop 10000) or not. Each element and field of the group, its slot
// (element << log2 of the padded fields | field), is four uops through the scalar LSU after the base's
// move-in into VH1 (a strided one's stride into VH3 too): ADDR (the vector unit: its address less its
// access's immediate into XH1), CTRL in a run of 16 slots' first (the vector unit: whether each of the
// run's slots is active into XH4's 16 low bits: at or past vstart, below vl, its mask bit, a field below
// nf; a spare, an ALU nop, in the others), then a load's access (rs1 XH1, rs2 XH4, its immediate
// {element, slot mod 16}: the lane makes an inactive one null, a fault's vstart is the element) and
// INSERT (VH0 into its element of vd), or a store's EXTRACT (its element into VH0) and access (its data
// VH0 as rs3). The fields are padded to a power of two (the padding's uops are inactive), so a uop's
// place is bits.
function automatic is_vel(input [31:0] i, input st);
   reg [4:0] lu;
   begin
      lu = i[24:20];
      is_vel = (i[6:0] == (st ? 7'b0100111 : 7'b0000111))
             & ((i[14:12] == 3'b000) | (i[14] & (i[13:12] != 2'b00))) & ~i[28]
             & ((i[27:26] != 2'b00)                                                        // strided, indexed
                | (((lu == 5'd0) | (~st & (lu == 5'b10000))) & ((i[31:29] != 3'd0) | ~i[25])));   // segments, masked
   end
endfunction
function automatic is_vff(input [31:0] i);           // a fault-only-first load
   is_vff = (i[6:0] == 7'b0000111) & (i[27:26] == 2'b00) & (i[24:20] == 5'b10000);
endfunction
function automatic vel_ix(input [31:0] i);           // indexed
   vel_ix = i[26];
endfunction
function automatic [1:0] vel_eew(input [31:0] i, input [VST_W-1:0] s);   // the data's log2 bytes
   vel_eew = vel_ix(i) ? s[9:8] : vus_eew(i);
endfunction
function automatic [1:0] vel_nfl(input [31:0] i);    // log2 of the fields, padded
   vel_nfl = (i[31:29] == 3'd0) ? 2'd0 : (i[31:29] == 3'd1) ? 2'd1 : (i[31:29] <= 3'd3) ? 2'd2 : 2'd3;
endfunction
// the data group's registers (EMUL, one when fractional), or 0: illegal
function automatic [3:0] vel_regs(input [31:0] i, input [VST_W-1:0] s);
   reg signed [4:0] el, il;
   reg [3:0] n;
   reg [4:0] nf;
   begin
      el = vel_ix(i) ? $signed({s[7], s[7], s[7:5]})
         : $signed({3'b000, vus_eew(i)}) - $signed({3'b000, s[9:8]}) + $signed({s[7], s[7], s[7:5]});
      il = $signed({3'b000, vus_eew(i)}) - $signed({3'b000, s[9:8]}) + $signed({s[7], s[7], s[7:5]});
      n  = (el <= 0) ? 4'd1 : (4'd1 << el[1:0]);
      nf = {2'b00, i[31:29]} + 5'd1;
      vel_regs = (s[13] | (el > 3) | (el < -3) | (vel_ix(i) & ((il > 3) | (il < -3)))
                  | (({4'd0, nf} * {5'd0, n}) > 9'd8) | (({5'd0, i[11:7]} + {5'd0, nf} * {6'd0, n}) > 10'd32)
                  | (~i[25] & (i[6:0] == 7'b0000111) & (i[11:7] == 5'd0))) ? 4'd0 : n;   // a masked load into v0
   end
endfunction
function automatic [UX_W:0] vel_n(input [31:0] i, input [VST_W-1:0] s);
   vel_n = ({{(UX_W-7){1'b0}}, vlmax_of(s[12:5])} << ({1'b0, vel_nfl(i)} + 3'd2)) + 1 + {{UX_W{1'b0}}, i[27:26] == 2'b10};
endfunction
// uop ux's {spare, kind, field, element}: kind 0 the base's move-in, 1 the stride's, 2 ADDR, 3 CTRL, 4
// the access, 5 INSERT / EXTRACT (a store's EXTRACT is before its access: its kinds 5 then 4); CTRL's
// position in a slot past its run's first is a spare
function automatic [13:0] vel_at(input [31:0] i, input [UX_W-1:0] ux);
   reg [UX_W-1:0] k;
   reg [1:0]      su, rl;
   reg [8:0]      e;
   begin
      su = (i[27:26] == 2'b10) ? 2'd2 : 2'd1;
      k  = ux - {{(UX_W-2){1'b0}}, su};
      rl = k[1:0];
      e  = k[UX_W-1:2] >> vel_nfl(i);
      if (ux < {{(UX_W-2){1'b0}}, su}) vel_at = {1'b0, ux[0] ? 3'd1 : 3'd0, 10'd0};
      else vel_at = {(rl == 2'd1) & (k[5:2] != 4'd0),
                     (rl == 2'd0) ? 3'd2 : (rl == 2'd1) ? 3'd3 : (i[5] ? ((rl == 2'd2) ? 3'd5 : 3'd4) : ((rl == 2'd2) ? 3'd4 : 3'd5)),
                     k[4:2] & ((3'd1 << vel_nfl(i)) - 3'd1), e[6:0]};
   end
endfunction
// a slot's position in its run of 16, from its field and element; the access's immediate is
// {element, this}, which ADDR takes off the address
function automatic [3:0] vel_sl(input [31:0] i, input [2:0] f, input [6:0] e);
   reg [9:0] s;
   begin
      s = ({3'd0, e} << vel_nfl(i)) | {7'd0, f};
      vel_sl = s[3:0];
   end
endfunction
// THE MOVE-IN of a stride (rs2) into VH3: FMV.D.X of the instruction's rs2
function automatic [31:0] mvin2_word(input [31:0] i);
   mvin2_word = {5'b11110, 2'b01, 5'd0, i[24:20], 3'b000, 5'd0, 7'b1010011};
endfunction

// the instruction's uops, from the decode state before it and vstart: a vset that allocates is two
// (the vl write, then rd); a move one a register it writes, after the scalar's move-in; a
// whole-register access four a register from vstart's chunk on; a unit-stride load 5 * EMUL + 3, a
// store 4 * EMUL + 4, a unit-stride segment access EMUL * (2 * nf + 2) * S; anything else one (vsetvl too: it is a SYSQ op, which writes the decode state itself and refetches
// what follows, and an illegal one, which traps)
function automatic [UX_W:0] uop_count(input [31:0] i, input [VST_W-1:0] s, input [6:0] vs);
   reg [UX_W:0] n;
   begin
      n = {{(UX_W-4){1'b0}}, i[31:29], 2'b00} + 4;  // a whole-register access's uops from 0: 4 * nf
      uop_count = vset_alloc(i) ? 2
                : (is_vmv(i) & ~s[13]) ? {{(UX_W-3){1'b0}}, vmv_regs(i, s)} + {{UX_W{1'b0}}, vmv_x(i)}
                : (vop_n(i, s) != 0) ? vop_n(i, s)
                : ((is_vlr(i) | is_vsr(i)) & ~vwr_past(i, vs)) ? n - vwr_s0(i, vs)
                : (is_vus(i, 1'b0) & (vus_regs(i, s) != 4'd0)) ? {{(UX_W-3){1'b0}}, vus_regs(i, s)} * 5 + 3
                : (is_vus(i, 1'b1) & (vus_regs(i, s) != 4'd0)) ? {{(UX_W-3){1'b0}}, vus_regs(i, s)} * 4 + 4
                : ((is_vsgi(i, 1'b0) | is_vsgi(i, 1'b1)) & s[VS_VZ] & (vel_regs(i, s) != 4'd0))
                  ? (({{(UX_W-3){1'b0}}, i[31:29], 1'b0} + 4) << vsg_el(i, s)) << vsg_ls(i)   // a chunk's group 0 and 2 nf + 1 doublewords
                : ((is_vel(i, 1'b0) | is_vel(i, 1'b1)) & (vel_regs(i, s) != 4'd0)) ? vel_n(i, s)
                : 1;
   end
endfunction
// the decode state after the instruction, from the state before it
function automatic [VST_W-1:0] vst_after(input [31:0] i, input [VST_W-1:0] s);
   vst_after = {s[VS_VZ] | is_vecins(i),
                vset_alloc(i) ? {vset_vtype(i), s[4:0] + 5'd1}
              : (is_vset(i) & ~is_vsetvl(i)) ? {vset_vtype(i), s[4:0]} : s[VST_W-2:0]};
endfunction

// THE VL UOP's internal word (uop 0 of a vset that allocates): an OP-FP op of a class no
// instruction uses (funct5 10111), which decode_fp calls an in-core op with an integer source, so it
// issues in its lane, which hands rs1 to the F stage. {10111, form, vtype[7:3], rs1, vtype[2:0], 0,
// OP-FP}; form 0 takes AVL from rs1, 1 from the immediate in the rs1 field, 2 is VLMAX (rs1 = x0,
// rd != x0); a vill vtype is vlmul 100, VLMAX 0, so vl is 0. Its destination is the VL file's entry,
// named by the record's rd (VL_ID + the version), never renamed.
localparam [6:0] VL_ID = 7'd112;
function automatic [31:0] vl_word(input [31:0] i);
   reg [1:0] form;
   reg [8:0] t;
   reg [7:0] vt;
   begin
      form = is_vseti(i) ? 2'd1 : (i[19:15] == 5'd0) ? 2'd2 : 2'd0;
      t    = vset_vtype(i);
      vt   = t[8] ? 8'b0000_0100 : t[7:0];
      vl_word = {5'b10111, form, vt[7:3], i[19:15], vt[2:0], 5'd0, 7'b1010011};
   end
endfunction
function automatic is_vlword(input [31:0] i);
   is_vlword = (i[6:0] == 7'b1010011) & (i[31:27] == 5'b10111);
endfunction
// the vl a VL uop writes: min(AVL, VLMAX)
function automatic [7:0] vl_of(input [31:0] w, input [63:0] rs1);
   reg [7:0] m;
   begin
      m = vlmax_of({w[24:20], w[14:12]});
      case (w[26:25])
        2'd0:    vl_of = (rs1 < {56'd0, m}) ? rs1[7:0] : m;
        2'd1:    vl_of = ({3'd0, w[19:15]} < m) ? {3'd0, w[19:15]} : m;
        default: vl_of = m;
      endcase
   end
endfunction
// THE MOVE-IN's internal word: FMV.D.X of the instruction's rs1 (its destination is VH0)
function automatic [31:0] mvin_word(input [31:0] i);
   mvin_word = {5'b11110, 2'b01, 5'd0, i[19:15], 3'b000, 5'd0, 7'b1010011};
endfunction
// THE END UOP's internal word (a unit-stride access's uop 1): an OPMVV op with vs1 11111, which no
// instruction is (VWXUNARY0), so decode_fp calls it the vector unit's with an x-register result; vs2
// holds log2 EEW and rd nf - 1. The F stage writes XH0 = {o + vstart * nf * EEW, o + vl * nf * EEW}
// from VH1's low bits.
function automatic [31:0] vend_word(input [31:0] i);
   vend_word = {6'b010000, 1'b1, 2'b00, is_vlm(i), vus_eew(i), 5'b11111, 3'b010, 2'b00, i[31:29], 7'b1010111};   // vs2: {vlm, EEW}
endfunction
function automatic is_vend(input [31:0] i);
   is_vend = (i[6:0] == 7'b1010111) & (i[14:12] == 3'b010) & (i[31:26] == 6'b010000) & (i[19:15] == 5'b11111);
endfunction
// csrr rd, vl (csrrs or csrrc with rs1 x0, csrrsi or csrrci with uimm 0) is one in-core uop, not the
// SYSQ's: an OPMVV op with vs1 11110, which no instruction is (VWXUNARY0). Like every vector uop it
// reads its version's entry of the VL file, so it waits on that version's VL uop and no other, and the
// F stage returns vl into rd. A trim rewrites the entry and refetches what follows it.
function automatic is_rdvl(input [31:0] i);
   is_rdvl = (i[6:0] == 7'b1110011) & i[13] & (i[19:15] == 5'd0) & (i[31:20] == 12'hC20);
endfunction
function automatic [31:0] vrdvl_word(input [31:0] i);
   vrdvl_word = {6'b010000, 1'b1, 5'd0, 5'b11110, 3'b010, i[11:7], 7'b1010111};
endfunction
function automatic is_vrdvl(input [31:0] i);
   is_vrdvl = (i[6:0] == 7'b1010111) & (i[14:12] == 3'b010) & (i[31:26] == 6'b010000) & (i[19:15] == 5'b11110);
endfunction

// A VECTOR UOP keeps its instruction's word (the last retires it); what else the F stage needs rides
// in the record's immediate, the uop's place: {vz, vsew[1:0], vlmul[2:0], h, x, k[4:0] (q in k's low
// three bits), r}: the destination register r of the group, a source register q, a half h, a class's
// last pass x, a unit-stride access's doubleword k; a whole-register pack's or extract's chunk is
// bit 4.
localparam integer VP_W = 16;
localparam integer VP_VZ = VP_W - 1;
function automatic [VP_W-1:0] vp(input [VST_W-1:0] s, input h, input x, input [4:0] k, input [2:0] r);
   vp = {s[VS_VZ], s[9:8], s[7:5], h, x, k, r};
endfunction
function automatic [VP_W-1:0] vpos_of(input [31:0] i, input [UX_W-1:0] ux, input [VST_W-1:0] s);
   reg [UX_W-1:0] r;
   begin
      r = ux - {{(UX_W-1){1'b0}}, vmv_x(i)};
      vpos_of = vp(s, 1'b0, 1'b0, 5'd0, r[2:0]);
   end
endfunction

// THE VECTOR UNIT'S OPERATIONS (smolrv64_vu): every OP-V instruction but the configuration ops and
// the moves. vop_n is its uops, 0 for an encoding the core does not take (illegal); vop_at is uop
// ux's {move-in, rd kind[1:0], rd's register offset[2:0], rs1 kind[1:0], its offset[2:0], rs2 (vs2 +
// its offset)[3:0], rs3 (v0), its place's h, x, q, r}: rd 0 vd + offset, 1 the x-register rd, 2 VH2;
// rs1 0 none, 1 vs1 + offset, 2 VH0 (the x-register moved in by uop 0, the move-in), 3 VH2.
function automatic [3:0] vop_l(input [VST_W-1:0] s);       // LMUL's registers (1 when fractional)
   vop_l = s[7] ? 4'd1 : (4'd1 << s[6:5]);
endfunction
function automatic [1:0] vop_ll(input [VST_W-1:0] s);      // ...its log2
   vop_ll = s[7] ? 2'd0 : s[6:5];
endfunction
function automatic [3:0] vop_cls(input [31:0] i);
   // 1 element-wise, 2 a mask destination per register, 3 one uop (mask logic, vcpop/vfirst,
   // vmsbf/sif/of), 4 widening, 5 narrowing, 6 reduction, 7 n x n (slides, gathers, vcompress),
   // 8 vrgatherei16, 9 vzext/vsext; 0 not one
   reg [5:0] f6;
   reg [2:0] f;
   reg       m, iv, ix, ii, mv, mx, fv, ff, x1;
   reg [4:0] v1;
   begin
      f6 = i[31:26];  f = i[14:12];  m = i[25];  x1 = (i[6:0] == 7'b1010111);  v1 = i[19:15];
      iv = x1 & (f == 3'b000);  ix = x1 & (f == 3'b100);  ii = x1 & (f == 3'b011);
      mv = x1 & (f == 3'b010);  mx = x1 & (f == 3'b110);  fv = x1 & (f == 3'b001);  ff = x1 & (f == 3'b101);
      vop_cls = 4'd0;
      if (iv | ix | ii) case (f6)
        6'b000000, 6'b001001, 6'b001010, 6'b001011, 6'b100000, 6'b100001, 6'b100101, 6'b101000,
        6'b101001, 6'b101010, 6'b101011, 6'b010100:         vop_cls = 4'd1;
        6'b000001, 6'b000010, 6'b000100, 6'b000101, 6'b000110, 6'b000111, 6'b100010, 6'b100011:
                                                             vop_cls = ii ? 4'd0 : 4'd1;
        6'b000011:                                           vop_cls = iv ? 4'd0 : 4'd1;
        6'b010101:                                           vop_cls = 4'd1;                       // vrol, vror.vi's high form
        6'b010000:                                           vop_cls = m ? 4'd0 : 4'd1;            // vadc
        6'b010010:                                           vop_cls = (m | ii) ? 4'd0 : 4'd1;     // vsbc
        6'b010111:                                           vop_cls = m ? 4'd0 : 4'd1;            // vmerge (vm = 1: the moves)
        6'b010001, 6'b011000, 6'b011001, 6'b011100, 6'b011101: vop_cls = 4'd2;
        6'b010011, 6'b011010, 6'b011011:                     vop_cls = ii ? 4'd0 : 4'd2;
        6'b100111:                                           vop_cls = ii ? 4'd0 : 4'd1;           // vsmul (vmv<nr>r.v: a move)
        6'b011110, 6'b011111:                                vop_cls = iv ? 4'd0 : 4'd2;
        6'b101100, 6'b101101, 6'b101110, 6'b101111:          vop_cls = 4'd5;
        6'b110000, 6'b110001:                                vop_cls = iv ? 4'd6 : 4'd0;           // vwredsum(u)
        6'b110101:                                           vop_cls = 4'd4;                       // vwsll
        6'b001100:                                           vop_cls = 4'd7;                       // vrgather
        6'b001110:                                           vop_cls = iv ? 4'd8 : 4'd7;           // vrgatherei16, vslideup
        6'b001111:                                           vop_cls = iv ? 4'd0 : 4'd7;           // vslidedown
        default:                                             vop_cls = 4'd0;
      endcase
      else if (mv | mx) case (f6)
        6'b000000, 6'b000001, 6'b000010, 6'b000011, 6'b000100, 6'b000101, 6'b000110, 6'b000111:
                                                             vop_cls = mv ? 4'd6 : 4'd0;
        6'b001000, 6'b001001, 6'b001010, 6'b001011:          vop_cls = 4'd1;
        6'b100000, 6'b100001, 6'b100010, 6'b100011, 6'b100100, 6'b100101, 6'b100110, 6'b100111,
        6'b101001, 6'b101011, 6'b101101, 6'b101111:          vop_cls = 4'd1;                       // smolrv64_vmd's
        6'b111000, 6'b111010, 6'b111011, 6'b111100, 6'b111101, 6'b111111: vop_cls = 4'd4;
        6'b111110:                                           vop_cls = mx ? 4'd4 : 4'd0;           // vwmaccus.vx
        6'b001110, 6'b001111:                                vop_cls = mx ? 4'd7 : 4'd0;           // vslide1up/down
        6'b010000:                                           vop_cls = (mv & ((i[19:15] == 5'b10000) | (i[19:15] == 5'b10001))) ? 4'd3 : 4'd0;
        6'b010010:                                           vop_cls = ~mv ? 4'd0 : (i[19:18] == 2'b00) ? (((i[17:15] >= 3'd2)) ? 4'd9 : 4'd0)
                                                                     : ((i[19:15] == 5'b01000) | (i[19:15] == 5'b01001) | (i[19:15] == 5'b01010)
                                                                        | (i[19:15] == 5'b01100) | (i[19:15] == 5'b01101) | (i[19:15] == 5'b01110)) ? 4'd1 : 4'd0;
        6'b010100:                                           vop_cls = ~mv ? 4'd0 : ((i[19:15] == 5'b00001) | (i[19:15] == 5'b00010) | (i[19:15] == 5'b00011)) ? 4'd3
                                                                     : ((i[19:15] == 5'b10000) | (i[19:15] == 5'b10001)) ? 4'd1 : 4'd0;   // viota, vid
        6'b010111:                                           vop_cls = (mv & m) ? 4'd7 : 4'd0;     // vcompress
        6'b011000, 6'b011001, 6'b011010, 6'b011011, 6'b011100, 6'b011101, 6'b011110, 6'b011111:
                                                             vop_cls = (mv & m) ? 4'd3 : 4'd0;     // the mask logic
        6'b110000, 6'b110001, 6'b110010, 6'b110011, 6'b110100, 6'b110101, 6'b110110, 6'b110111:
                                                             vop_cls = 4'd4;
        default:                                             vop_cls = 4'd0;
      endcase
      else if (fv | ff) case (f6)                            // floating point (OPFVV, OPFVF)
        6'b000000, 6'b000010, 6'b000100, 6'b000110, 6'b001000, 6'b001001, 6'b001010, 6'b100000, 6'b100100,
        6'b101000, 6'b101001, 6'b101010, 6'b101011, 6'b101100, 6'b101101, 6'b101110, 6'b101111:
                                                             vop_cls = 4'd1;
        6'b100001, 6'b100111:                                vop_cls = ff ? 4'd1 : 4'd0;           // vfrdiv, vfrsub
        6'b010111:                                           vop_cls = ff ? 4'd1 : 4'd0;           // vfmerge, vfmv.v.f
        6'b000001, 6'b000011, 6'b000101, 6'b000111, 6'b110001, 6'b110011:
                                                             vop_cls = fv ? 4'd6 : 4'd0;           // the reductions
        6'b001110, 6'b001111:                                vop_cls = ff ? 4'd7 : 4'd0;           // vfslide1up/down
        6'b010000:                                           vop_cls = ((fv & (v1 == 5'd0)) | (ff & (i[24:20] == 5'd0))) ? 4'd3 : 4'd0;   // vfmv.f.s, vfmv.s.f
        6'b010010:                                           vop_cls = ~fv ? 4'd0                  // VFUNARY0: the conversions
                                                                     : ((v1 == 5'b00000) | (v1 == 5'b00001) | (v1 == 5'b00010) | (v1 == 5'b00011)
                                                                        | (v1 == 5'b00110) | (v1 == 5'b00111)) ? 4'd1
                                                                     : ((v1[4:3] == 2'b01) & (v1[2:0] != 3'b101)) ? 4'd4
                                                                     : v1[4] ? 4'd5 : 4'd0;
        6'b010011:                                           vop_cls = (fv & ((v1 == 5'b00000) | (v1 == 5'b00100) | (v1 == 5'b00101) | (v1 == 5'b10000))) ? 4'd1 : 4'd0;
        6'b011000, 6'b011001, 6'b011011, 6'b011100:          vop_cls = 4'd2;
        6'b011101, 6'b011111:                                vop_cls = ff ? 4'd2 : 4'd0;           // vmfgt, vmfge
        6'b110000, 6'b110010, 6'b110100, 6'b110110, 6'b111000, 6'b111100, 6'b111101, 6'b111110, 6'b111111:
                                                             vop_cls = 4'd4;
        default:                                             vop_cls = 4'd0;
      endcase
   end
endfunction
// a floating-point one: OPFVV or OPFVF
function automatic vop_f(input [31:0] i);
   vop_f = (i[6:0] == 7'b1010111) & ((i[14:12] == 3'b001) | (i[14:12] == 3'b101));
endfunction
// ...that smolrv64_vfp computes (the moves, vfmerge and the slides are the F stage's)
function automatic vop_fp(input [31:0] i);
   vop_fp = vop_f(i) & (vop_cls(i) != 4'd0) & (i[31:26] != 6'b010000) & (i[31:26] != 6'b010111)
          & (i[31:26] != 6'b001110) & (i[31:26] != 6'b001111);
endfunction
// a floating-point one's SEW is 32 or 64; at 16 only Zvfhmin's conversions (binary16 to and from
// binary32) and the 16-bit integers' to and from binary32
function automatic vop_fsew(input [31:0] i, input [1:0] sew);
   reg [4:0] v1;
   begin
      v1 = i[19:15];
      vop_fsew = (sew == 2'd2) | (sew == 2'd3)
               | ((sew == 2'd1) & (i[31:26] == 6'b010010) & ((v1 == 5'b01010) | (v1 == 5'b01011) | (v1 == 5'b01100)
                                                             | (v1 == 5'b10000) | (v1 == 5'b10001) | (v1 == 5'b10100)
                                                             | (v1 == 5'b10110) | (v1 == 5'b10111)));
   end
endfunction
// a multiply, divide or shift: smolrv64_vmd's, several cycles. The shifts: vsll, vsrl, vsra, vssrl,
// vssra, vnsrl, vnsra, vnclipu and vnclip (.vv, .vx, .vi; the narrowing ones' .wv, .wx, .wi)
function automatic vop_md(input [31:0] i);
   vop_md = (i[6:0] == 7'b1010111)
          & ((((i[14:12] == 3'b010) | (i[14:12] == 3'b110)) & (i[31] & ~i[30] | (i[31:29] == 3'b111)))
             | (((i[14:12] == 3'b000) | (i[14:12] == 3'b100)) & (i[31:26] == 6'b100111))
             | (((i[14:12] == 3'b000) | (i[14:12] == 3'b100) | (i[14:12] == 3'b011))
                & ((i[31:26] == 6'b100101) | (i[31:29] == 3'b101))));
endfunction
// THE QUICK OPERATIONS, smolrv64_core's F stage's in one cycle as the moves are: unmasked vadd,
// vsub, vrsub, vminu, vmin, vmaxu, vmax, vand, vor, vxor, the eight integer compares, and
// vrgather.vx and .vi, and the widening adds and subtracts (vwaddu, vwadd, vwsubu, vwsub, their .vv,
// .vx, .wv and .wx forms). The permutations (vop_cls 7 and 8 but vcompress) are the F stage's too, a
// uop a cycle, and so are the mask-logical operations, vcpop, vfirst, vzext, vsext and the FP moves; every other operation vop_cls names is smolrv64_vu's. A gather by a scalar index is two
// passes of LMUL uops (vop_at): the element into VH2, then VH2's into each register. A widening uop's
// place carries the destination's SEW (2 SEW, is_vqw).
function automatic is_vqw(input [31:0] i);
   is_vqw = (vop_cls(i) == 4'd4) & i[25] & ((i[14:12] == 3'b010) | (i[14:12] == 3'b110)) & (i[31:29] == 3'b110);
endfunction
function automatic is_vq(input [31:0] i);
   reg [5:0] f6;
   begin
      f6 = i[31:26];
      is_vq = ((vop_cls(i) != 4'd0) & i[25] & ((i[14:12] == 3'b000) | (i[14:12] == 3'b011) | (i[14:12] == 3'b100))
               & ((f6 == 6'b000000) | (f6 == 6'b000010) | (f6 == 6'b000011) | (f6[5:2] == 4'b0001)
                  | (f6 == 6'b001001) | (f6 == 6'b001010) | (f6 == 6'b001011) | (f6[5:3] == 3'b011)
                  | ((f6 == 6'b001100) & (i[14:12] != 3'b000))))
            | is_vqw(i);
   end
endfunction
// THE F2 LANE'S (smolrv64_core): a quick operation that reads no scalar register: .vv, .vi, .wv, and
// a .vx or .wx of x0 (its scalar zero), but a gather's passes (VH2)
function automatic is_f2(input [31:0] i);
   is_f2 = is_vq(i) & ((i[14:12] == 3'b000) | (i[14:12] == 3'b010) | (i[14:12] == 3'b011) | vx_zero(i))
         & (i[31:26] != 6'b001100);
endfunction
// it moves an x-register in first: the .vx forms (OPIVX, OPMVX) but x0's
function automatic vop_x(input [31:0] i);
   vop_x = (i[6:0] == 7'b1010111) & ((i[14:12] == 3'b100) | (i[14:12] == 3'b110)) & ~vx_zero(i);
endfunction
function automatic [UX_W:0] vop_n(input [31:0] i, input [VST_W-1:0] s);
   reg [3:0] c, l;
   reg [UX_W:0] n;
   begin
      c = vop_cls(i);  l = vop_l(s);
      case (c)
        4'd1, 4'd2:       n = {{(UX_W-3){1'b0}}, l};
        4'd9:             n = ({1'b0, s[9:8]} < ((i[17:16] == 2'b01) ? 3'd3 : (i[17:16] == 2'b10) ? 3'd2 : 3'd1)) ? 0
                            : {{(UX_W-3){1'b0}}, l};                       // SEW / f below 8 is illegal
        4'd3:             n = 1;
        4'd4:             n = (l == 4'd8) ? 0 : (s[7] ? 1 : {{(UX_W-3){1'b0}}, l} << 1);
        4'd5:             n = (l == 4'd8) ? 0 : {{(UX_W-3){1'b0}}, l} << 1;
        4'd6:             n = {{(UX_W-3){1'b0}}, l} + 1;
        4'd7:             n = {{(UX_W-3){1'b0}}, l} << (is_vq(i) ? 2'd1 : vop_ll(s));   // a scalar-index gather: two passes
        4'd8:             n = (s[9:8] == 2'd0) ? ((l == 4'd8) ? 0 : ({{(UX_W-3){1'b0}}, l} << vop_ll(s)) << 1)
                                               : ({{(UX_W-3){1'b0}}, l} << vop_ll(s));
        default:          n = 0;
      endcase
      // a widening or narrowing one at SEW 64 is illegal (2 * SEW past ELEN)
      if (((c == 4'd4) | (c == 4'd5) | ((c == 4'd6) & ((i[14:12] == 3'b000) | (i[31:28] == 4'b1100)))) & (s[9:8] == 2'd3)) n = 0;
      if (vop_f(i) & ~vop_fsew(i, s[9:8])) n = 0;
      vop_n = (s[13] | (n == 0)) ? 0 : n + {{UX_W{1'b0}}, vop_x(i)};
   end
endfunction
function automatic [25:0] vop_at(input [31:0] i, input [VST_W-1:0] s, input [UX_W-1:0] ux);
   reg [3:0] c;
   reg [UX_W-1:0] k;
   reg [2:0] r, q, ro, o1, o2, ll;
   reg       h, x, mi, r2, r3, g3;
   reg [1:0] rk;
   reg [2:0] k1;
   reg [3:0] l;
   begin
      c = vop_cls(i);  ll = {1'b0, vop_ll(s)};  l = vop_l(s);
      mi = vop_x(i) & (ux == {UX_W{1'b0}});
      k = ux - {{(UX_W-1){1'b0}}, vop_x(i)};
      h = 1'b0;  x = 1'b0;  q = 3'd0;  r = k[2:0];  g3 = 1'b0;
      rk = 2'd0;  ro = r;
      k1 = ((i[14:12] == 3'b000) | (i[14:12] == 3'b010) | (i[14:12] == 3'b001)) ? 3'd1 : vop_x(i) ? 3'd2
         : (i[14:12] == 3'b101) ? 3'd4 : 3'd0;
      o1 = r;  r2 = 1'b1;  o2 = r;  r3 = ~i[25] | (c == 4'd1 & (i[31:26] == 6'b010000 | i[31:26] == 6'b010010 | i[31:26] == 6'b010111))
                                   | (c == 4'd2 & ~i[25]);
      case (c)
        4'd2: begin ro = 3'd0; end                                            // a mask: vd itself
        4'd3: begin ro = 3'd0;  o1 = 3'd0;  o2 = 3'd0;
                    rk = (i[31:26] != 6'b010000) ? 2'd0 : (i[14:12] == 3'b001) ? 2'd3   // vfmv.f.s: f rd
                       : (i[14:12] == 3'b101) ? 2'd0 : 2'd1;                            // vfmv.s.f: vd; vcpop, vfirst: x rd
                    k1 = (i[14:12] == 3'b101) ? 3'd4 : (i[31:26] == 6'b010000 | i[31:26] == 6'b010100) ? 3'd0 : 3'd1;
                    r2 = (i[14:12] != 3'b101); end
        4'd4: begin o1 = r >> 1;                                               // a .w form's vs2 is wide
                    o2 = ((i[31:28] == 4'b1101) & (i[14:12] != 3'b000) & (i[14:12] != 3'b100) & (i[14:12] != 3'b011)) ? r : r >> 1;
                    if (i[31:26] == 6'b010010) k1 = 3'd0; end                         // vfwcvt: vs1 is the function
        4'd5: begin h = k[0];  r = k[3:1];  ro = k[3:1];  o1 = k[3:1];  o2 = k[2:0];          // vs2 + 2r + h
                    if (i[31:26] == 6'b010010) k1 = 3'd0; end                         // vfncvt: vs1 is the function
        4'd6: begin if (k == {1'b0, vop_l(s)} + {UX_W{1'b0}}) begin        // the last pass: VH2 into vd
                       x = 1'b1;  ro = 3'd0;  k1 = 3'd3;  r2 = 1'b0;  r3 = 1'b0;  r = 3'd0;
                    end else begin
                       rk = 2'd2;  k1 = (k == {UX_W{1'b0}}) ? 3'd1 : 3'd3;  o1 = 3'd0;
                    end end
        4'd7: begin r = k[2:0] >> ll;  q = k[2:0] & ((3'd1 << ll) - 3'd1);
                    if (ll == 3'd3) begin r = k[5:3];  q = k[2:0]; end
                    if (ll == 3'd2) begin r = k[3:2];  q = k[1:0]; end
                    if (ll == 3'd1) begin r = {2'd0, k[1]};  q = {2'd0, k[0]}; end
                    if (ll == 3'd0) begin r = 3'd0;  q = 3'd0; end
                    ro = r;  o1 = (i[31:26] == 6'b010111) ? 3'd0 : r;  o2 = q;      // vcompress's vs1: the mask
                    // a scalar-index gather: uop q of the first pass keeps VH2 (rs3) or takes its element
                    // from vs2's register q; uop r of the last pass writes register r from VH2 (rs1)
                    if (is_vq(i)) begin
                       if (k < {{(UX_W-4){1'b0}}, l}) begin
                          r = 3'd0;  q = k[2:0];  ro = 3'd0;  rk = 2'd2;  o2 = k[2:0];  g3 = 1'b1;
                       end else begin
                          r = k[2:0] - l[2:0];  q = 3'd0;  ro = r;  x = 1'b1;  k1 = 3'd3;  r2 = 1'b0;
                       end
                    end end
        4'd8: begin h = (s[9:8] == 2'd0) & k[0];
                    if (s[9:8] == 2'd0) begin k = k >> 1; end
                    r = (ll == 3'd0) ? 3'd0 : (ll == 3'd1) ? {2'd0, k[1]} : (ll == 3'd2) ? {1'b0, k[3:2]} : k[5:3];
                    q = (ll == 3'd0) ? 3'd0 : (ll == 3'd1) ? {2'd0, k[0]} : (ll == 3'd2) ? {1'b0, k[1:0]} : k[2:0];
                    ro = r;  o2 = q;
                    // the index register of element r * n: 2r + h at SEW 8, r at 16, r / 2 at 32, r / 4 at 64
                    o1 = (s[9:8] == 2'd0) ? {r[1:0], h} : (s[9:8] == 2'd1) ? r : (s[9:8] == 2'd2) ? r >> 1 : r >> 2; end
        4'd9: begin o2 = r >> ((i[17:16] == 2'b01) ? 3 : (i[17:16] == 2'b10) ? 2 : 1);  k1 = 3'd0; end   // vf8 / vf4 / vf2
        default: begin
                    // element-wise; vmerge's vs2, vid's and viota's sources
                    if ((i[31:26] == 6'b010100) & (i[14:12] == 3'b010)) begin
                       k1 = 3'd0;  o2 = 3'd0;  r2 = (i[19:15] == 5'b10000);       // viota reads vs2 (the mask), vid nothing
                    end
                    if ((i[31:27] == 5'b01001) & ((i[14:12] == 3'b010) | (i[14:12] == 3'b001))) k1 = 3'd0;   // unary: vs2 alone
                 end
      endcase
      vop_at = {g3, mi, rk, ro, k1, o1, r2, o2, r3, h, x, q, r};   // 1 1 2 3 3 3 1 3 1 1 1 3 3
   end
endfunction
