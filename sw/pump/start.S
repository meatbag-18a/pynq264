/* sw/pump startup: vector table at the load/entry address (0x04000000, see pump.ld), CPU1
 * parked, MMU/caches off and invalidated, per-mode stacks, VFP/NEON on, BSS cleared, then
 * main(). Entered in SVC (or any privileged) mode with the MMU off, from JTAG (jtag/pump.tcl)
 * or from U-Boot SPL. The MMU, L1 and L2 come on in C (cache.c).
 */
	.syntax unified
	.arm

	.equ	MODE_FIQ, 0x11
	.equ	MODE_IRQ, 0x12
	.equ	MODE_SVC, 0x13
	.equ	MODE_ABT, 0x17
	.equ	MODE_UND, 0x1B
	.equ	I_F_BITS, 0xC0

	.section .text.vectors, "ax"
	.global	_start
	.global	vectors
_start:
vectors:
	ldr	pc, =reset
	ldr	pc, =exc_und
	ldr	pc, =exc_svc
	ldr	pc, =exc_pabt
	ldr	pc, =exc_dabt
	b	.			@ reserved
	ldr	pc, =irq_entry
	ldr	pc, =exc_fiq
	.ltorg

	.text
reset:
	cpsid	if
	/* CPU1 (MPIDR.Aff0 != 0) never runs pump: park it */
	mrc	p15, 0, r0, c0, c0, 5
	ands	r0, r0, #3
	bne	park

	/* SVC mode, IRQ/FIQ masked */
	msr	cpsr_c, #(MODE_SVC | I_F_BITS)

	/* MMU, D-cache, I-cache, branch prediction off; alignment checks off; low vectors via VBAR.
	 * JTAG's cpu_clean already did this, the SPL leaves them off; being sure costs nothing. */
	mrc	p15, 0, r0, c1, c0, 0
	bic	r0, r0, #(1 << 0)		@ M
	bic	r0, r0, #(1 << 1)		@ A
	bic	r0, r0, #(1 << 2)		@ C
	bic	r0, r0, #(1 << 11)		@ Z
	bic	r0, r0, #(1 << 12)		@ I
	bic	r0, r0, #(1 << 13)		@ V
	mcr	p15, 0, r0, c1, c0, 0
	isb

	/* Invalidate I-cache, branch predictor, TLBs */
	mov	r0, #0
	mcr	p15, 0, r0, c7, c5, 0		@ ICIALLU
	mcr	p15, 0, r0, c7, c5, 6		@ BPIALL
	mcr	p15, 0, r0, c8, c7, 0		@ TLBIALL
	dsb
	isb

	/* Invalidate (not clean) the L1 D-cache by set/way before anything is written: the
	 * loader wrote our image straight to DDR. Cortex-A9 L1 D: 4 ways, 256 sets, 32 B lines:
	 * way in [31:30], set in [12:5]. */
	mov	r1, #0				@ way
1:	mov	r2, #0				@ set
2:	orr	r3, r1, r2
	mcr	p15, 0, r3, c7, c6, 2		@ DCISW
	add	r2, r2, #(1 << 5)
	cmp	r2, #(256 << 5)
	bne	2b
	adds	r1, r1, #(1 << 30)
	bne	1b
	dsb

	/* Vector base */
	ldr	r0, =vectors
	mcr	p15, 0, r0, c12, c0, 0		@ VBAR
	isb

	/* Stacks: one per exception mode; IRQs run on the SVC stack (irq_entry). */
	msr	cpsr_c, #(MODE_FIQ | I_F_BITS)
	ldr	sp, =__stack_fiq_top
	msr	cpsr_c, #(MODE_IRQ | I_F_BITS)
	ldr	sp, =__stack_irq_top
	msr	cpsr_c, #(MODE_ABT | I_F_BITS)
	ldr	sp, =__stack_abt_top
	msr	cpsr_c, #(MODE_UND | I_F_BITS)
	ldr	sp, =__stack_und_top
	msr	cpsr_c, #(MODE_SVC | I_F_BITS)
	ldr	sp, =__stack_svc_top

	/* VFP/NEON: CP10/CP11 full access, then FPEXC.EN. Before any C: GCC may use NEON. */
	mrc	p15, 0, r0, c1, c0, 2		@ CPACR
	orr	r0, r0, #(0xF << 20)
	mcr	p15, 0, r0, c1, c0, 2
	isb
	mov	r0, #(1 << 30)
	vmsr	fpexc, r0

	/* Clear BSS (8-byte aligned in pump.ld) */
	ldr	r0, =__bss_start
	ldr	r1, =__bss_end
	mov	r2, #0
	mov	r3, #0
3:	cmp	r0, r1
	strdlo	r2, r3, [r0], #8
	blo	3b

	bl	main
4:	wfi
	b	4b

park:	wfe
	b	park

/* IRQ: handled on the SVC stack so C code may nest calls freely; not re-entrant (IRQs stay
 * masked until the return). Saves the caller-saved core and VFP registers. */
irq_entry:
	sub	lr, lr, #4
	srsdb	sp!, #MODE_SVC			@ lr_irq, spsr_irq -> SVC stack
	cps	#MODE_SVC
	push	{r0-r3, r12, lr}
	and	r1, sp, #4			@ 8-byte align the stack for AAPCS
	sub	sp, sp, r1
	push	{r1, r2}
	vmrs	r2, fpscr
	vpush	{d0-d7}
	vpush	{d16-d31}
	push	{r2, r3}
	bl	irq_dispatch
	pop	{r2, r3}
	vpop	{d16-d31}
	vpop	{d0-d7}
	vmsr	fpscr, r2
	pop	{r1, r2}
	add	sp, sp, r1
	pop	{r0-r3, r12, lr}
	rfeia	sp!

/* Other exceptions: dump and stop (fault_report in main.c never returns). r1 points at
 * the saved r0-r12 and the exception lr. */
	.macro	FAULT n
	push	{r0-r12, lr}
	mov	r0, #\n
	mov	r1, sp
	mrs	r2, spsr
	bl	fault_report
	b	.
	.endm
exc_und:	FAULT 1
exc_svc:	FAULT 2
exc_pabt:	FAULT 3
exc_dabt:	FAULT 4
exc_fiq:	FAULT 5

	.ltorg
