`default_nettype none
`include "smolrv64_irec.vh"
`include "alu_ops.vh"

// One slot decoded into an instruction's record (smolrv64_irec.vh). A fetch-fault pseudo-op decodes
// to a serialising op that carries the fault and nothing else. The branch compares are
// payload-static (pc, imm and the prediction are known here), so they are computed once, at
// decode, and ride as two bits.
//
// Twice: before the decoupling queue, a slot of the bundle register decodes into what the queue
// holds (qrec: the expanded instruction, its RVC flag and what needs the fetch state -- fetch's choice
// and target, mstatus.FS); at the queue head (QHEAD), a queued record decodes into the whole record
// dispatch takes (rec), the fetch-state fields taken from the queue. The rest is decoded from the same
// expanded bits by the same logic, so the head's decoders expand nothing.
//
// A cracked instruction's uop is decoded from the instruction, its index (ux) and the decode state
// the predecode gave it (vst, smolrv64_vdec.vh), so the head rebuilds a uop as it rebuilds any
// record; the record carries the state after it. A vset that writes vl is two uops: the VL uop (its
// internal word: the F stage writes min(AVL, VLMAX) into the VL file's entry its rd names) and then
// the rd uop, a plain ALU op that writes rd = vl the same way and retires the instruction. A move
// (smolrv64_vdec.vh) is a uop a register it writes, each its instruction's word with its place in
// the immediate, after the move-in of an x-register scalar into VH0. A whole-register load or store
// is four uops a register, position {register, chunk, second}: a load's FLD of the chunk into VH0
// (the instruction's word, the record an FLD's) and its pack, a store's extract into VH0 and its FSD.
module smolrv64_dslot
  #(parameter PCW  = 64,
    parameter SEQW = 8,
    parameter PDW  = 32,
    parameter integer DCR_HIT  = 2,
    parameter integer DCR_BACK = 1,
    parameter integer QHEAD    = 0)   // 1: at the queue head, inst is the queued expanded instruction
   (input  wire [PDW-1:0]     pdet,       // the bundle's predict details
    input  wire [PCW-1:0]     pc,
    input  wire [31:0]        inst,
    input  wire [SEQW-1:0]    seq_in,
    input  wire [1:0]         pk,         // fetch's next-PC choice: fall through, target, hold
    input  wire [PCW-1:0]     tgt,        // ...the predicted target
    input  wire               fault_op,   // the fetch-fault pseudo-op
    input  wire [3:0]         cause,
    input  wire               fault_hi,   // the fault is the straddler's high halfword's (its VA is pc+2)
    input  wire               fs_off,     // mstatus.FS is Off: an FP op decodes illegal
    input  wire               vs_off,     // mstatus.VS is Off: a vector instruction decodes illegal
    input  wire [`SMOLRV64_UX_W-1:0] ux,       // the uop's position in its instruction
    input  wire               ul,         // ...and it is the last
    input  wire [`SMOLRV64_VST_W-1:0] vst,       // the vector decode state before the instruction
    input  wire               q_rvc,      // a queued record (QHEAD): its RVC flag and the four below
    input  wire [PCW-1:0]     q_pnpc,
    input  wire               q_illegal, q_mis_taken, q_mis_nt,
    input  wire [15:0]        q_gc,
    output wire [`QR_RECW-1:0] qrec,
    output wire [`IR_RECW-1:0] rec,
    output wire               imm_wide);  // the immediate is not its low 32 bits sign-extended (smolrv64_frontend asserts)
`include "smolrv64_pc.vh"
`include "smolrv64_vdec.vh"

   wire        d_rvc, s_rd_v, s_rs1_v, s_rs2_v, s_rs3_v, s_legal, s_has_imm;
   wire [31:0] s_exp;
   wire [`AREG_W-1:0] s_rd, s_rs1, s_rs2, s_rs3;
   wire [5:0]  s_alu_op;
   wire [63:0] s_imm;
   wire        s_alu_w, s_alu_uw, s_op2_imm, s_res_link;
   wire [1:0]  s_op1_sel, s_mem_size;
   wire        s_is_mem, s_is_store, s_mem_signed, s_is_branch, s_is_jump;
   wire [2:0]  s_br_func, s_csr_func;
   wire        s_is_mul, s_is_csr, s_is_serialize, s_is_amo, s_is_fencei;
   wire [4:0]  s_amo_func;
   wire        s_is_cbo, s_cbo_zero, s_cbo_keep, s_illegal;
   wire q_v = (QHEAD != 0);
   decode_slot #(.SEQW(SEQW), .EXPANDED(QHEAD)) u_dec
     (.inst(inst), .in_valid(1'b1), .seq_in(seq_in),
      .valid(), .seq(), .is_rvc(d_rvc), .expanded(s_exp),
      .rd(s_rd), .rd_v(s_rd_v), .rs1(s_rs1), .rs1_v(s_rs1_v),
      .rs2(s_rs2), .rs2_v(s_rs2_v), .rs3(s_rs3), .rs3_v(s_rs3_v),
      .imm(s_imm), .has_imm(s_has_imm), .legal(s_legal),
      .alu_op(s_alu_op), .alu_w(s_alu_w), .alu_uw(s_alu_uw), .op1_sel(s_op1_sel),
      .op2_imm(s_op2_imm), .res_link(s_res_link), .is_mem(s_is_mem),
      .is_store(s_is_store), .mem_size(s_mem_size), .mem_signed(s_mem_signed),
      .is_branch(s_is_branch), .br_func(s_br_func), .is_jump(s_is_jump),
      .is_mul(s_is_mul), .is_csr(s_is_csr), .csr_func(s_csr_func),
      .is_serialize(s_is_serialize), .is_amo(s_is_amo), .amo_func(s_amo_func),
      .is_fencei(s_is_fencei), .is_cbo(s_is_cbo), .cbo_zero(s_cbo_zero),
      .cbo_keep(s_cbo_keep), .illegal(s_illegal));

   // JALR is told from JAL here: its target is rs1+imm, not pc+imm.
   wire           s_is_jalr  = (s_exp[6:2] == 5'b11001);
   wire [PCW-1:0] s_taken_pc = pc + s_imm[PCW-1:0];   // pc-relative: exact at PCW (smolrv64_pc.vh)
   wire           s_rvc      = q_v ? q_rvc : d_rvc;
   wire [PCW-1:0] s_ft_pc    = pc + (s_rvc ? PC2 : PC4);
   // fetch's pred_npc, rebuilt from the queued choice and the length decoded here
   wire [PCW-1:0] pnpc       = (pk == 2'd2) ? pc : (pk == 2'd1) ? tgt : s_ft_pc;

   // the record's fields, fault-masked
   wire [PDW-1:0]  m_pdet = pdet;
   wire [PCW-1:0]  m_pc = pc;
   wire            m_fault_hi = fault_hi;
   // the vector instructions, the vset uops, and vsetvl (a serialising SYSQ op with rs1 and rs2)
   wire            m_is_vec = ~fault_op & is_vecins(s_exp);
   wire            v_set = ~fault_op & is_vset(s_exp) & ~is_vsetvl(s_exp);
   wire            v_vl  = v_set & vset_alloc(s_exp) & (ux == {UX_W{1'b0}});   // the VL uop
   wire            v_rdvl = ~fault_op & is_rdvl(s_exp);                 // csrr rd, vl: the vector unit's, rd = vl
   wire            v_rd  = v_set & ul;                                  // the rd uop
   wire            v_svl = ~fault_op & is_vsetvl(s_exp);
   wire [8:0]      v_vt  = vset_vtype(s_exp);
   wire [7:0]      v_max = vlmax_of(v_vt[7:0]);
   wire            v_reg = is_vsetx(s_exp) & (s_exp[19:15] != 5'd0) & ~v_vt[8];   // vl = min(rs1, VLMAX)
   wire [7:0]      v_imm = v_vt[8] ? 8'd0 : is_vseti(s_exp) ? (({3'd0, s_exp[19:15]} < v_max) ? {3'd0, s_exp[19:15]} : v_max)
                         : v_max;
   // a move: its uop 0 moves an x-register scalar in (v_mi), the others are the vector unit's (v_mu),
   // each writing register r of the destination group
   wire            v_mv  = ~fault_op & is_vmv(s_exp);
   wire            v_mi  = v_mv & vmv_x(s_exp) & (ux == {UX_W{1'b0}});
   wire            v_mu  = v_mv & ~v_mi;
   wire [VP_W-1:0] v_pos = vpos_of(s_exp, ux, vst);
   wire [4:0]      v_r   = {2'b00, v_pos[2:0]};
   wire            v_xs  = is_vmvxs(s_exp);                             // vmv.x.s: x rd
   wire            v_vv  = is_vmvv(s_exp) & (s_exp[14:12] == 3'b000);  // vmv.v.v: vs1
   wire            v_vr  = is_vmvr(s_exp);                             // vmv<nr>r.v: vs2
   wire [`AREG_W-1:0] v_vd  = {2'b10, s_exp[11:7] + v_r},  v_vs1 = {2'b10, s_exp[19:15] + v_r},
                      v_vs2 = {2'b10, s_exp[24:20] + v_r};
   // a whole-register load or store: uop ux is chunk ux[1] of register ux[4:2], its memory access
   // (w_m: a load's first, a store's second) or its pack or extract (w_u, the vector unit's)
   wire            w_ld = ~fault_op & is_vlr(s_exp);
   wire            w_st = ~fault_op & is_vsr(s_exp);
   wire            w_m  = (w_ld & ~ux[0]) | (w_st & ux[0]);
   wire            w_u  = (w_ld | w_st) & ~w_m;
   wire [`AREG_W-1:0] w_vr = {2'b10, s_exp[11:7] + {2'b00, ux[4:2]}};       // the register (vd, or vs3)
   wire [VP_W-1:0] w_pos = {vst[VS_VZ], 10'd0, ux[1], 1'b0, ux[4:2]};
   // the vector unit's other operations (vop_at): uop 0 of a .vx form moves the x-register into VH0
   // (o_mi); a uop writes vd + its offset, the x-register rd or VH2 (a reduction's running value), reads
   // vs1 + its offset, VH0 or VH2, vs2 + its offset, and v0 (a mask, a carry, vmerge's select) or VH2
   // (a scalar-index gather's element, which its first pass keeps or replaces)
   wire            o_op = ~fault_op & (vop_n(s_exp, vst) != {(UX_W+1){1'b0}});
   wire [25:0]     o_at = vop_at(s_exp, vst, ux);
   wire            o_mi = o_op & o_at[24];
   wire            o_u  = o_op & ~o_at[24];
   wire [1:0]      o_rk = o_at[23:22];
   wire [2:0]      o_k1 = o_at[18:16];
   wire [`AREG_W-1:0] o_rd  = (o_rk == 2'd1) ? {2'b00, s_exp[11:7]} : (o_rk == 2'd2) ? VH2 : (o_rk == 2'd3) ? {2'b01, s_exp[11:7]}
                            : {2'b10, s_exp[11:7] + {2'b00, o_at[21:19]}};
   wire [`AREG_W-1:0] o_rs1 = (o_k1 == 3'd1) ? {2'b10, s_exp[19:15] + {2'b00, o_at[15:13]}} : (o_k1 == 3'd2) ? VH0
                            : (o_k1 == 3'd4) ? {2'b01, s_exp[19:15]} : VH2;
   wire [`AREG_W-1:0] o_rs2 = {2'b10, s_exp[24:20] + {2'b00, o_at[11:9]}};
   // a quick widening uop's place carries the destination's SEW (2 SEW)
   wire [VST_W-1:0] o_vst = is_vqw(s_exp) ? {vst[VST_W-1:10], vst[9:8] + 2'd1, vst[7:0]} : vst;
   wire [VP_W-1:0] o_pos = vp(o_vst, o_at[7], o_at[6], {2'b00, o_at[5:3]}, o_at[2:0]);
   // a unit-stride load: uop ux is {kind, k, r} (vle_at): the base's move-in into VH1 (u_mi), the end
   // into XH0 (u_en), doubleword k's load into VH0 (u_m: rs1 the base, rs2 XH0, at 8k) and its pack
   // into register r of the group (u_u: VH0, VH1, at its place {vz, 0, k, r}). A store's (vse_at):
   // the move-in and the end, then doubleword k's extract into VH0 from registers ra and rb of the
   // group (u_x: VH1 as rs3, at {vz, 0, k, ra}) and its store (u_s: rs1 the base, rs2 XH0, at 8k; its
   // data VH0, named as rs3 for the store queue's snoop and not a scheduler source). A unit-stride
   // segment access at vz (vstart 0) cracks into the same kinds (vsg_at), a chunk j a register of the
   // field groups: a pack into field f's register j, an extract from it into VH0 over VH0 (rs1; field
   // 0's over VH1, which it does not read), at the place {vz, 0, j, k, f} and, a load or store, at 8K
   // (K the access's doubleword); its uops carry the instruction's word with mew set (vsg_word), and
   // its spare uops are ALU nops (n_sp, below)
   wire            g_ld = ~fault_op & is_vsgi(s_exp, 1'b0) & vst[VS_VZ];
   wire            g_st = ~fault_op & is_vsgi(s_exp, 1'b1) & vst[VS_VZ];
   wire            u_ld = (~fault_op & is_vus(s_exp, 1'b0)) | g_ld;
   wire            u_st = (~fault_op & is_vus(s_exp, 1'b1)) | g_st;
   wire [17:0]     g_at = vsg_at(s_exp, ux);
   wire [2:0]      g_r  = (g_at[9:7] << vsg_el(s_exp, vst)) + {1'b0, g_at[6:5]};   // field f's register j: f * EMUL + j
   wire [9:0]      u_at = g_ld ? {g_at[16:15], g_at[4:0], g_r} : vle_at(ux);
   wire [12:0]     u_as = g_st ? {g_at[16:15], g_at[4:0], g_r, g_r} : vse_at(ux, vus_regs(s_exp, vst));
   wire [1:0]      u_kd = u_st ? u_as[12:11] : u_at[9:8];
   wire            u_mi = (u_ld | u_st) & (u_kd == 2'd0);
   wire            u_en = (u_ld | u_st) & (u_kd == 2'd1);
   wire            u_m  = u_ld & (u_kd == 2'd2);
   wire            u_u  = u_ld & (u_kd == 2'd3);
   wire            u_x  = u_st & (u_kd == 2'd2);
   wire            u_s  = u_st & (u_kd == 2'd3);
   wire [`AREG_W-1:0] u_vr = {2'b10, s_exp[11:7] + {2'b00, u_at[2:0]}};
   wire [`AREG_W-1:0] u_va = g_st ? ((g_at[9:7] == 3'd0) ? VH1 : VH0) : {2'b10, s_exp[11:7] + {2'b00, u_as[5:3]}},  u_vb = {2'b10, s_exp[11:7] + {2'b00, u_as[2:0]}};
   wire [VP_W-1:0] u_pos = (g_ld | g_st) ? {vst[VS_VZ], 5'd0, g_at[6:5], g_at[14:7]}
                         : {vst[VS_VZ], 7'd0, u_st ? u_as[10:3] : u_at[7:0]};
   // an element-wise access (vel_at): the base's and the stride's move-ins (e_mb, e_ms), then per element
   // and field ADDR (e_ad: XH1), CTRL in a run's first (e_ct: XH4), the access (e_m, at {element, its
   // slot's position in the run}) and INSERT / EXTRACT (e_u), at the place {vz, SEW, the role, 0, the
   // field, the element}
   wire            e_ld = ~fault_op & is_vel(s_exp, 1'b0) & ~g_ld;
   wire            e_st = ~fault_op & is_vel(s_exp, 1'b1) & ~g_st;
   wire            e_op = e_ld | e_st;
   wire [13:0]     e_at = vel_at(s_exp, ux);
   wire            e_mb = e_op & (e_at[12:10] == 3'd0);
   wire            e_ms = e_op & (e_at[12:10] == 3'd1);
   wire            e_ad = e_op & (e_at[12:10] == 3'd2);
   wire            e_ct = e_op & (e_at[12:10] == 3'd3) & ~e_at[13];
   wire            e_m  = e_op & (e_at[12:10] == 3'd4);
   wire            e_u  = e_op & (e_at[12:10] == 3'd5);
   wire [10:0]     e_im = {e_at[6:0], vel_sl(s_exp, e_at[9:7], e_at[6:0])};   // the access's immediate
   // a spare (a segment access's, an element-wise one's in CTRL's position) is an ALU nop: no
   // registers, first in every field's choice, as a fault is
   wire            n_sp = (((g_ld | g_st) & g_at[17]) | (e_op & e_at[13])) & ~vs_off;
   wire [3:0]      e_rg = vel_regs(s_exp, vst);
   // the data register of the element: vd (vs3) + field * EMUL + element / n
   wire [7:0]      e_rw = ({5'd0, e_at[9:7]} * {4'd0, e_rg}) + ({1'b0, e_at[6:0]} >> (3'd4 - {1'b0, vel_eew(s_exp, vst)}));
   wire [`AREG_W-1:0] e_vr = {2'b10, s_exp[11:7] + e_rw[4:0]};
   // an indexed one's index register: vs2 + element / (16 >> index EEW)
   wire [7:0]      e_iw = {1'b0, e_at[6:0]} >> (3'd4 - {1'b0, vus_eew(s_exp)});
   wire [`AREG_W-1:0] e_ix = {2'b10, s_exp[24:20] + e_iw[4:0]};
   wire [VP_W-1:0] e_pos = {vst[VS_VZ], vst[9:8], e_at[11:10] - 2'd2, 1'b0, e_at[9:0]};
   wire            m_is_fp = (fault_op | n_sp) ? 1'b0 : ((s_exp[6:2] == 5'b10100) | (s_exp[6:2] == 5'b10000) | (s_exp[6:2] == 5'b10001) | (s_exp[6:2] == 5'b10010) | (s_exp[6:2] == 5'b10011) | (s_exp[6:2] == 5'b00001) | (s_exp[6:2] == 5'b01001));
   wire [SEQW-1:0] m_seq = seq_in;
   wire [PCW-1:0]  m_pred_npc = q_v ? q_pnpc : pnpc;
   wire            m_fault = fault_op;
   wire [3:0]      m_fault_cause = cause;
   // an illegal uop traps as its instruction, so it keeps the instruction's word
   wire [31:0]     m_insn = fault_op ? 32'd0 : n_sp ? 32'h0000_0013 : m_illegal ? s_exp : v_vl ? vl_word(s_exp) : (v_mi | u_mi | o_mi | e_mb) ? mvin_word(s_exp)
                          : e_ms ? mvin2_word(s_exp)
                          : u_en ? vend_word(s_exp) : v_rdvl ? vrdvl_word(s_exp) : (g_ld | g_st) ? vsg_word(s_exp) : s_exp;
   wire [UX_W-1:0] m_ux = ux;
   wire            m_ul = ul;
   // the state after: an instruction that traps changes none (the trap refetches)
   wire [VST_W-1:0] m_vst = (fault_op | m_illegal) ? vst : vst_after(s_exp, vst);
   wire [VST_W-1:0] m_vsb = vst;            // ...and before it, which the queue holds (the head rebuilds from it)
   wire            m_rvc = fault_op ? 1'b0 : s_rvc;
   wire [`AREG_W-1:0] v_xrd = {2'b00, s_exp[11:7]}, v_xrs1 = {2'b00, s_exp[19:15]};
   // the VL uop's version is the one it allocates: the state after it
   wire [VST_W-1:0] v_aft = vst_after(s_exp, vst);
   wire [`AREG_W-1:0] m_rd = (fault_op | n_sp) ? {`AREG_W{1'b0}} : v_vl ? (VL_ID | {3'd0, v_aft[3:0]}) : (v_rd | v_svl | v_rdvl) ? v_xrd
                           : (v_mi | (w_ld & w_m) | (w_st & w_u)) ? VH0 : v_mu ? (v_xs ? v_xrd : v_vd)
                           : (w_ld & w_u) ? w_vr : w_st ? {`AREG_W{1'b0}} : u_mi ? VH1 : u_en ? XH0 : (u_m | u_x) ? VH0
                           : u_u ? u_vr : u_s ? {`AREG_W{1'b0}} : o_mi ? VH0 : o_u ? o_rd
                           : e_mb ? VH1 : e_ms ? VH3 : e_ad ? XH1 : e_ct ? XH4 : (e_m & e_ld) ? VH0
                           : (e_u & e_ld) ? e_vr : (e_u & e_st) ? VH0 : e_st ? {`AREG_W{1'b0}} : s_rd;
   wire            m_rd_v = (fault_op | n_sp) ? 1'b0 : v_vl ? 1'b0 : (v_rd | v_svl | v_rdvl) ? (s_exp[11:7] != 5'd0)
                           : v_mi ? 1'b1 : v_mu ? (~v_xs | (s_exp[11:7] != 5'd0))
                           : (w_ld | w_st) ? ~(w_st & w_m) : (u_ld | u_st) ? ~u_s : e_op ? ~(e_st & e_m)
                           : o_op ? (o_mi | (o_rk != 2'd1) | (s_exp[11:7] != 5'd0)) : s_rd_v;
   wire [`AREG_W-1:0] m_rs1 = (fault_op | n_sp) ? {`AREG_W{1'b0}} : (v_vl | v_rd) ? (v_reg ? v_xrs1 : {`AREG_W{1'b0}}) : (v_svl | v_mi | w_m) ? v_xrs1
                            : v_mu ? (v_vv ? v_vs1 : vmv_x(s_exp) ? VH0 : {`AREG_W{1'b0}})
                            : (w_ld & w_u) ? VH0 : w_st ? {`AREG_W{1'b0}} : (u_mi | u_m | u_s) ? v_xrs1 : u_en ? VH1
                            : u_u ? VH0 : u_x ? u_va : o_mi ? v_xrs1 : o_u ? ((o_k1 != 3'd0) ? o_rs1 : {`AREG_W{1'b0}})
                            : e_mb ? v_xrs1 : e_ms ? {2'b00, s_exp[24:20]} : e_ad ? VH1 : e_m ? XH1 : (e_u & e_ld) ? VH0
                            : e_op ? {`AREG_W{1'b0}} : s_rs1;
   wire            m_rs1_v = (fault_op | n_sp | v_rdvl) ? 1'b0 : (v_vl | v_rd) ? v_reg : (v_svl | v_mi | w_m) ? 1'b1 : v_mu ? (v_vv | vmv_x(s_exp))
                            : (w_ld | w_st) ? w_ld : (u_ld | u_st) ? 1'b1 : o_mi ? 1'b1 : o_u ? (o_k1 != 3'd0)
                            : e_op ? (e_mb | e_ms | e_ad | e_m | (e_u & e_ld)) : s_rs1_v;
   wire [`AREG_W-1:0] m_rs2 = (fault_op | n_sp | v_set | v_mi | w_ld | u_mi | u_en) ? {`AREG_W{1'b0}} : v_svl ? {2'b00, s_exp[24:20]}
                            : v_mu ? ((v_vr | v_xs) ? v_vs2 : {`AREG_W{1'b0}}) : w_st ? (w_m ? VH0 : w_vr)
                            : (u_m | u_s) ? XH0 : u_u ? VH1 : u_x ? u_vb : o_op ? ((o_u & o_at[12]) ? o_rs2 : {`AREG_W{1'b0}})
                            : e_op ? (e_ad ? ((s_exp[27:26] == 2'b10) ? VH3 : vel_ix(s_exp) ? e_ix : {`AREG_W{1'b0}})
                                      : e_m ? XH4 : (e_u & e_st) ? e_vr : {`AREG_W{1'b0}}) : s_rs2;
   wire            m_rs2_v = (fault_op | n_sp | v_set | v_mi | w_ld | u_mi | u_en | v_rdvl) ? 1'b0 : v_svl ? 1'b1 : v_mu ? (v_vr | v_xs)
                            : (w_st | u_ld | u_st) ? 1'b1 : o_op ? (o_u & o_at[12])
                            : e_op ? ((e_ad & ((s_exp[27:26] == 2'b10) | vel_ix(s_exp))) | e_m | (e_u & e_st)) : s_rs2_v;
   wire [`AREG_W-1:0] m_rs3 = (fault_op | n_sp | v_set | v_mv | w_ld | w_st | u_ld | u_mi | u_en) ? {`AREG_W{1'b0}}
                            : u_x ? VH1 : u_s ? VH0 : o_op ? ((o_u & o_at[8]) ? {2'b10, 5'd0} : (o_u & o_at[25]) ? VH2 : {`AREG_W{1'b0}})
                            : e_op ? ((e_st & e_m) ? VH0 : ((e_ct | (e_u & e_ld)) & ~s_exp[25]) ? {2'b10, 5'd0} : {`AREG_W{1'b0}}) : s_rs3;
   wire            m_rs3_v = (fault_op | n_sp | v_set | v_mv | w_ld | w_st | u_ld | u_mi | u_en | u_s | v_rdvl) ? 1'b0 : u_x ? 1'b1
                            : o_op ? (o_u & (o_at[8] | o_at[25])) : e_op ? ((e_ct | (e_u & e_ld)) & ~s_exp[25]) : s_rs3_v;
   // a whole-register access's chunk is at rs1 + 16 * register + 8 * chunk, a unit-stride load's
   // doubleword k at 8k from the base's doubleword, an element-wise access at XH1 + {element, slot}
   wire [63:0]     m_imm = (fault_op | n_sp | v_rdvl) ? 64'd0 : v_rd ? (v_reg ? {56'd0, v_max} : {56'd0, v_imm})
                         : v_mv ? {{(64-VP_W){1'b0}}, v_pos} : w_m ? {57'd0, ux[4:1], 3'd0}
                         : w_u ? {{(64-VP_W){1'b0}}, w_pos} : u_m ? {56'd0, u_at[7:3], 3'd0}
                         : u_s ? {56'd0, u_as[10:6], 3'd0}
                         : (u_en | u_u | u_x) ? {{(64-VP_W){1'b0}}, u_pos} : (u_mi | o_mi) ? 64'd0
                         : o_u ? {{(64-VP_W){1'b0}}, o_pos} : e_op ? ((e_ad | e_ct | e_u) ? {{(64-VP_W){1'b0}}, e_pos} : e_m ? {53'd0, e_im} : 64'd0) : s_imm;
   wire [31:0]     m_imm32 = m_imm[31:0];
   assign imm_wide = m_imm[63:32] != {32{m_imm[31]}};
   // the rd uop: minu rd, rs1, VLMAX, or rd = the constant vl
   wire [5:0]      m_alu_op = n_sp ? `ALU_ADD : v_rd ? (v_reg ? `ALU_MINU : `ALU_ADD) : s_alu_op;
   wire            m_alu_w = (fault_op | n_sp | v_rd) ? 1'b0 : s_alu_w;
   wire            m_alu_uw = (fault_op | n_sp | v_rd) ? 1'b0 : s_alu_uw;
   wire [1:0]      m_op1_sel = fault_op ? 2'd0 : n_sp ? 2'd2 : v_rd ? (v_reg ? 2'd0 : 2'd2) : s_op1_sel;   // OP1_RS1 / OP1_ZERO
   wire            m_op2_imm = fault_op ? 1'b0 : n_sp ? 1'b1 : v_rd ? 1'b1 : s_op2_imm;
   wire            m_res_link = fault_op ? 1'b0 : s_res_link;
   wire            m_is_mem = (fault_op | n_sp) ? 1'b0 : (w_ld | w_st) ? w_m : (u_ld | u_st) ? (u_m | u_s) : e_op ? e_m : s_is_mem;
   wire            m_is_store = (fault_op | n_sp) ? 1'b0 : (w_ld | w_st) ? (w_st & w_m) : (u_ld | u_st) ? u_s : e_op ? (e_st & e_m) : s_is_store;
   wire [1:0]      m_mem_size = (w_ld | w_st | u_ld | u_st) ? 2'd3 : e_op ? vel_eew(s_exp, vst) : s_mem_size;   // a chunk is an FLD's or FSD's
   wire            m_mem_signed = (w_ld | w_st | u_ld | u_st | e_op) ? 1'b0 : s_mem_signed;
   wire            m_is_branch = fault_op ? 1'b0 : s_is_branch;
   wire [2:0]      m_br_func = s_br_func;
   wire            m_is_jump = fault_op ? 1'b0 : s_is_jump;
   wire            m_is_jalr = fault_op ? 1'b0 : s_is_jalr;
   wire            m_is_mul = fault_op ? 1'b0 : s_is_mul;
   wire            m_is_csr = (fault_op | v_rdvl) ? 1'b0 : s_is_csr;
   wire [2:0]      m_csr_func = v_svl ? 3'd0 : s_csr_func;   // vsetvl is no CSR op: the SYSQ takes rs1, not an immediate
   wire            m_is_serialize = fault_op ? 1'b1 : v_svl ? 1'b1 : v_rdvl ? 1'b0 : s_is_serialize;
   wire            m_is_amo = fault_op ? 1'b0 : s_is_amo;
   wire [4:0]      m_amo_func = s_amo_func;
   wire            m_is_fencei = fault_op ? 1'b0 : s_is_fencei;
   wire            m_is_cbo = fault_op ? 1'b0 : s_is_cbo;
   wire            m_cbo_zero = s_cbo_zero;
   wire            m_cbo_keep = s_cbo_keep;
   wire            m_illegal = q_v ? q_illegal : fault_op ? 1'b0 : (v_set | v_svl | w_ld | w_st | v_rdvl) ? vs_off : v_mv ? (vs_off | vst[13])
                             : (u_ld | u_st) ? (vs_off | (vus_regs(s_exp, vst) == 4'd0)) : o_op ? (vs_off | (vop_f(s_exp) & fs_off))
                             : e_op ? (vs_off | (e_rg == 4'd0))
                             : s_illegal | (m_is_fp & fs_off);
   wire            m_mis_taken = q_v ? q_mis_taken : (s_taken_pc != pnpc);
   wire            m_mis_nt = q_v ? q_mis_nt : (s_ft_pc != pnpc);
   // the dispatch class, once, at decode (the queue head and dispatch both read it)
   wire [15:0]     d_gc;
   wire [15:0]     m_gc = q_v ? q_gc : d_gc;
   smolrv64_gclass #(.DCR_BACK(DCR_BACK)) u_gc
     (.insn(m_insn), .is_mem(m_is_mem), .is_store(m_is_store), .is_amo(m_is_amo), .is_mul(m_is_mul), .is_fp(m_is_fp),
      .is_csr(m_is_csr), .is_serialize(m_is_serialize), .is_fencei(m_is_fencei), .is_cbo(m_is_cbo),
      .is_branch(m_is_branch), .is_jump(m_is_jump), .is_jalr(m_is_jalr), .illegal(m_illegal),
      .fault(m_fault), .mis_taken(m_mis_taken), .imm_neg(m_imm[63]), .btb_hit(m_pdet[DCR_HIT]), .gc(d_gc));
   wire [31:0]     m_inst = s_exp;   // the queue holds it expanded (see the header)
   assign qrec = `QR_REC(m_);
   assign rec = `IR_REC(m_);
endmodule

`default_nettype wire
