# vstart.S -- directed test: the instructions that are illegal unless vstart is 0, at VLEN 128: the
# reductions, vcpop.m, vfirst.m, vmsbf.m, vmsif.m, vmsof.m, viota.m and vcompress.vm. Each of them
# runs at vstart 0 and traps at vstart 1.
#
#   1  it traps with mcause 2 at its address
#   2  ...and leaves vstart as it is
#   3  at vstart 0 it does not trap
#   4  behind a vector instruction that ran at vstart 1 it does not trap: that one has cleared vstart
#   5  vid.v, viota.m's neighbour in the encoding, runs at vstart 1 and keeps element 0
#
# The groups are e32, m4, so most of them are several uops. A trap with mcause 2 is counted in s5
# (s3 = mcause, s6 = mepc) and returns past the instruction.
#   tohost = 1 PASS, else FAIL with test# = tohost>>1

	.option	arch, +v
#define VSTART 0x008

	.macro	need0 insn:vararg
	csrwi	VSTART, 1
	li	s4, 1
	li	s5, 0
90:	\insn
	la	t1, 90b
	bne	s6, t1, fail
	li	t1, 1
	bne	s5, t1, fail
	li	t1, 2
	bne	s3, t1, fail
	li	s4, 2
	csrr	t1, VSTART
	li	t2, 1
	bne	t1, t2, fail
	li	s4, 3
	li	s5, 0
	csrwi	VSTART, 0
	\insn
	bnez	s5, fail
	.endm

	.section .text.init,"ax",@progbits
	.globl _start
_start:
	la	t0, trap_handler
	csrw	mtvec, t0
	li	t0, (1 << 13) | (1 << 9)	# FS and VS Initial
	csrw	mstatus, t0
	vsetivli t0, 16, e32, m4, ta, ma
	vmv.v.i	v0, 5
	vmv.v.i	v8, 0
	vmv.v.i	v12, 0

	need0	vredsum.vs v4, v8, v12
	need0	vredand.vs v4, v8, v12
	need0	vredor.vs v4, v8, v12
	need0	vredxor.vs v4, v8, v12
	need0	vredminu.vs v4, v8, v12
	need0	vredmin.vs v4, v8, v12
	need0	vredmaxu.vs v4, v8, v12
	need0	vredmax.vs v4, v8, v12
	need0	vwredsumu.vs v4, v8, v12
	need0	vwredsum.vs v4, v8, v12
	need0	vfredusum.vs v4, v8, v12
	need0	vfredosum.vs v4, v8, v12
	need0	vfredmin.vs v4, v8, v12
	need0	vfredmax.vs v4, v8, v12
	need0	vfwredusum.vs v4, v8, v12
	need0	vfwredosum.vs v4, v8, v12
	need0	vcpop.m t0, v0
	need0	vfirst.m t0, v0
	need0	vmsbf.m v4, v0
	need0	vmsif.m v4, v0
	need0	vmsof.m v4, v0
	need0	viota.m v4, v0
	need0	vcompress.vm v4, v8, v0
	need0	vredsum.vs v4, v8, v12, v0.t
	need0	vcpop.m t0, v8, v0.t
	need0	viota.m v4, v8, v0.t

	#---------------- 4: behind vadd.vi at vstart 1
	li	s4, 4
	li	s5, 0
	csrwi	VSTART, 1
	vadd.vi	v16, v8, 1
	vredsum.vs v4, v8, v12
	bnez	s5, fail
	csrr	t1, VSTART
	bnez	t1, fail

	#---------------- 5: vid.v at vstart 1
	li	s4, 5
	vmv.v.i	v16, 9
	csrwi	VSTART, 1
	vid.v	v16
	bnez	s5, fail
	vmv.x.s	t1, v16			# element 0: kept
	li	t2, 9
	bne	t1, t2, fail
	vslidedown.vi v20, v16, 15
	vmv.x.s	t1, v20			# element 15
	li	t2, 15
	bne	t1, t2, fail

	li	a0, 1				# PASS
	j	done
	.align 2
trap_handler:
	csrr	s3, mcause
	csrr	s6, mepc
	addi	t6, s6, 4
	csrw	mepc, t6
	addi	s5, s5, 1
	mret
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
