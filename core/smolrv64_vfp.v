`default_nettype none

// smolrv64_vfp -- the vector unit's floating point (docs/PLAN-2026-11-25-vector.md §10): a uop the F
// stage holds until it is done, like smolrv64_vmd. Its elements (at most four: binary32 or binary64,
// binary16 only as a conversion's narrow side, Zvfhmin) go through the FPU's fp_fma (an element a
// cycle, collected by tag) or fp_divsqrt (one at a time), shared with the scalar FP ops (smolrv64_core's
// u_fpu: the F stage holds this uop, so no scalar op issues meanwhile); the compares, min/max, sign injection,
// classification and the 7-bit estimates are computed here. A widening operation widens its narrow
// operands exactly first (their flags kept) and works at 2 * SEW; a reduction is element by element
// in order through VH2 (s1, or vs1's element 0 at register 0), as Simmerv does. Only an active
// element raises flags. start / clear / done as smolrv64_vmd's.
module smolrv64_vfp
  (input  wire         clk,
   input  wire         reset,
   input  wire         start,
   input  wire         clear,
   input  wire [31:0]  insn,
   input  wire [15:0]  pos,
   input  wire [127:0] va, vb, vm, vd,
   input  wire [63:0]  s1,
   input  wire [7:0]   vl,
   input  wire [6:0]   vstart_csr,
   input  wire [2:0]   frm,
   // the FPU (fp_unit's issue encoding): a request, held until taken (fq_rdy), and its results by tag
   output reg          fq_v,
   output reg  [3:0]   fq_op,
   output reg          fq_mod,
   output reg  [2:0]   fq_sf, fq_df, fq_rnd,
   output reg  [1:0]   fq_if,
   output reg  [191:0] fq_ops,
   output reg  [3:0]   fq_tag,             // {divider, element}
   input  wire         fq_rdy,
   input  wire         fr_v,               // a vector result (every one is this uop's: smolrv64_core)
   input  wire [3:0]   fr_tag,
   input  wire [63:0]  fr_data,
   input  wire [4:0]   fr_fl,
   output reg          done,
   output reg  [127:0] res,
   output reg  [63:0]  xr,
   output reg          xsel,
   output reg  [4:0]   flags);
`include "smolrv64_vdec.vh"
`include "smolrv64_velem.vh"
`include "smolrv64_fp_ops.vh"

   // a value of width w as the FP units take it: binary32 NaN-boxed, binary16 boxed likewise
   function automatic [63:0] bx(input [63:0] v, input [1:0] w);
      bx = (w == 2'd1) ? {48'hffff_ffff_ffff, v[15:0]} : (w == 2'd2) ? {32'hffff_ffff, v[31:0]} : v;
   endfunction
   // the exact widening of a binary16 (w = 1) or binary32 (w = 2) value: {NV, the wider value}
   function automatic [64:0] fwid(input [63:0] v, input [1:0] w);
      reg        s;
      reg [10:0] e;
      reg [51:0] m;
      reg [6:0]  lz;
      integer    b;
      begin
         if (w == 2'd2) begin
            s = v[31];  e = {3'd0, v[30:23]};  m = {v[22:0], 29'd0};
            if (e == 11'hff) fwid = (m != 52'd0) ? {~v[22], 64'h7ff8_0000_0000_0000} : {1'b0, s, 11'h7ff, 52'd0};
            else if (e == 11'd0) begin
               if (m == 52'd0) fwid = {1'b0, s, 63'd0};
               else begin
                  lz = 7'd0;
                  for (b = 51; b >= 29; b = b - 1) if ((lz == 7'd0) && m[b]) lz = 7'd52 - b[6:0];
                  fwid = {1'b0, s, 11'd1023 - 11'd126 - {4'd0, lz}, (m << lz)};
               end
            end else fwid = {1'b0, s, e + 11'd896, m};
         end else begin
            s = v[15];  e = {6'd0, v[14:10]};  m = {v[9:0], 42'd0};
            if (e == 11'h1f) fwid = (m != 52'd0) ? {~v[9], 32'd0, 32'h7fc0_0000} : {1'b0, 32'd0, s, 8'hff, 23'd0};
            else if (e == 11'd0) begin
               if (m == 52'd0) fwid = {1'b0, 32'd0, s, 31'd0};
               else begin
                  lz = 7'd0;
                  for (b = 51; b >= 42; b = b - 1) if ((lz == 7'd0) && m[b]) lz = 7'd52 - b[6:0];
                  fwid = {1'b0, 32'd0, s, 8'd127 - 8'd14 - {1'b0, lz}, m[50:28] << lz};
               end
            end else fwid = {1'b0, 32'd0, s, e[7:0] + 8'd112, m[51:29]};
         end
      end
   endfunction

   // ---- the 7-bit estimates (the specification's tables) ----
   function automatic [6:0] rsqrt7_t(input [6:0] i);
      case (i)
        7'd0: rsqrt7_t = 7'd52; 7'd1: rsqrt7_t = 7'd51; 7'd2: rsqrt7_t = 7'd50; 7'd3: rsqrt7_t = 7'd48; 7'd4: rsqrt7_t = 7'd47; 7'd5: rsqrt7_t = 7'd46; 7'd6: rsqrt7_t = 7'd44; 7'd7: rsqrt7_t = 7'd43;
        7'd8: rsqrt7_t = 7'd42; 7'd9: rsqrt7_t = 7'd41; 7'd10: rsqrt7_t = 7'd40; 7'd11: rsqrt7_t = 7'd39; 7'd12: rsqrt7_t = 7'd38; 7'd13: rsqrt7_t = 7'd36; 7'd14: rsqrt7_t = 7'd35; 7'd15: rsqrt7_t = 7'd34;
        7'd16: rsqrt7_t = 7'd33; 7'd17: rsqrt7_t = 7'd32; 7'd18: rsqrt7_t = 7'd31; 7'd19: rsqrt7_t = 7'd30; 7'd20: rsqrt7_t = 7'd30; 7'd21: rsqrt7_t = 7'd29; 7'd22: rsqrt7_t = 7'd28; 7'd23: rsqrt7_t = 7'd27;
        7'd24: rsqrt7_t = 7'd26; 7'd25: rsqrt7_t = 7'd25; 7'd26: rsqrt7_t = 7'd24; 7'd27: rsqrt7_t = 7'd23; 7'd28: rsqrt7_t = 7'd23; 7'd29: rsqrt7_t = 7'd22; 7'd30: rsqrt7_t = 7'd21; 7'd31: rsqrt7_t = 7'd20;
        7'd32: rsqrt7_t = 7'd19; 7'd33: rsqrt7_t = 7'd19; 7'd34: rsqrt7_t = 7'd18; 7'd35: rsqrt7_t = 7'd17; 7'd36: rsqrt7_t = 7'd16; 7'd37: rsqrt7_t = 7'd16; 7'd38: rsqrt7_t = 7'd15; 7'd39: rsqrt7_t = 7'd14;
        7'd40: rsqrt7_t = 7'd14; 7'd41: rsqrt7_t = 7'd13; 7'd42: rsqrt7_t = 7'd12; 7'd43: rsqrt7_t = 7'd12; 7'd44: rsqrt7_t = 7'd11; 7'd45: rsqrt7_t = 7'd10; 7'd46: rsqrt7_t = 7'd10; 7'd47: rsqrt7_t = 7'd9;
        7'd48: rsqrt7_t = 7'd9; 7'd49: rsqrt7_t = 7'd8; 7'd50: rsqrt7_t = 7'd7; 7'd51: rsqrt7_t = 7'd7; 7'd52: rsqrt7_t = 7'd6; 7'd53: rsqrt7_t = 7'd6; 7'd54: rsqrt7_t = 7'd5; 7'd55: rsqrt7_t = 7'd4;
        7'd56: rsqrt7_t = 7'd4; 7'd57: rsqrt7_t = 7'd3; 7'd58: rsqrt7_t = 7'd3; 7'd59: rsqrt7_t = 7'd2; 7'd60: rsqrt7_t = 7'd2; 7'd61: rsqrt7_t = 7'd1; 7'd62: rsqrt7_t = 7'd1; 7'd63: rsqrt7_t = 7'd0;
        7'd64: rsqrt7_t = 7'd127; 7'd65: rsqrt7_t = 7'd125; 7'd66: rsqrt7_t = 7'd123; 7'd67: rsqrt7_t = 7'd121; 7'd68: rsqrt7_t = 7'd119; 7'd69: rsqrt7_t = 7'd118; 7'd70: rsqrt7_t = 7'd116; 7'd71: rsqrt7_t = 7'd114;
        7'd72: rsqrt7_t = 7'd113; 7'd73: rsqrt7_t = 7'd111; 7'd74: rsqrt7_t = 7'd109; 7'd75: rsqrt7_t = 7'd108; 7'd76: rsqrt7_t = 7'd106; 7'd77: rsqrt7_t = 7'd105; 7'd78: rsqrt7_t = 7'd103; 7'd79: rsqrt7_t = 7'd102;
        7'd80: rsqrt7_t = 7'd100; 7'd81: rsqrt7_t = 7'd99; 7'd82: rsqrt7_t = 7'd97; 7'd83: rsqrt7_t = 7'd96; 7'd84: rsqrt7_t = 7'd95; 7'd85: rsqrt7_t = 7'd93; 7'd86: rsqrt7_t = 7'd92; 7'd87: rsqrt7_t = 7'd91;
        7'd88: rsqrt7_t = 7'd90; 7'd89: rsqrt7_t = 7'd88; 7'd90: rsqrt7_t = 7'd87; 7'd91: rsqrt7_t = 7'd86; 7'd92: rsqrt7_t = 7'd85; 7'd93: rsqrt7_t = 7'd84; 7'd94: rsqrt7_t = 7'd83; 7'd95: rsqrt7_t = 7'd82;
        7'd96: rsqrt7_t = 7'd80; 7'd97: rsqrt7_t = 7'd79; 7'd98: rsqrt7_t = 7'd78; 7'd99: rsqrt7_t = 7'd77; 7'd100: rsqrt7_t = 7'd76; 7'd101: rsqrt7_t = 7'd75; 7'd102: rsqrt7_t = 7'd74; 7'd103: rsqrt7_t = 7'd73;
        7'd104: rsqrt7_t = 7'd72; 7'd105: rsqrt7_t = 7'd71; 7'd106: rsqrt7_t = 7'd70; 7'd107: rsqrt7_t = 7'd70; 7'd108: rsqrt7_t = 7'd69; 7'd109: rsqrt7_t = 7'd68; 7'd110: rsqrt7_t = 7'd67; 7'd111: rsqrt7_t = 7'd66;
        7'd112: rsqrt7_t = 7'd65; 7'd113: rsqrt7_t = 7'd64; 7'd114: rsqrt7_t = 7'd63; 7'd115: rsqrt7_t = 7'd63; 7'd116: rsqrt7_t = 7'd62; 7'd117: rsqrt7_t = 7'd61; 7'd118: rsqrt7_t = 7'd60; 7'd119: rsqrt7_t = 7'd59;
        7'd120: rsqrt7_t = 7'd59; 7'd121: rsqrt7_t = 7'd58; 7'd122: rsqrt7_t = 7'd57; 7'd123: rsqrt7_t = 7'd56; 7'd124: rsqrt7_t = 7'd56; 7'd125: rsqrt7_t = 7'd55; 7'd126: rsqrt7_t = 7'd54; 7'd127: rsqrt7_t = 7'd53;
        default: rsqrt7_t = 7'd0;
      endcase
   endfunction
   function automatic [6:0] rec7_t(input [6:0] i);
      case (i)
        7'd0: rec7_t = 7'd127; 7'd1: rec7_t = 7'd125; 7'd2: rec7_t = 7'd123; 7'd3: rec7_t = 7'd121; 7'd4: rec7_t = 7'd119; 7'd5: rec7_t = 7'd117; 7'd6: rec7_t = 7'd116; 7'd7: rec7_t = 7'd114;
        7'd8: rec7_t = 7'd112; 7'd9: rec7_t = 7'd110; 7'd10: rec7_t = 7'd109; 7'd11: rec7_t = 7'd107; 7'd12: rec7_t = 7'd105; 7'd13: rec7_t = 7'd104; 7'd14: rec7_t = 7'd102; 7'd15: rec7_t = 7'd100;
        7'd16: rec7_t = 7'd99; 7'd17: rec7_t = 7'd97; 7'd18: rec7_t = 7'd96; 7'd19: rec7_t = 7'd94; 7'd20: rec7_t = 7'd93; 7'd21: rec7_t = 7'd91; 7'd22: rec7_t = 7'd90; 7'd23: rec7_t = 7'd88;
        7'd24: rec7_t = 7'd87; 7'd25: rec7_t = 7'd85; 7'd26: rec7_t = 7'd84; 7'd27: rec7_t = 7'd83; 7'd28: rec7_t = 7'd81; 7'd29: rec7_t = 7'd80; 7'd30: rec7_t = 7'd79; 7'd31: rec7_t = 7'd77;
        7'd32: rec7_t = 7'd76; 7'd33: rec7_t = 7'd75; 7'd34: rec7_t = 7'd74; 7'd35: rec7_t = 7'd72; 7'd36: rec7_t = 7'd71; 7'd37: rec7_t = 7'd70; 7'd38: rec7_t = 7'd69; 7'd39: rec7_t = 7'd68;
        7'd40: rec7_t = 7'd66; 7'd41: rec7_t = 7'd65; 7'd42: rec7_t = 7'd64; 7'd43: rec7_t = 7'd63; 7'd44: rec7_t = 7'd62; 7'd45: rec7_t = 7'd61; 7'd46: rec7_t = 7'd60; 7'd47: rec7_t = 7'd59;
        7'd48: rec7_t = 7'd58; 7'd49: rec7_t = 7'd57; 7'd50: rec7_t = 7'd56; 7'd51: rec7_t = 7'd55; 7'd52: rec7_t = 7'd54; 7'd53: rec7_t = 7'd53; 7'd54: rec7_t = 7'd52; 7'd55: rec7_t = 7'd51;
        7'd56: rec7_t = 7'd50; 7'd57: rec7_t = 7'd49; 7'd58: rec7_t = 7'd48; 7'd59: rec7_t = 7'd47; 7'd60: rec7_t = 7'd46; 7'd61: rec7_t = 7'd45; 7'd62: rec7_t = 7'd44; 7'd63: rec7_t = 7'd43;
        7'd64: rec7_t = 7'd42; 7'd65: rec7_t = 7'd41; 7'd66: rec7_t = 7'd40; 7'd67: rec7_t = 7'd40; 7'd68: rec7_t = 7'd39; 7'd69: rec7_t = 7'd38; 7'd70: rec7_t = 7'd37; 7'd71: rec7_t = 7'd36;
        7'd72: rec7_t = 7'd35; 7'd73: rec7_t = 7'd35; 7'd74: rec7_t = 7'd34; 7'd75: rec7_t = 7'd33; 7'd76: rec7_t = 7'd32; 7'd77: rec7_t = 7'd31; 7'd78: rec7_t = 7'd31; 7'd79: rec7_t = 7'd30;
        7'd80: rec7_t = 7'd29; 7'd81: rec7_t = 7'd28; 7'd82: rec7_t = 7'd28; 7'd83: rec7_t = 7'd27; 7'd84: rec7_t = 7'd26; 7'd85: rec7_t = 7'd25; 7'd86: rec7_t = 7'd25; 7'd87: rec7_t = 7'd24;
        7'd88: rec7_t = 7'd23; 7'd89: rec7_t = 7'd23; 7'd90: rec7_t = 7'd22; 7'd91: rec7_t = 7'd21; 7'd92: rec7_t = 7'd21; 7'd93: rec7_t = 7'd20; 7'd94: rec7_t = 7'd19; 7'd95: rec7_t = 7'd19;
        7'd96: rec7_t = 7'd18; 7'd97: rec7_t = 7'd17; 7'd98: rec7_t = 7'd17; 7'd99: rec7_t = 7'd16; 7'd100: rec7_t = 7'd15; 7'd101: rec7_t = 7'd15; 7'd102: rec7_t = 7'd14; 7'd103: rec7_t = 7'd14;
        7'd104: rec7_t = 7'd13; 7'd105: rec7_t = 7'd12; 7'd106: rec7_t = 7'd12; 7'd107: rec7_t = 7'd11; 7'd108: rec7_t = 7'd11; 7'd109: rec7_t = 7'd10; 7'd110: rec7_t = 7'd9; 7'd111: rec7_t = 7'd9;
        7'd112: rec7_t = 7'd8; 7'd113: rec7_t = 7'd8; 7'd114: rec7_t = 7'd7; 7'd115: rec7_t = 7'd7; 7'd116: rec7_t = 7'd6; 7'd117: rec7_t = 7'd5; 7'd118: rec7_t = 7'd5; 7'd119: rec7_t = 7'd4;
        7'd120: rec7_t = 7'd4; 7'd121: rec7_t = 7'd3; 7'd122: rec7_t = 7'd3; 7'd123: rec7_t = 7'd2; 7'd124: rec7_t = 7'd2; 7'd125: rec7_t = 7'd1; 7'd126: rec7_t = 7'd1; 7'd127: rec7_t = 7'd0;
        default: rec7_t = 7'd0;
      endcase
   endfunction
   // vfrsqrt7 / vfrec7 of a (binary32: w = 2, binary64: w = 3): {flags, result}
   function automatic [68:0] est7(input rec, input [63:0] a, input [1:0] w, input [2:0] rm);
      reg        s, nan, snan, sub0;
      reg [10:0] e, em;
      reg [51:0] m;
      reg [5:0]  ms;                 // the significand's bits
      integer    ee, oe, bias;
      reg [51:0] om;
      reg [6:0]  sh;
      integer    b;
      begin
         ms   = (w == 2'd3) ? 6'd52 : 6'd23;
         em   = (w == 2'd3) ? 11'h7ff : 11'h0ff;
         s    = (w == 2'd3) ? a[63] : a[31];
         e    = (w == 2'd3) ? a[62:52] : {3'd0, a[30:23]};
         m    = (w == 2'd3) ? a[51:0] : {29'd0, a[22:0]};
         bias = (w == 2'd3) ? 1023 : 127;
         nan  = (e == em) & (m != 52'd0);
         snan = nan & ~m[ms - 6'd1];
         est7 = 69'd0;
         if (nan) est7 = {snan, 4'd0, (w == 2'd3) ? 64'h7ff8_0000_0000_0000 : 64'h7fc0_0000};
         else if (~rec) begin
            if (s & ~((e == 11'd0) & (m == 52'd0))) est7 = {5'b10000, (w == 2'd3) ? 64'h7ff8_0000_0000_0000 : 64'h7fc0_0000};
            else if ((e == 11'd0) & (m == 52'd0)) est7 = {5'b01000, (w == 2'd3) ? {s, 11'h7ff, 52'd0} : {32'd0, s, 8'hff, 23'd0}};
            else if (e == em) est7 = 69'd0;                                       // +inf: +0
            else begin
               ee = e;
               if (e == 11'd0) begin                                              // normalize a subnormal
                  sh = 7'd0;
                  for (b = 0; b < 52; b = b + 1) if ((b < ms) && m[b]) sh = {1'b0, ms} - b[6:0];
                  ee = 1 - sh;
                  m  = (m << sh) & ((52'd1 << ms) - 52'd1);
               end
               om = {45'd0, rsqrt7_t({ee[0], m[ms - 6'd1 -: 6]})} << (ms - 6'd7);
               oe = (3 * bias - 1 - ee) / 2;
               est7 = {5'd0, (w == 2'd3) ? {1'b0, oe[10:0], om} : {32'd0, 1'b0, oe[7:0], om[22:0]}};
            end
         end else begin
            if (e == em) est7 = {5'd0, (w == 2'd3) ? {s, 63'd0} : {32'd0, s, 31'd0}};   // inf: 0
            else if ((e == 11'd0) & (m == 52'd0)) est7 = {5'b01000, (w == 2'd3) ? {s, 11'h7ff, 52'd0} : {32'd0, s, 8'hff, 23'd0}};
            else if ((e == 11'd0) & (m[ms - 6'd1 -: 2] == 2'b00)) begin             // the reciprocal overflows
               if ((rm == 3'd0) | (rm == 3'd4) | ((rm == 3'd3) & ~s) | ((rm == 3'd2) & s))
                  est7 = {5'b00101, (w == 2'd3) ? {s, 11'h7ff, 52'd0} : {32'd0, s, 8'hff, 23'd0}};
               else est7 = {5'b00101, (w == 2'd3) ? {s, 11'h7fe, {52{1'b1}}} : {32'd0, s, 8'hfe, {23{1'b1}}}};
            end else begin
               ee = e;
               if (e == 11'd0) begin
                  sh = m[ms - 6'd1] ? 7'd1 : 7'd2;
                  ee = 1 - sh;
                  m  = (m << sh) & ((52'd1 << ms) - 52'd1);
               end
               om = {45'd0, rec7_t(m[ms - 6'd1 -: 7])} << (ms - 6'd7);
               oe = 2 * bias - 1 - ee;
               if (oe <= 0) begin
                  om = (om >> 1) | (52'd1 << (ms - 6'd1));
                  if (oe == -1) om = om >> 1;
                  oe = 0;
               end
               est7 = {5'd0, (w == 2'd3) ? {s, oe[10:0], om} : {32'd0, s, oe[7:0], om[22:0]}};
            end
         end
      end
   endfunction

   // ---- the held uop ----
   reg [31:0]  i_q;
   reg [15:0]  p_q;
   reg [127:0] va_q, vb_q, vm_q, vd_q;
   reg [63:0]  s1_q;
   reg [7:0]   vl_q, vs_q;
   reg [2:0]   rm_q;
   reg         busy;
   initial begin busy = 1'b0;  done = 1'b0; end
   wire [5:0]  f6  = i_q[31:26];
   wire        fvv = (i_q[14:12] == 3'b001);
   wire        um  = i_q[25];
   wire [4:0]  v1  = i_q[19:15];
   wire [1:0]  sew = p_q[14:13];
   wire [2:0]  pr  = p_q[2:0];
   wire        ph  = p_q[9];
   wire        px  = p_q[8];
   // the class: a reduction, a mask destination, widening, narrowing, else single width
   wire        c_red  = fvv & ((f6[5:3] == 3'b000) & f6[0] | (f6 == 6'b110001) | (f6 == 6'b110011));
   wire        c_wred = c_red & f6[4];
   wire        c_cmp  = (f6[5:3] == 3'b011);
   wire        c_cvt  = fvv & (f6 == 6'b010010);
   wire        c_wide = ((f6[5:4] == 2'b11) & ~c_red) | (c_cvt & (v1[4:3] == 2'b01));
   wire        c_nar  = c_cvt & v1[4];
   wire        c_wv   = (f6 == 6'b110100) | (f6 == 6'b110110);   // .w: vs2 is wide
   wire [1:0]  wsrc = (c_nar | c_wv) ? sew + 2'd1 : sew;          // vs2's element width
   wire [1:0]  wdst = (c_wide & ~c_wred) ? sew + 2'd1 : sew;
   wire [1:0]  wop  = c_wide | c_wred ? sew + 2'd1 : sew;         // the operation's
   wire [2:0]  ne   = (c_wide | c_nar) ? (3'd4 >> (sew - 2'd1)) : (3'd4 >> (sew - 2'd2));
   wire [7:0]  base = {5'd0, pr} << (3'd4 - {1'b0, sew});
   // element j's index in the group, its operands
   function automatic [7:0] gidx(input [2:0] j);
      gidx = c_wide ? (base >> 1) + {5'd0, j} : c_nar ? base + ({4'd0, ph, 3'd0} >> sew) + {5'd0, j} : base + {5'd0, j};
   endfunction

   // ---- the element sequence ----
   reg [2:0]   ie;                      // the next element to issue
   reg [63:0]  rv [0:3];                // the elements' results
   reg [3:0]   rdy;
   reg [4:0]   fl;
   reg [63:0]  acc;                     // a reduction's running value
   reg         accv;                    // ...ready for the next element
   reg         fin;                     // every element has its result
   reg         dvw;                     // the divider holds an element

   // THE OPERAND STAGE: element ie's operands, at the operation's width (a widening one's widened
   // exactly), registered for the issue stage, which takes element iq's
   wire [7:0]  gi  = gidx(ie);
   wire        act = (gi >= vs_q) & (gi < vl_q) & (um | vm_q[gi[6:0]]);
   reg  [63:0] xa, xb, xd;              // vs2's, vs1's (or the scalar), vd's
   reg  [4:0]  xfl;                     // the widening's flags
   reg  [64:0] tw;
   always @* begin
      xa  = eg(vb_q, wsrc, c_wide & ~c_wv & ~c_cvt ? ({2'd0, pr[0], 2'd0} >> (sew - 2'd1)) + {2'd0, ie}
                         : c_cvt & c_wide ? ({2'd0, pr[0], 2'd0} >> (sew - 2'd1)) + {2'd0, ie} : {2'd0, ie});
      xb  = fvv ? eg(va_q, sew, c_wide ? ({2'd0, pr[0], 2'd0} >> (sew - 2'd1)) + {2'd0, ie} : {2'd0, ie})
                : ((sew == 2'd2) & (s1_q[63:32] != 32'hffff_ffff) ? 64'h7fc0_0000 : zx(s1_q, sew));   // an unboxed scalar: the canonical NaN
      xd  = eg(vd_q, wdst, c_nar ? ({2'd0, ph, 2'd0} >> (sew - 2'd1)) + {2'd0, ie} : {2'd0, ie});
      xfl = 5'd0;  tw = 65'd0;
      if (c_wred) begin tw = fwid(xa, sew);  xa = tw[63:0];  xfl[4] = tw[64]; end       // widen exactly first
      else if (c_wide & ~c_cvt) begin
         if (~c_wv) begin tw = fwid(xa, sew);  xa = tw[63:0];  xfl[4] = xfl[4] | tw[64]; end
         tw = fwid(xb, sew);  xb = tw[63:0];  xfl[4] = xfl[4] | tw[64];
      end
   end
   reg         ev, act_q;               // the issue stage holds element iq
   reg  [2:0]  iq;
   reg  [63:0] ea_q, eb_q, ed_q;
   reg  [4:0]  wfl_q;
   initial ev = 1'b0;
   // ...its operation
   reg  [63:0] ea, eb_, ed;
   reg  [4:0]  wfl;
   reg  [3:0]  fop;
   reg  [1:0]  fsf, fdf;
   reg         fil, fiu, frtz, frod, uf, ud, sc;   // fp_fma / fp_divsqrt / combinational
   reg  [63:0] fa, fb, fc, cr;
   reg  [4:0]  cf;
   reg  [1:0]  cmpr;
   reg  [64:0] mm;
   always @* begin
      ea = ea_q;  eb_ = eb_q;  ed = ed_q;  wfl = wfl_q;
      fop = 4'd4;  fsf = (wop == 2'd3) ? 2'd1 : (wop == 2'd2) ? 2'd0 : 2'd2;  fdf = fsf;  fil = 1'b0;  fiu = 1'b0;
      frtz = 1'b0;  frod = 1'b0;  uf = 1'b0;  ud = 1'b0;  sc = 1'b0;
      fa = bx(ea, wop);  fb = bx(eb_, wop);  fc = bx(eb_, wop);  cr = 64'd0;  cf = 5'd0;  cmpr = 2'd0;  mm = 65'd0;
      if (c_red) begin
         // acc op element: a sum through fp_fma, min/max here
         if (~f6[2] | c_wred) begin uf = 1'b1;  fop = 4'd4;  fa = bx(acc, wop);  fc = bx(ea, wop); end
         else begin
            sc = 1'b1;                                                     // min(acc, e), max(acc, e)
            if (wop == 2'd3) begin cmpr = fcmp_d({2'b00, f6[1]}, acc, ea);  mm = fminmax_d(f6[1], 1'b0, acc, ea, cmpr[0]); end
            else begin cmpr = fcmp_s({2'b00, f6[1]}, acc[31:0], ea[31:0]);  mm = fminmax_s(f6[1], 1'b0, acc[31:0], ea[31:0], cmpr[0]); end
            cr = mm[63:0];  cf = {mm[64], 4'd0};
         end
      end else if (c_cvt) begin
         uf = 1'b1;
         case (v1[2:0])
           3'b000, 3'b110: begin fop = 4'd9;  fiu = 1'b1;  frtz = v1[2]; end          // F2I unsigned
           3'b001, 3'b111: begin fop = 4'd9;  frtz = v1[2]; end                       // F2I signed
           3'b010: begin fop = 4'd8;  fiu = 1'b1; end                                 // I2F unsigned
           3'b011: begin fop = 4'd8; end                                              // I2F signed
           default: begin fop = 4'd7;  frod = (v1 == 5'b10101);  frtz = frod; end      // F2F (rod: RTZ, then the sticky)
         endcase
         if (v1[4:3] == 2'b00) begin                                                  // same width
            fsf = (sew == 2'd3) ? 2'd1 : 2'd0;  fdf = fsf;  fil = (sew == 2'd3);
            fa  = (fop == 4'd8) ? (fiu ? zx(ea, sew) : sx(ea, sew)) : bx(ea, sew);
         end else if (v1[3]) begin                                                    // widening: SEW to 2 * SEW
            fsf = (sew == 2'd2) ? 2'd0 : 2'd2;  fdf = (sew == 2'd2) ? 2'd1 : 2'd0;
            if (fop == 4'd8) begin fsf = fdf;  fil = 1'b1;  fa = fiu ? zx(ea, sew) : sx(ea, sew); end   // an integer of SEW
            else begin fa = bx(ea, sew);  fil = (sew == 2'd2); end                    // F2I to 2 * SEW, F2F
         end else begin                                                               // narrowing: 2 * SEW to SEW
            fsf = (sew == 2'd2) ? 2'd1 : 2'd0;  fdf = (sew == 2'd2) ? 2'd0 : 2'd2;
            if (fop == 4'd8) begin fsf = fdf;  fil = 1'b1;  fa = fiu ? ea : sx(ea, sew + 2'd1); end   // an integer of 2 * SEW
            else begin fa = bx(ea, sew + 2'd1);  fil = 1'b0;  fsf = (sew == 2'd2) ? 2'd1 : 2'd0; end  // F2I to 32 bits (16: below)
         end
         if (fop == 4'd9) begin fdf = fsf; end
      end else if (fvv & (f6 == 6'b010011)) begin                                     // VFUNARY1
         if (v1 == 5'b00000) begin ud = 1'b1; end                                     // vfsqrt
         else if (v1 == 5'b10000) begin sc = 1'b1;  cr = (wop == 2'd3) ? fclass_d(ea) : fclass_s(bx(ea, 2'd2)); end
         else begin sc = 1'b1;  {cf, cr} = est7(v1[0], ea, wop, rm_q); end
      end else begin
         case (f6)
           6'b000000: begin uf = 1'b1;  fop = 4'd4;  fa = bx(ea, wop);  fc = bx(eb_, wop); end            // vfadd, vfwadd
           6'b000010: begin uf = 1'b1;  fop = 4'd5;  fa = bx(ea, wop);  fc = bx(eb_, wop); end            // vfsub
           6'b110000, 6'b110100: begin uf = 1'b1;  fop = 4'd4;  fa = bx(ea, wop);  fc = bx(eb_, wop); end
           6'b110010, 6'b110110: begin uf = 1'b1;  fop = 4'd5;  fa = bx(ea, wop);  fc = bx(eb_, wop); end
           6'b100111: begin uf = 1'b1;  fop = 4'd5;  fa = bx(eb_, wop);  fc = bx(ea, wop); end            // vfrsub
           6'b100100, 6'b111000: begin uf = 1'b1;  fop = 4'd6;  fa = bx(ea, wop);  fb = bx(eb_, wop); end  // vfmul, vfwmul
           6'b100000: begin ud = 1'b1;  fa = bx(ea, wop);  fb = bx(eb_, wop); end                         // vfdiv
           6'b100001: begin ud = 1'b1;  fa = bx(eb_, wop);  fb = bx(ea, wop); end                         // vfrdiv
           6'b000100, 6'b000110: begin
              sc = 1'b1;
              if (wop == 2'd3) begin cmpr = fcmp_d({2'b00, f6[1]}, ea, eb_);  mm = fminmax_d(f6[1], 1'b0, ea, eb_, cmpr[0]); end
              else begin cmpr = fcmp_s({2'b00, f6[1]}, ea[31:0], eb_[31:0]);  mm = fminmax_s(f6[1], 1'b0, ea[31:0], eb_[31:0], cmpr[0]); end
              cr = mm[63:0];  cf = {mm[64], 4'd0};
           end
           6'b001000: begin sc = 1'b1;  cr = (wop == 2'd3) ? {eb_[63], ea[62:0]} : {32'd0, eb_[31], ea[30:0]}; end
           6'b001001: begin sc = 1'b1;  cr = (wop == 2'd3) ? {~eb_[63], ea[62:0]} : {32'd0, ~eb_[31], ea[30:0]}; end
           6'b001010: begin sc = 1'b1;  cr = (wop == 2'd3) ? {eb_[63] ^ ea[63], ea[62:0]} : {32'd0, eb_[31] ^ ea[31], ea[30:0]}; end
           6'b011000, 6'b011001, 6'b011011, 6'b011100, 6'b011101, 6'b011111: begin
              // vmfeq (FEQ), vmfle (FLE), vmflt (FLT), vmfne (not FEQ), vmfgt (FLT, swapped), vmfge (FLE, swapped)
              sc = 1'b1;
              case (f6[2:0])
                3'b000, 3'b100: cmpr = (wop == 2'd3) ? fcmp_d(3'b010, ea, eb_) : fcmp_s(3'b010, ea[31:0], eb_[31:0]);
                3'b001:         cmpr = (wop == 2'd3) ? fcmp_d(3'b000, ea, eb_) : fcmp_s(3'b000, ea[31:0], eb_[31:0]);
                3'b011:         cmpr = (wop == 2'd3) ? fcmp_d(3'b001, ea, eb_) : fcmp_s(3'b001, ea[31:0], eb_[31:0]);
                3'b101:         cmpr = (wop == 2'd3) ? fcmp_d(3'b001, eb_, ea) : fcmp_s(3'b001, eb_[31:0], ea[31:0]);
                default:        cmpr = (wop == 2'd3) ? fcmp_d(3'b000, eb_, ea) : fcmp_s(3'b000, eb_[31:0], ea[31:0]);
              endcase
              cr = {63'd0, cmpr[0] ^ (f6[2:0] == 3'b100)};  cf = {cmpr[1], 4'd0};
           end
           default: begin                                                                                 // the FMAs
              uf = 1'b1;  fop = 4'd0;
              case (f6)
                6'b101000: begin fa = eb_;          fb = ed;  fc = ea; end
                6'b101001: begin fa = ng(eb_, wop);  fb = ed;  fc = ng(ea, wop); end
                6'b101010: begin fa = eb_;          fb = ed;  fc = ng(ea, wop); end
                6'b101011: begin fa = ng(eb_, wop);  fb = ed;  fc = ea; end
                6'b101100: begin fa = eb_;          fb = ea;  fc = ed; end
                6'b101101: begin fa = ng(eb_, wop);  fb = ea;  fc = ng(ed, wop); end
                6'b101110: begin fa = eb_;          fb = ea;  fc = ng(ed, wop); end
                6'b101111: begin fa = ng(eb_, wop);  fb = ea;  fc = ed; end
                6'b111100: begin fa = ea;  fb = eb_;          fc = ed; end                         // vfwmacc
                6'b111101: begin fa = ea;  fb = ng(eb_, wop);  fc = ng(ed, wop); end
                6'b111110: begin fa = ea;  fb = eb_;          fc = ng(ed, wop); end
                default:   begin fa = ea;  fb = ng(eb_, wop);  fc = ed; end                         // vfwnmsac
              endcase
              fa = bx(fa, wop);  fb = bx(fb, wop);  fc = bx(fc, wop);
           end
         endcase
      end
   end
   // the negation of a value at width w (its sign bit flipped, a NaN's too)
   function automatic [63:0] ng(input [63:0] v, input [1:0] w);
      ng = (w == 2'd3) ? {~v[63], v[62:0]} : (w == 2'd2) ? {v[63:32], ~v[31], v[30:0]} : {v[63:16], ~v[15], v[14:0]};
   endfunction

   // ---- the units: an element's request is registered as it issues and held until the FPU takes
   // it; fp_fma takes one a cycle, fp_divsqrt one at a time (dvw: the only one in flight) ----
   wire        q_free = ~fq_v | fq_rdy;
   wire        fma_iv = busy & ~fin & ev & uf & act_q & (~c_red | accv) & ~dvw & ~(c_red & px) & q_free;
   wire        ds_iv  = busy & ~fin & ev & ud & act_q & ~dvw & q_free;
   wire        i_go   = ev & (~act_q | sc | fma_iv | ds_iv);     // the issue stage's element leaves it
   initial fq_v = 1'b0;
   always @(posedge clk) begin
      if (clear | reset) fq_v <= 1'b0;
      else if (fma_iv | ds_iv) fq_v <= 1'b1;
      else if (fq_rdy) fq_v <= 1'b0;
      if (fma_iv | ds_iv) begin
         // fp_unit's ops: FMADD 0, ADD 2 (op1 + op2; its modifier subtracts), MUL 3, DIV 4, SQRT 5,
         // F2F 10, F2I 11, I2F 12 (a conversion's modifier: unsigned)
         fq_op  <= ud ? (((v1 == 5'b00000) & (f6 == 6'b010011)) ? 4'd5 : 4'd4)
                 : (fop == 4'd0) ? 4'd0 : ((fop == 4'd4) | (fop == 4'd5)) ? 4'd2 : (fop == 4'd6) ? 4'd3
                 : (fop == 4'd7) ? 4'd10 : (fop == 4'd8) ? 4'd12 : 4'd11;
         fq_mod <= ~ud & ((fop == 4'd5) | (((fop == 4'd8) | (fop == 4'd9)) & fiu));
         fq_sf  <= {1'b0, fsf};  fq_df <= {1'b0, fdf};  fq_if <= fil ? 2'd3 : 2'd2;  fq_rnd <= frtz ? 3'd1 : rm_q;
         fq_ops <= (~ud & ((fop == 4'd4) | (fop == 4'd5))) ? {fc, fa, 64'd0} : {fc, fb, fa};
         fq_tag <= {ud, 1'b0, iq[1:0]};
      end
   end
   wire        fma_ov = fr_v & busy & ~fr_tag[3];
   wire        ds_ov  = fr_v & busy & fr_tag[3];
   wire [63:0] fma_r  = fr_data, ds_r = fr_data;
   wire [4:0]  fma_f  = fr_fl,   ds_f = fr_fl;
   wire [1:0]  fma_t  = fr_tag[1:0], ds_t = fr_tag[1:0];

   // an F2I to a 16-bit integer saturates the 32-bit one, invalid alone
   function automatic [68:0] narrow16(input [63:0] r, input [4:0] f, input u);
      reg [31:0] v;
      begin
         v = r[31:0];
         if (u) narrow16 = (v > 32'hffff) ? {5'b10000, 64'hffff} : {f, 48'd0, v[15:0]};
         else narrow16 = ($signed(v) > 32'sd32767) ? {5'b10000, 64'h7fff} : ($signed(v) < -32'sd32768) ? {5'b10000, 64'h8000}
                       : {f, 48'd0, v[15:0]};
      end
   endfunction
   wire        n16 = c_cvt & (fop_q == 4'd9) & c_nar & (sew == 2'd1);
   reg  [3:0]  fop_q;
   reg         iu_q, rod_q;
   reg  [68:0] n16r;
   reg  [63:0] fma_rr;
   reg  [4:0]  fma_rf, fl_n;
   integer     k;
   // the control: clear first (a kill or a redirect drops the uop)
   always @(posedge clk) begin
      if (clear | reset) begin busy <= 1'b0;  done <= 1'b0; end
      else if (start) begin
         busy <= 1'b1;  done <= 1'b0;  ie <= 3'd0;  rdy <= 4'd0;  fl <= 5'd0;  fin <= 1'b0;  dvw <= 1'b0;  ev <= 1'b0;
         accv <= 1'b1;
         if (pos[8]) fin <= 1'b1;                            // a reduction's last pass: no element
      end else if (busy & ~fin) begin
         fl_n = fl;
         // issue element iq: through a unit, here, or skipped (inactive or past the register)
         if (ev) begin
            if (~act_q) rdy[iq[1:0]] <= 1'b1;
            else if (sc) begin rdy[iq[1:0]] <= 1'b1;  fl_n = fl_n | cf | wfl; end
            else if (fma_iv) begin
               fl_n = fl_n | wfl;
               if (c_red) accv <= 1'b0;
            end else if (ds_iv) dvw <= 1'b1;
         end
         // the operand stage refills it
         if ((ie < ne) & (~ev | i_go)) begin ev <= 1'b1;  ie <= ie + 3'd1; end
         else if (i_go) ev <= 1'b0;
         // results come back
         if (fma_ov) begin
            fl_n = fl_n | fma_rf;  rdy[fma_t[1:0]] <= 1'b1;
            if (c_red) accv <= 1'b1;
         end
         if (ds_ov) begin rdy[ds_t[1:0]] <= 1'b1;  fl_n = fl_n | ds_f;  dvw <= 1'b0; end
         fl <= fl_n;
         if ((ie >= ne) & ~ev & (&(rdy | ~((4'd1 << ne) - 4'd1))) & ~fma_ov & ~ds_ov) fin <= 1'b1;
      end else if (busy & fin) begin
         busy <= 1'b0;  done <= 1'b1;
      end
   end
   // an fp_fma result: round to odd's sticky into the LSB, an F2I to 16 bits saturated
   always @* begin
      fma_rr = fma_r;  fma_rf = fma_f;  n16r = 69'd0;
      if (rod_q & fma_rf[0]) fma_rr = fma_rr | 64'd1;
      if (n16) begin n16r = narrow16(fma_rr, fma_rf, iu_q);  fma_rr = n16r[63:0];  fma_rf = n16r[68:64]; end
   end
   // the data, whatever the control does (a kill gates no enable here)
   always @(posedge clk) begin
      if (start) begin
         i_q <= insn;  p_q <= pos;  va_q <= va;  vb_q <= vb;  vm_q <= vm;  vd_q <= vd;  s1_q <= s1;  vl_q <= vl;
         vs_q <= pos[15] ? 8'd0 : {1'b0, vstart_csr};  rm_q <= frm;
         // a reduction's running value: vs1's element 0 at register 0, else VH2's (s1)
         acc  <= (pos[2:0] == 3'd0) ? eg(va, ((insn[31:28] == 4'b1100) ? pos[14:13] + 2'd1 : pos[14:13]), 5'd0) : s1;
      end else if (busy & ~fin) begin
         if (ev) begin
            if (~act_q) rv[iq[1:0]] <= 64'd0;
            else if (sc) begin rv[iq[1:0]] <= cr;  if (c_red) acc <= cr; end
            else if (fma_iv) begin fop_q <= fop;  iu_q <= fiu;  rod_q <= frod; end
         end
         if ((ie < ne) & (~ev | i_go)) begin
            iq <= ie;  act_q <= act;  ea_q <= xa;  eb_q <= xb;  ed_q <= xd;  wfl_q <= xfl;
         end
         if (fma_ov) begin rv[fma_t[1:0]] <= fma_rr;  if (c_red) acc <= fma_rr; end
         if (ds_ov) rv[ds_t[1:0]] <= ds_r;
      end
   end

   // ---- the result, registered as the uop finishes ----
   reg [127:0] r_e;
   reg [63:0]  xr_n;
   reg         xs_n;
   reg [7:0]   g;
   always @* begin
      r_e = vd_q;  g = 8'd0;  xr_n = 64'd0;  xs_n = 1'b0;
      if (c_red & px) begin
         if ((vl_q != 8'd0) & (vs_q == 8'd0)) r_e = ep(vd_q, c_wred ? sew + 2'd1 : sew, 5'd0, s1_q);
      end else if (c_red) begin
         xr_n = (c_wred ? sew + 2'd1 : sew) == 2'd2 ? {32'hffff_ffff, acc[31:0]} : acc;  xs_n = 1'b1;
      end else
         for (k = 0; k < 4; k = k + 1) if (k < ne) begin
            g = gidx(k[2:0]);
            if ((g >= vs_q) & (g < vl_q) & (um | vm_q[g[6:0]])) begin
               if (c_cmp) r_e[g[6:0]] = rv[k][0];
               else r_e = ep(r_e, wdst, c_nar ? ({2'd0, ph, 2'd0} >> (sew - 2'd1)) + k[4:0] : k[4:0], rv[k]);
            end
         end
   end
   always @(posedge clk) if (busy & fin) begin res <= r_e;  xr <= xr_n;  xsel <= xs_n;  flags <= fl; end
endmodule

`default_nettype wire
