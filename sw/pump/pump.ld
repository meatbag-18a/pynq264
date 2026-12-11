/* sw/pump: runs from DDR at 0x04000000 (= U-Boot's CONFIG_TEXT_BASE and CONFIG_SYS_UBOOT_START
 * for xilinx_zynq_virt_defconfig). That is where the Zynq SPL jumps when it "boots from RAM"
 * in JTAG mode, and where it puts a raw/FIT "U-Boot" payload from SD, so pump.bin can stand in
 * for U-Boot proper on either path; JTAG loads it there too (jtag/pump.tcl). README.md has the
 * full memory map.
 *
 * Code, data, BSS, stacks and the MMU table stay below 0x05000000 (16 MB); 0x10000000 is
 * U-Boot's FIT/bitstream staging area (CONFIG_SPL_LOAD_FIT_ADDRESS, boot/uboot.fragment).
 */
ENTRY(_start)
MEMORY { DDR (rwx) : ORIGIN = 0x04000000, LENGTH = 16M }
SECTIONS {
	.text : {
		KEEP(*(.text.vectors))
		*(.text .text.*)
	} > DDR
	.rodata : ALIGN(8) { *(.rodata .rodata.*) } > DDR
	.ARM.exidx : { *(.ARM.exidx*) } > DDR
	.data : ALIGN(8) { *(.data .data.*) } > DDR
	.bss (NOLOAD) : ALIGN(8) {
		__bss_start = .;
		*(.bss .bss.*) *(COMMON)
		. = ALIGN(8);
		__bss_end = .;
	} > DDR
	/* First-level translation table: 4096 x 1 MB sections, 16 KB aligned (filled by cache.c) */
	.ttb (NOLOAD) : ALIGN(16384) { __ttb = .; . += 16384; } > DDR
	.stacks (NOLOAD) : ALIGN(64) {
		. += 64K; __stack_svc_top = .;     /* main + IRQ handlers */
		. += 1K;  __stack_irq_top = .;     /* only the IRQ entry's srs/cps */
		. += 1K;  __stack_fiq_top = .;
		. += 2K;  __stack_abt_top = .;
		. += 2K;  __stack_und_top = .;
	} > DDR
	__image_end = .;
}
