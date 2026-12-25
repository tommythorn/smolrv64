# vslide.S -- directed test: the slides down in place (vd = vs2) over a group, at VLEN 128. A slide
# is LMUL^2 uops (r, q), from register q of vs2 into register r of vd. An element without a source
# (vslide1down's last, vslidedown's past VLMAX) may share its register r with elements whose source
# is in vs2's register r, so uop (r, r) has to write it: after an earlier uop's write, uop (r, r)
# reads it as a source.
#
#   1  a vector built by vslide1down.vx, an element a time, at e32, m2, as clang does
#   2  vslide1down.vx
#   3  vfslide1down.vf at e32 and e64
#   4  vslidedown.vi by 1
#   5  vslidedown.vx by 3
#
# Cases 2 to 5 run at every SEW and at LMUL 2, 4 and 8, vl = VLMAX, on the elements 0, 1, 2, ...
# s4 = the case, s2 = vtype.
#   tohost = 1 PASS, else FAIL with test# = tohost>>1

	.option	arch, +v

	.macro	check				# v8's group against v24's
	vmsne.vv v0, v8, v24
	vfirst.m t1, v0
	bgez	t1, fail
	.endm

	.section .text.init,"ax",@progbits
	.globl _start
_start:
	la	t0, trap_handler
	csrw	mtvec, t0
	li	t0, (1 << 13) | (1 << 9)	# FS and VS Initial
	csrw	mstatus, t0

	#---------------- 1: 1, 2, ..., 8, an element a time
	li	s4, 1
	vsetivli t0, 8, e32, m2, ta, ma
	vid.v	v24
	vadd.vi	v24, v24, 1
	vmv.v.i	v8, 0
	li	t2, 8
	li	a0, 0
1:	addi	a0, a0, 1
	vslide1down.vx v8, v8, a0
	bne	a0, t2, 1b
	check

	#---------------- 2 to 5: from e64, m8 down to e8, m2
	li	a0, 0xffffffff0000004d		# 77 in the low half, NaN-boxed
	fmv.d.x	fa0, a0
	li	a1, 3
	li	s2, (3 << 3) | 3
2:	andi	t1, s2, 7
	addi	t1, t1, -1
	sltiu	t1, t1, 3
	beqz	t1, 4f				# LMUL 1 or less
	vsetvl	s3, x0, s2
	vid.v	v16

	li	s4, 2
	addi	t1, s3, -1
	vmseq.vx v0, v16, t1			# the last element
	vadd.vi	v24, v16, 1
	vmerge.vxm v24, v24, a0, v0
	vmv.v.v	v8, v16
	vslide1down.vx v8, v8, a0
	check

	li	s4, 3
	andi	t1, s2, 2 << 3
	beqz	t1, 3f				# e8, e16
	vmv.v.v	v8, v16
	vfslide1down.vf v8, v8, fa0
	check

3:	li	s4, 4
	addi	t1, s3, -1
	vmseq.vx v0, v16, t1
	vadd.vi	v24, v16, 1
	vmerge.vim v24, v24, 0, v0
	vmv.v.v	v8, v16
	vslidedown.vi v8, v8, 1
	check

	li	s4, 5
	addi	t1, s3, -4
	vmsgtu.vx v0, v16, t1			# the last three
	vadd.vi	v24, v16, 3
	vmerge.vim v24, v24, 0, v0
	vmv.v.v	v8, v16
	vslidedown.vx v8, v8, a1
	check

4:	addi	s2, s2, -1
	bnez	s2, 2b

	li	a0, 1				# PASS
	j	done
	.align 2
trap_handler:					# none is expected
	li	s4, 6
fail:	slli	a0, s4, 1
	ori	a0, a0, 1
done:
	la	t0, tohost
	sd	a0, 0(t0)
99:	j	99b

	.section .tohost,"aw",@progbits
	.align 6
	.globl tohost
tohost:	.dword 0
	.globl fromhost
fromhost:
	.dword 0
