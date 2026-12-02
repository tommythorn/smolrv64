// smolrv64_velem.vh -- a vector register's elements, included inside smolrv64_core, smolrv64_vu,
// smolrv64_vmd and smolrv64_vfp. Element i at width w (1 << w bytes) of a 128-bit register is bits
// [i << (3 + w) +: 8 << w]; i is taken modulo the register's 16 >> w elements. Getting one is a select
// among the register's elements of that width, and putting one replaces the bytes whose element is i.

// v's low 1 << w bytes, sign- or zero-extended
function automatic [63:0] sx(input [63:0] v, input [1:0] w);
   sx = (w == 2'd0) ? {{56{v[7]}}, v[7:0]} : (w == 2'd1) ? {{48{v[15]}}, v[15:0]}
      : (w == 2'd2) ? {{32{v[31]}}, v[31:0]} : v;
endfunction
function automatic [63:0] zx(input [63:0] v, input [1:0] w);
   zx = (w == 2'd0) ? {56'd0, v[7:0]} : (w == 2'd1) ? {48'd0, v[15:0]} : (w == 2'd2) ? {32'd0, v[31:0]} : v;
endfunction
// the set bits of a 128-bit mask, a tree of sums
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
// element i, zero-extended
function automatic [63:0] eg(input [127:0] v, input [1:0] w, input [4:0] i);
   case (w)
     2'd0:    eg = {56'd0, v[i[3:0]*8 +: 8]};
     2'd1:    eg = {48'd0, v[i[2:0]*16 +: 16]};
     2'd2:    eg = {32'd0, v[i[1:0]*32 +: 32]};
     default: eg = i[0] ? v[127:64] : v[63:0];
   endcase
endfunction
// v with element i replaced by x's low 1 << w bytes
function automatic [127:0] ep(input [127:0] v, input [1:0] w, input [4:0] i, input [63:0] x);
   reg [127:0] r;
   integer     b;
   begin
      r = (w == 2'd0) ? {16{x[7:0]}} : (w == 2'd1) ? {8{x[15:0]}} : (w == 2'd2) ? {4{x[31:0]}} : {2{x}};
      for (b = 0; b < 16; b = b + 1)
         ep[b*8 +: 8] = ((b >> w) == (i & (5'd15 >> w))) ? r[b*8 +: 8] : v[b*8 +: 8];
   end
endfunction
