#!/usr/bin/env python3
"""Emit Simmerv's vector differential tests (tests/vector/gen_vtest.py, its TESTS list) as one
bare-metal image per test for the core's lockstep, which compares every vector register a uop
writes, every store and every x-register result against Simmerv: no transcript is printed. After
the instruction under test, vl, vtype, fflags, vxsat and vstart are read into registers (the
lockstep compares them); a trap is counted and skipped, its mcause read into a register.

Usage: vtest-gen.py <out dir>      (SIMMERV: Simmerv's tree, default ~/simmerv)
Writes <out dir>/t<n>.S, one a test, and <out dir>/index.txt: "<n> <instruction>".
"""
import os, sys, importlib.util

simmerv = os.environ.get("SIMMERV", os.path.expanduser("~/simmerv"))
spec = importlib.util.spec_from_file_location("gen_vtest", os.path.join(simmerv, "tests/vector/gen_vtest.py"))
gv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gv)

PRO = r"""	.option	nopic
	.section .text.init,"ax",@progbits
	.globl	_start
_start:
	li	t0, (3 << 13) | (3 << 9)	# FS and VS Dirty
	csrs	mstatus, t0
	csrwi	fcsr, 0
	la	sp, stack_top
	la	t0, trap_handler
	csrw	mtvec, t0
	li	s11, 0
	call	init_data
"""
EPI = r"""	csrr	t3, vl
	csrr	t4, vtype
	csrr	t5, fflags
	csrr	t6, vxsat
	csrr	s1, vstart
	li	a0, 1
	la	t0, tohost
	sd	a0, 0(t0)
1:	j	1b

	.balign 4
trap_handler:
	addi	s11, s11, 1
	csrr	s10, mcause
	csrr	s9, mepc
	addi	s9, s9, 4
	csrw	mepc, s9
	mret

init_data:
	la	a0, vdata
	li	a1, 2048
	li	t0, 0x12345678
1:	slliw	t1, t0, 13
	xor	t0, t0, t1
	sext.w	t0, t0
	srliw	t1, t0, 17
	xor	t0, t0, t1
	sext.w	t0, t0
	slliw	t1, t0, 5
	xor	t0, t0, t1
	sext.w	t0, t0
	sw	t0, 0(a0)
	addi	a0, a0, 4
	addi	a1, a1, -4
	bnez	a1, 1b
	ret

setup:
	la	t0, vdata
	vl8re8.v v0, (t0)
	addi	t0, t0, 128
	vl8re8.v v8, (t0)
	addi	t0, t0, 128
	vl8re8.v v16, (t0)
	addi	t0, t0, 128
	vl8re8.v v24, (t0)
	la	t0, vdata
	la	t1, scratch
	li	t2, 4096
1:	ld	t3, 0(t0)
	sd	t3, 0(t1)
	addi	t0, t0, 8
	addi	t1, t1, 8
	addi	t2, t2, -8
	bnez	t2, 1b
	csrwi	fflags, 0
	csrwi	vxsat, 0
	csrwi	vstart, 0
	csrwi	frm, 0
	li	a2, 0x35
	la	t0, vdata
	fld	ft0, 32(t0)
	la	a0, scratch
	addi	a1, a0, 64
	ret

	.section .tohost,"aw",@progbits
	.align 6
	.globl tohost
tohost:	.dword 0
	.globl fromhost
fromhost:
	.dword 0

	.section .data
	.balign 64
vdata:	.space	4096
	.balign 64
scratch:
	.space	8192
	.balign 64
	.space	4096
stack_top:
"""

out = sys.argv[1]
os.makedirs(out, exist_ok=True)
with open(os.path.join(out, "index.txt"), "w") as idx:
    for n, (sew, lmul, avl, vxrm, prep, insn) in enumerate(gv.TESTS):
        body = [PRO, "\tcall\tsetup", f"\tcsrwi\tvxrm, {vxrm}", f"\tli\tt0, {avl}"]
        if not insn.startswith("vset"):
            body.append(f"\tvsetvli\tt1, t0, e{sew}, {lmul}, ta, ma")
        body += [f"\t{p}" for p in prep] + [f"\t{insn}", EPI]
        open(os.path.join(out, f"t{n}.S"), "w").write("\n".join(body))
        idx.write(f"{n} {insn.splitlines()[-1].strip()} (e{sew} {lmul} avl {avl})\n")
print(len(gv.TESTS))
