# csrwarl.S -- directed test: the values a CSR may not hold, and the bits it does not show.
#
#   1  satp: a write with a MODE other than Bare and Sv39 has no effect
#   2  mstatus.MPP does not hold 2
#   3  mret to S and sret clear mstatus.MPRV, mret to M keeps it
#   4  mepc and sepc are even, mtvec and stvec hold no reserved MODE
#   5  sie and sip: nothing without mideleg; with it all of sie, in sip only SSIP and LCOFIP
#
# M-mode, but for the two returns of case 3, which an ecall ends. s4 = the case.
#   tohost = 1 PASS, else FAIL with test# = tohost>>1

	.macro	is csr, mask, want		# the CSR's bits under mask
	csrr	t1, \csr
	li	t2, \mask
	and	t1, t1, t2
	li	t2, \want
	bne	t1, t2, fail
	.endm

	.section .text.init,"ax",@progbits
	.globl _start
_start:
	la	t0, trap_handler
	csrw	mtvec, t0
	li	s5, -1

	#---------------- 1: satp
	li	s4, 1
	li	t0, (8 << 60) | 0x80123
	csrw	satp, t0
	is	satp, -1, (8 << 60) | 0x80123
	li	t0, (9 << 60) | 0x80456		# Sv48
	csrw	satp, t0
	is	satp, -1, (8 << 60) | 0x80123
	li	t0, (10 << 60) | 0x80456	# Sv57
	csrw	satp, t0
	is	satp, -1, (8 << 60) | 0x80123
	csrw	satp, x0
	is	satp, -1, 0
	li	t0, (1 << 60) | 0x80456		# reserved
	csrw	satp, t0
	is	satp, -1, 0

	#---------------- 2: MPP
	li	s4, 2
	li	t0, 3 << 11
	csrc	mstatus, t0
	li	t0, 2 << 11
	csrs	mstatus, t0
	csrr	t1, mstatus
	and	t1, t1, t0
	bnez	t1, fail			# 2 and 3 have the bit

	#---------------- 3: MPRV
	li	s4, 3
	li	t0, (1 << 17) | (3 << 11)	# MPRV, MPP = M
	csrs	mstatus, t0
	la	t0, 1f
	csrw	mepc, t0
	mret
1:	is	mstatus, 1 << 17, 1 << 17
	li	t0, 2 << 11			# MPP = S
	csrs	mstatus, t0
	csrc	mstatus, t0
	li	t0, 1 << 11
	csrs	mstatus, t0
	la	t0, 2f
	csrw	mepc, t0
	la	s2, 3f
	mret
2:	ecall
3:	is	mstatus, 1 << 17, 0
	li	t0, 1 << 17
	csrs	mstatus, t0
	la	t0, 4f
	csrw	sepc, t0
	la	s2, 5f
	sret
4:	ecall
5:	is	mstatus, 1 << 17, 0

	#---------------- 4: the low bits of a trap's PCs
	li	s4, 4
	csrw	mepc, s5
	is	mepc, 1, 0
	csrw	sepc, s5
	is	sepc, 1, 0
	csrw	stvec, s5
	is	stvec, 2, 0
	csrr	s6, mtvec
	csrw	mtvec, s5
	is	mtvec, 2, 0
	csrw	mtvec, s6

	#---------------- 5: sie and sip
	li	s4, 5
	csrw	mideleg, x0
	csrw	mie, x0
	csrw	mip, x0
	csrw	sie, s5
	is	sie, -1, 0
	is	mie, 0x2222, 0
	csrw	sip, s5
	is	sip, -1, 0
	is	mip, 0x2222, 0
	li	t0, 0x2222
	csrw	mideleg, t0
	csrw	sie, s5
	is	sie, -1, 0x2222
	is	mie, -1, 0x2222
	csrw	sip, s5
	is	sip, -1, 0x2002
	is	mip, 0x2222, 0x2002

	li	a0, 1				# PASS
	j	done
fail:	slli	a0, s4, 1
	ori	a0, a0, 1
done:
	csrw	mstatus, x0			# MPRV off: the store is M's own
	la	t0, tohost
	sd	a0, 0(t0)
99:	j	99b

	# Resumes at s2, in M.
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
