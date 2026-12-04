# vseg.S -- directed test: unit-stride segment loads and stores (vlseg<nf>e<eew>.v, vsseg, vlseg..ff)
# that cross into an unmapped page, a doubleword at a time (smolrv64_vdec.vh vsg_*). In S-mode under
# Sv39, 0x4000_0000 maps pagea and 0x4000_1000 pageb, pt0[1] invalid until the handler writes it.
# Run it in lockstep too (the vector registers, vstart, tval and every store against Simmerv's).
#
#   1  vlseg3e8.v, vl 16 from 16 bytes before the page: segment 5's field 1 is the page's first byte,
#      a load page fault there (tval the page, vstart 5); the handler maps it and the retry loads the
#      rest
#   2  vsseg3e8.v, vl 16 from 13 bytes before the page: segment 4's field 1 is its first byte, a store
#      page fault (vstart 4) after segment 4's field 0 is stored; the retry stores the rest
#   3  vlseg2e16ff.v, vl 8 from 8 bytes before the page: segment 2 is the page's, vl trims to 2
#   4  vlseg4e8ff.v from the page itself: segment 0 faults, a load page fault, vl kept
#   5  vlseg5e8.v, vl 8 from 3 bytes before the page: segment 0's field 3 faults (vstart 0)
#   6  vlseg2e8.v at EMUL 4, vl 64 from 75 bytes before the page: segment 37's field 1 (chunk 2) is
#      the page's first byte, a load page fault (vstart 37); the retry loads the rest
#   7  vsseg2e8.v at EMUL 4, vl 64 from 53 bytes before the page: segment 26's field 1 (chunk 1), a
#      store page fault (vstart 26); the retry stores the rest
#
# A trap is counted in s5 (mcause in s3, mtval in s4); with s6 nonzero the handler records vstart in
# s9, writes s6 to the PTE at s7 and retries, else returns past the instruction. An ecall from S ends
# the run with the verdict in a0.
#   tohost = 1 PASS, else FAIL with test# = tohost>>1

	.option	arch, +v
#define VSTART 0x008

	.section .text.init,"ax",@progbits
	.globl _start
_start:
	la	t0, trap_handler
	csrw	mtvec, t0
	li	s5, 0
	li	s6, 0
	li	t0, 1 << 9		# VS Initial
	csrw	mstatus, t0
	# Sv39: 0x8000_0000 -> itself as a gigapage (RWX); 0x4000_0000 -> pagea, 0x4000_1000 -> pageb
	la	t0, pt2
	la	t1, pt1
	srli	t1, t1, 12
	slli	t1, t1, 10
	ori	t1, t1, 1
	sd	t1, 8(t0)
	li	t1, (0x80000 << 10) | 0xcf
	sd	t1, 16(t0)
	la	t0, pt1
	la	t1, pt0
	srli	t1, t1, 12
	slli	t1, t1, 10
	ori	t1, t1, 1
	sd	t1, 0(t0)
	la	t0, pt0
	la	t1, pagea
	srli	t1, t1, 12
	slli	t1, t1, 10
	ori	t1, t1, 0xc7
	sd	t1, 0(t0)
	# pagea's last 64 bytes and pageb's first 64: bytes 0x11 * i + 3
	la	a2, pagea
	addi	a2, a2, 2047
	addi	a2, a2, 2047
	addi	a2, a2, -62		# pagea + 4032
	li	t2, 128
	li	t0, 3
1:	sb	t0, 0(a2)
	addi	t0, t0, 0x11
	addi	a2, a2, 1
	addi	t2, t2, -1
	bnez	t2, 1b
	la	t0, pt2
	srli	t0, t0, 12
	li	t1, 8 << 60
	or	t0, t0, t1
	csrw	satp, t0
	sfence.vma
	li	t0, 3 << 11
	csrc	mstatus, t0
	li	t0, 1 << 11
	csrs	mstatus, t0
	la	t0, s_start
	csrw	mepc, t0
	mret

s_start:
	la	s7, pt0
	addi	s7, s7, 8
	la	s8, pageb
	srli	s8, s8, 12
	slli	s8, s8, 10
	ori	s8, s8, 0xc7
	#---------------- 1: vlseg3e8.v faults at segment 5
	li	t0, -1
	vsetvli	t1, x0, e8, m1, ta, ma
	vmv.v.x	v8, t0
	vmv.v.x	v9, t0
	vmv.v.x	v10, t0
	vsetivli	t0, 16, e8, m1, ta, ma
	mv	s6, s8
	li	a4, 0x40000ff0
	vlseg3e8.v	v8, (a4)
	li	t1, 1
	bne	s5, t1, fail1
	li	t1, 13
	bne	s3, t1, fail1
	li	t1, 0x40001000
	bne	s4, t1, fail1
	li	t1, 5
	bne	s9, t1, fail1
	li	s5, 0
	sd	x0, 0(s7)		# unmap pageb again
	sfence.vma
	#---------------- 2: vsseg3e8.v faults at segment 4, field 1
	mv	s6, s8
	li	a4, 0x40000ff3
	vsseg3e8.v	v8, (a4)
	li	t1, 1
	bne	s5, t1, fail2
	li	t1, 15
	bne	s3, t1, fail2
	li	t1, 0x40001000
	bne	s4, t1, fail2
	li	t1, 4
	bne	s9, t1, fail2
	li	s5, 0
	sd	x0, 0(s7)
	sfence.vma
	#---------------- 3: vlseg2e16ff.v trims vl to 2
	vsetivli	t0, 8, e16, m1, ta, ma
	li	a4, 0x40000ff8
	vlseg2e16ff.v	v12, (a4)
	bnez	s5, fail3
	csrr	t1, vl
	li	t2, 2
	bne	t1, t2, fail3
	#---------------- 4: vlseg4e8ff.v from the unmapped page: segment 0 faults
	vsetivli	t0, 16, e8, m1, ta, ma
	li	a4, 0x40001000
	vlseg4e8ff.v	v16, (a4)
	li	t1, 1
	bne	s5, t1, fail4
	li	t1, 13
	bne	s3, t1, fail4
	bne	s4, a4, fail4
	csrr	t1, vl
	li	t2, 16
	bne	t1, t2, fail4
	li	s5, 0
	#---------------- 5: vlseg5e8.v, segment 0's field 3 faults
	vsetivli	t0, 8, e8, m1, ta, ma
	mv	s6, s8
	li	a4, 0x40000ffd
	vlseg5e8.v	v20, (a4)
	li	t1, 1
	bne	s5, t1, fail5
	bnez	s9, fail5
	li	s5, 0
	sd	x0, 0(s7)
	sfence.vma
	#---------------- 6: vlseg2e8.v at EMUL 4 faults at segment 37 (chunk 2), field 1
	vsetvli	t0, x0, e8, m4, ta, ma
	mv	s6, s8
	li	a4, 0x40000fb5
	vlseg2e8.v	v8, (a4)
	li	t1, 1
	bne	s5, t1, fail6
	li	t1, 13
	bne	s3, t1, fail6
	li	t1, 0x40001000
	bne	s4, t1, fail6
	li	t1, 37
	bne	s9, t1, fail6
	li	s5, 0
	sd	x0, 0(s7)
	sfence.vma
	#---------------- 7: vsseg2e8.v at EMUL 4 faults at segment 26 (chunk 1), field 1
	mv	s6, s8
	li	a4, 0x40000fcb
	vsseg2e8.v	v8, (a4)
	li	t1, 1
	bne	s5, t1, fail7
	li	t1, 15
	bne	s3, t1, fail7
	li	t1, 0x40001000
	bne	s4, t1, fail7
	li	t1, 26
	bne	s9, t1, fail7
	li	a0, 1
	ecall
fail1:	li	a0, 3
	ecall
fail2:	li	a0, 5
	ecall
fail3:	li	a0, 7
	ecall
fail4:	li	a0, 9
	ecall
fail5:	li	a0, 11
	ecall
fail6:	li	a0, 13
	ecall
fail7:	li	a0, 15
	ecall

	.align 2
trap_handler:
	csrr	s3, mcause
	csrr	s4, mtval
	li	t6, 9			# environment call from S
	beq	s3, t6, done_m
	addi	s5, s5, 1
	beqz	s6, 1f
	csrr	s9, VSTART
	sd	s6, 0(s7)
	sfence.vma
	li	s6, 0
	mret
1:	csrr	t6, mepc
	addi	t6, t6, 4
	csrw	mepc, t6
	mret
done_m:
	la	t0, tohost
	sd	a0, 0(t0)
9:	j	9b

	.section .tohost,"aw",@progbits
	.align 6
	.globl tohost
tohost:	.dword 0
	.globl fromhost
fromhost:
	.dword 0

	.section .data
	.align 12
pt2:	.zero 4096
pt1:	.zero 4096
pt0:	.zero 4096
pagea:	.zero 4096
pageb:	.zero 4096
