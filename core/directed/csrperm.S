# csrperm.S -- directed test: an access that the mode or a disabled unit forbids is an illegal
# instruction.
#
#   1  cycle, time, instret, hpmcounter3: S needs the counter's bit in mcounteren, U also the one in
#      scounteren
#   2  stimecmp: S needs mcounteren.TM beside menvcfg.STCE
#   3  fflags, frm and fcsr while mstatus.FS is Off
#   4  csrrs and csrrc of a read-only CSR read only with rs1 = x0 (or uimm = 0): a register that
#      holds 0 is a write
#   5  mret in S and in U
#
# `traps mode, insn` and `runs mode, insn` run one instruction in a mode (0 U, 1 S, 3 M) with an
# ecall behind it: mcause is 2 where insn must trap, else the ecall's, 8 + mode. s4 = the case.
#   tohost = 1 PASS, else FAIL with test# = tohost>>1

#define STIMECMP 0x14d

	.macro	run mode, insn:vararg
	la	s2, 98f			# the handler comes back here, in M
	la	t0, 97f
	csrw	mepc, t0
	li	t0, 3 << 11
	csrc	mstatus, t0
	li	t0, \mode << 11
	csrs	mstatus, t0
	mret
97:	\insn
	ecall
98:
	.endm
	.macro	traps mode, insn:vararg
	run	\mode, \insn
	li	t1, 2
	bne	s3, t1, fail
	.endm
	.macro	runs mode, insn:vararg
	run	\mode, \insn
	li	t1, 8 + \mode
	bne	s3, t1, fail
	.endm

	.section .text.init,"ax",@progbits
	.globl _start
_start:
	la	t0, trap_handler
	csrw	mtvec, t0
	li	s5, -1

	#---------------- 1: the counters
	li	s4, 1
	csrw	mcounteren, x0
	csrw	scounteren, s5
	runs	3, csrr t2, cycle
	traps	1, csrr t2, cycle
	traps	1, csrr t2, time
	traps	1, csrr t2, instret
	traps	1, csrr t2, hpmcounter3
	traps	0, csrr t2, cycle	# scounteren alone opens nothing
	csrw	mcounteren, s5
	runs	0, csrr t2, cycle
	runs	0, csrr t2, time
	runs	0, csrr t2, instret
	runs	0, csrr t2, hpmcounter3
	csrw	scounteren, x0
	runs	1, csrr t2, cycle
	traps	0, csrr t2, cycle
	traps	0, csrr t2, time
	traps	0, csrr t2, instret
	traps	0, csrr t2, hpmcounter3

	#---------------- 2: stimecmp
	li	s4, 2
	li	t0, 1 << 63		# STCE
	csrw	menvcfg, t0
	runs	1, csrr t2, STIMECMP
	li	t0, 2			# TM
	csrc	mcounteren, t0
	runs	3, csrr t2, STIMECMP
	traps	1, csrr t2, STIMECMP

	#---------------- 3: the FP CSRs
	li	s4, 3
	li	t0, 3 << 13		# FS = Off
	csrc	mstatus, t0
	traps	3, csrr t2, fcsr
	traps	1, csrr t2, frm
	traps	0, csrr t2, fflags
	traps	0, csrw fflags, x0
	li	t0, 1 << 13		# FS = Initial
	csrs	mstatus, t0
	runs	0, csrr t2, fcsr
	runs	0, csrw fflags, x0

	#---------------- 4: writes that change nothing
	li	s4, 4
	li	t3, 0
	runs	3, csrrs t2, mhartid, x0
	runs	3, csrrc t2, mhartid, x0
	runs	3, csrrsi t2, mhartid, 0
	runs	3, csrrs t2, mscratch, t3
	traps	3, csrrs t2, mhartid, t3
	traps	3, csrrc t2, mhartid, t3

	#---------------- 5: mret
	li	s4, 5
	traps	1, mret
	traps	0, mret

	li	a0, 1			# PASS
	j	done
fail:	slli	a0, s4, 1
	ori	a0, a0, 1
done:
	la	t0, tohost
	sd	a0, 0(t0)
99:	j	99b

	# Records the cause and resumes at s2, in M.
	.align 2
trap_handler:
	csrr	s3, mcause
	jr	s2

	.section .tohost,"aw",@progbits
	.align 6
	.globl tohost
tohost:	.dword 0
	.globl fromhost
fromhost:
	.dword 0
