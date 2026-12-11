/* memtest: runs from the OCM block that is always mapped high (0xFFFF0000-0xFFFFFFFF).
 * Code and data below 0xFFFFA000, stack down from 0xFFFFC000, results at 0xFFFFC000.
 * The boot ROM's park loop for the cores lives near 0xFFFFFE00: stay below it. */
ENTRY(_start)
MEMORY { OCM (rwx) : ORIGIN = 0xFFFF0000, LENGTH = 0xA000 }
SECTIONS {
	.text : { *(.text.start) *(.text*) *(.rodata*) } > OCM
	.data : { *(.data*) } > OCM
	.bss  : { *(.bss*) *(COMMON) } > OCM
	__stack_top = 0xFFFFC000;
}
