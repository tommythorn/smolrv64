# vxrm.S -- directed test: a write of vxrm (or vcsr) is seen by the fixed-point op right behind it.
# A CSR op does not drain, and the vector unit reads vxrm as the op executes, so the write refetches
# what follows it, as one of frm does (csr_file do_ctxw). 0x35 >> 3 is 6.625: round-to-nearest-up
# (vxrm 0) gives 7 and round-down (vxrm 2) gives 6. Every write changes the mode and the shift sits
# right behind it; 64 passes, so the frontend delivers the loop warm.
#
#   1  vxrm 0: 7
#   2  vxrm 2: 6
#   3  vcsr with vxrm 0: 7
#   4  vcsr with vxrm 2 (and vxsat 0): 6
#
#   tohost = 1 PASS, else FAIL with test# = tohost>>1

	.option	arch, +v
#define VXRM 0x00a
#define VCSR 0x00f

	.section .text.init,"ax",@progbits
	.globl _start
_start:
	li	t0, 1 << 9		# VS Initial
	csrs	mstatus, t0
	vsetivli x0, 1, e32, m1, ta, ma
	li	t0, 0x35
	vmv.v.x	v2, t0
	li	s1, 64
loop:
	csrwi	VXRM, 0
	vssrl.vi v1, v2, 3
	vmv.x.s	t1, v1
	li	t2, 7
	bne	t1, t2, fail1
	csrwi	VXRM, 2
	vssrl.vi v1, v2, 3
	vmv.x.s	t1, v1
	li	t2, 6
	bne	t1, t2, fail2
	csrwi	VCSR, 0
	vssrl.vi v1, v2, 3
	vmv.x.s	t1, v1
	li	t2, 7
	bne	t1, t2, fail3
	csrwi	VCSR, 4
	vssrl.vi v1, v2, 3
	vmv.x.s	t1, v1
	li	t2, 6
	bne	t1, t2, fail4
	addi	s1, s1, -1
	bnez	s1, loop

	li	a0, 1
	j	done
fail1:	li	a0, 3
	j	done
fail2:	li	a0, 5
	j	done
fail3:	li	a0, 7
	j	done
fail4:	li	a0, 9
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
