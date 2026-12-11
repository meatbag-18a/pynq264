/* Entry for memtest.c: SVC mode, IRQ/FIQ masked, stack in OCM, then memtest_main. */
	.section .text.start, "ax"
	.global _start
	.arm
_start:
	cpsid	if
	mrs	r0, cpsr
	bic	r0, r0, #0x1F
	orr	r0, r0, #0x13		@ SVC
	msr	cpsr_c, r0
	ldr	sp, =__stack_top
	bl	memtest_main
1:	wfe
	b	1b
