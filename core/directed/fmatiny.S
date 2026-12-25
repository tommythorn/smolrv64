# fmatiny.S -- directed test: fused multiply-adds with a factor of 2^-1074, the smallest subnormal.
#
# The product of 2^-1074 and a significand near 1 has its leading bit at bit 54 of fp_fma's window, not
# at 106, and a difference then has its guard bit at bit 0. The bits that the addend loses below the
# window were OR-ed into that bit, so the difference rounded as a tie: 0x8c000000000000 for
# 0x8bffffffffffff in every case below.
#
#   1 to 4  fmadd.d, fmsub.d, fnmsub.d, fnmadd.d: |2^-1074 * 2^60| - 2^-1017 * (1 + 3 * 2^-52), RNE
#   5 to 8  the same in RMM
#
# M-mode, no MMU, mstatus.FS on.   tohost = 1 PASS, else FAIL with test# = tohost>>1

	.option arch, +d
	.section .text.init,"ax",@progbits
	.globl _start
_start:
	la	t0, trap_handler
	csrw	mtvec, t0
	li	t0, 0x2000		# mstatus.FS = Initial
	csrs	mstatus, t0
	li	t0, 0x0000000000000001	# 2^-1074
	fmv.d.x	fa0, t0
	fneg.d	fa3, fa0
	li	t0, 0x43b0000000000000	# 2^60
	fmv.d.x	fa1, t0
	li	t0, 0x0060000000000003	# 2^-1017 * (1 + 3 * 2^-52)
	fmv.d.x	fa2, t0
	li	s0, 0x008bffffffffffff	# the magnitude of every result
	li	s1, 0x808bffffffffffff

	.macro	check n, want, op, rs1, rm
	li	a0, 2 * \n + 1
	\op	ft0, \rs1, fa1, fa2, \rm
	fmv.x.d	t1, ft0
	bne	t1, \want, done
	.endm
	check	1, s1, fmadd.d,  fa3, rne
	check	2, s0, fmsub.d,  fa0, rne
	check	3, s1, fnmsub.d, fa0, rne
	check	4, s0, fnmadd.d, fa3, rne
	check	5, s1, fmadd.d,  fa3, rmm
	check	6, s0, fmsub.d,  fa0, rmm
	check	7, s1, fnmsub.d, fa0, rmm
	check	8, s0, fnmadd.d, fa3, rmm

	li	a0, 1			# PASS
done:
	la	t0, tohost
	sd	a0, 0(t0)
9:	j	9b

	.align 2
trap_handler:				# no case may trap: test# = that of the case
	j	done

	.section .tohost,"aw",@progbits
	.align 6
	.globl tohost
tohost:	.dword 0
	.globl fromhost
fromhost:
	.dword 0
