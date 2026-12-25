# irqdiv.S -- a user-mode loop cannot keep an interrupt out.
#
# Each iteration has a divide and an indirect jump whose target changes, so the jump mispredicts
# every time and resolves while the divide still runs. The interrupt becomes pending in the warm
# loop. If its pseudo-op enters the frontend behind the next jump, that jump's mispredict flushes
# it, in every iteration, and the interrupt is not taken before the loop ends.
#
#   tohost = 1 PASS, else FAIL with test# = tohost>>1:
#   1  the loop ran out and the interrupt was not taken
#   2  another trap
#   3  the interrupt was taken more than 1000 cycles after it became pending

#define EV_CYC    1
#define LCOF      (1 << 13)
#ifndef ROUNDS
#define ROUNDS    1000
#endif
	.section .text.init,"ax",@progbits
	.globl _start
_start:
	la	t0, m_handler
	csrw	mtvec, t0
	csrw	mideleg, zero
	csrw	medeleg, zero
	csrw	mcountinhibit, zero
	li	t0, LCOF
	csrc	mip, t0
	csrw	mie, t0
	csrw	mhpmevent3, zero
	li	t0, EV_CYC
	csrw	mhpmevent3, t0
	li	t0, -5000		# the interrupt becomes pending in 5000 cycles
	csrw	mhpmcounter3, t0
	la	t0, u_loop
	csrw	mepc, t0
	li	t0, 0x1800
	csrc	mstatus, t0		# MPP = U
	li	s2, -1
	li	s3, 1
	li	s4, ROUNDS
	li	s5, 0
	la	s6, table
	mret

	.align	6
u_loop:	divu	s7, s2, s3
	addi	s5, s5, 4
	andi	s5, s5, 28		# 8 targets in turn
	add	s8, s6, s5
	addi	s4, s4, -1
	beqz	s4, 1f
	jr	s8
	.align	6
table:	.rept	8
	j	u_loop
	.endr
1:	ecall				# the loop ran out

	.align	2
m_handler:
	csrr	t1, mhpmcounter3	# cycles since the interrupt became pending
	csrr	t0, mcause
	li	a0, 3
	li	t2, 8			# ecall from U-mode
	beq	t0, t2, done
	li	a0, 5
	li	t2, (1 << 63) | 13
	bne	t0, t2, done
	li	a0, 7
	li	t2, 1000
	bgtu	t1, t2, done
	li	a0, 1
done:	la	t0, tohost
	sd	a0, 0(t0)
0:	j	0b
	.section .tohost,"aw",@progbits
	.align	6
	.globl	tohost
tohost:	.dword	0
