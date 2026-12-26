# hpmstore.S -- directed test for the STORE event (0x0004): every store the store queue hands to the
# LSU after commit counts once, through the store register or through the port.
#
# riscv-tests reads no event counter, and the Linux bench prints this event's total without
# comparing it, so a path that the event leaves out shows nowhere. Counter 3 counts STORE in every
# case.
#
#   1  sd, sw, sh, sb inside a doubleword: one each
#   2  sd across two doublewords, and across two lines: one each
#   3  ld, amoadd.d, lr.d, sc.d, cbo.zero: none
#   4  a store that faults, and the stores behind it: none
#   5  stores on a mispredicted path: none
#
#   tohost = 1 PASS, else FAIL with test# = tohost>>1

#define EV_STORE 4

	# the counter holds n: the fence waits until the queue is empty. Then start again from 0.
	.macro	count n, fail
	fence
	csrr	t0, mhpmcounter3
	li	t1, \n
	bne	t0, t1, \fail
	csrw	mhpmcounter3, zero
	.endm

	.section .text.init,"ax",@progbits
	.globl _start
_start:
	la	t0, handler
	csrw	mtvec, t0		# direct mode
	csrw	mcountinhibit, zero
	la	a2, buf
	li	s5, 0			# trap count
	li	t0, EV_STORE
	csrw	mhpmevent3, t0
	csrw	mhpmcounter3, zero

	#---------------- 1: plain stores, more than the queue holds
	.rept	8
	sd	t1, 0(a2)
	sw	t1, 12(a2)
	sh	t1, 18(a2)
	sb	t1, 27(a2)
	.endr
	count	32, fail1

	#---------------- 2: stores of two writes
	.rept	8
	sd	t1, 4(a2)
	sd	t1, 60(a2)
	.endr
	count	16, fail2

	#---------------- 3: what is no store of the queue
	.rept	4
	ld	t1, 0(a2)
	amoadd.d t1, t1, (a2)
	lr.d	t1, (a2)
	sc.d	t1, t1, (a2)
	.insn	i 0x0f, 2, x0, a2, 4	# cbo.zero (a2)
	.endr
	count	0, fail3

	#---------------- 4: a store across two pages faults (misaligned) and squashes the ones behind it
	la	s2, 4f
	la	a3, page
	sd	t1, -4(a3)
	.rept	8
	sd	t1, 0(a2)
	.endr
4:	li	t1, 1
	bne	s5, t1, fail4
	count	0, fail4

	#---------------- 5: the branch is taken in the last pass only, which has the stores on its wrong path
	li	t2, 16
	li	t3, 1
5:	addi	t2, t2, -1
	div	t1, t2, t3		# so that the branch resolves late
	beqz	t1, 6f
	.rept	4
	sd	t1, 0(a2)
	.endr
	j	5b
6:	count	60, fail5

	li	a0, 1			# PASS
	j	done
fail1:	li	a0, 3
	j	done
fail2:	li	a0, 5
	j	done
fail3:	li	a0, 7
	j	done
fail4:	li	a0, 9
	j	done
fail5:	li	a0, 11
done:
	la	t0, tohost
	sd	a0, 0(t0)
9:	j	9b

	.align 2
handler:
	addi	s5, s5, 1
	jr	s2

	.section .tohost,"aw",@progbits
	.align 6
	.globl tohost
tohost:	.dword 0
	.globl fromhost
fromhost:
	.dword 0

	.data
	.align 12
buf:	.zero	4096
page:	.zero	4096
