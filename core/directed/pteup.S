# pteup.S -- a page table entry that a store makes valid while the fetch waits at its page.
#
# Software may turn an invalid entry into a valid leaf and fence later: until the sfence.vma either
# the old or the new entry is used (privileged spec, SFENCE.VMA). So the code behind the store that
# goes on into the page runs, or takes an instruction page fault whose handler fences and retries.
# The trace fill hands a fetch fault over when the iMMU reports it again, by a second walk; a store
# that lands between the two walks makes that one succeed, and the page's code is due after all.
#
# S-mode, Sv39. Each case has its own page A, which ends in the store and n instructions, and its
# own page B behind it, never fetched before.
#   1-3   A runs on into B, n = 0, 2, 8
#   4-5   A's last instruction has its second half in B, n = 0, 2
#   6-7   A jumps to B, n = 0, 2
#   8-12  exactly one fault, mepc and mtval exact: the entry stays invalid (as 1 and as 4), it gets
#         valid without X, with U, or above the memory (an access fault, if the new entry is used)
#
#   tohost = 1 PASS, else FAIL with test# = tohost>>1. A fetch that stops is the bench's TIMEOUT.

	.option	norelax
	.section .text.init,"ax",@progbits
	.globl _start
_start:
	la	t0, handler
	csrw	mtvec, t0
	# 512 pages of 4 KiB from 0x80000000, each mapped to itself
	la	t0, l0
	li	t1, (0x80000 << 10) | 0xcf	# V R W X A D
	li	t2, 512
	li	t3, 1 << 10
1:	sd	t1, 0(t0)
	add	t1, t1, t3
	addi	t0, t0, 8
	addi	t2, t2, -1
	bnez	t2, 1b
	la	t0, l0
	srli	t0, t0, 2
	ori	t0, t0, 1
	la	t1, l1
	sd	t0, 0(t1)
	srli	t1, t1, 2
	ori	t1, t1, 1
	la	t2, root
	sd	t1, 16(t2)
	srli	t2, t2, 12
	li	t0, 8 << 60
	or	t2, t2, t0
	csrw	satp, t2
	sfence.vma
	li	t0, 3 << 11
	csrc	mstatus, t0
	li	t0, 1 << 11
	csrs	mstatus, t0			# mret to S
	la	t0, smode
	csrw	mepc, t0
	mret

	# s0 page B's entry, s8 what page A stores there, s2 the case, s3 the faults taken, s4 the valid
	# entry, s5 the faulting instruction's address, s6 page B, s7 where page B returns to, s9 the
	# new entry's cause
	.macro	try n, a, b, lead, flip=0, cause=12
	li	s2, \n
	la	s6, \b
	addi	s5, s6, -\lead
	la	a0, \a
	li	a1, \flip			# the bits in which page A's entry differs from the valid one
	li	s9, \cause
	jal	s7, go
	.if	\flip
	li	t0, 1
	bne	s3, t0, fail
	.endif
	.endm

	.balign	4
smode:
	try	1, a1, b1, 0
	try	2, a2, b2, 0
	try	3, a3, b3, 0
	try	4, a4, b4, 2
	try	5, a5, b5, 2
	try	6, a6, b6, 0
	try	7, a7, b7, 0
	try	8, a8, b8, 0, 1
	try	9, a9, b9, 2, 1
	try	10, a10, b10, 0, 8
	try	11, a11, b11, 0, 0x10
	try	12, a12, b12, 0, 1 << 53, 1
	li	s2, 0				# tohost = 1
fail:	slli	s2, s2, 1
	ori	s2, s2, 1
	la	t0, tohost
	sd	s2, 0(t0)
1:	j	1b

go:	li	t0, 0x1ff000
	and	t0, s6, t0
	srli	t0, t0, 9
	la	s0, l0
	add	s0, s0, t0
	srli	s4, s6, 12
	slli	s4, s4, 10
	ori	s4, s4, 0xcf
	xor	s8, s4, a1
	li	s3, 0
	sd	zero, 0(s0)
	sfence.vma
	li	t0, 64				# the entry's line and the walks before it settle
1:	addi	t0, t0, -1
	bnez	t0, 1b
	jr	a0

	.balign	4
handler:
	csrr	t0, mcause
	li	t1, 12				# the old entry's, or the new one's
	beq	t0, t1, 1f
	bne	t0, s9, fail
1:	csrr	t0, mepc
	bne	t0, s5, fail
	csrr	t0, mtval
	bne	t0, s6, fail
	addi	s3, s3, 1
	sd	s4, 0(s0)
	sfence.vma
	mret

	.section .tohost,"aw",@progbits
	.balign	64
	.globl	tohost
tohost:	.dword	0
	.globl	fromhost
fromhost: .dword 0

	.section .data
	.balign	4096
root:	.zero	4096
l1:	.zero	4096
l0:	.zero	4096

	.macro	runon i, n			# A runs on into B
	.balign	4096
	.zero	4096 - 4 * (\n + 1)
a\i:	sd	s8, 0(s0)
	.rept	\n
	addi	t3, t3, 1
	.endr
b\i:	jr	s7
	.endm

	.macro	over i, n			# A's last instruction ends in B
	.balign	4096
	.option	push
	.option	arch, +c
	.zero	4096 - 4 * (\n + 1) - 2
a\i:	sd	s8, 0(s0)
	.rept	\n
	addi	t3, t3, 1000
	.endr
	addi	t3, t3, 1000			# 2 bytes in A, 2 in B
	jr	s7
	.option	pop
	.equ	b\i, a\i + 4 * (\n + 1) + 2
	.endm

	.macro	jumpto i, n			# A jumps to B, which is not the next page
	.balign	4096
a\i:	la	t4, b\i
	j	1f
	.balign	64
1:	sd	s8, 0(s0)
	.rept	\n
	addi	t3, t3, 1
	.endr
	jr	t4
	.balign	4096
	.zero	4096
b\i:	jr	s7
	.endm

	runon	1, 0
	runon	2, 2
	runon	3, 8
	over	4, 0
	over	5, 2
	jumpto	6, 0
	jumpto	7, 2
	runon	8, 0
	over	9, 0
	runon	10, 0
	runon	11, 0
	runon	12, 0
