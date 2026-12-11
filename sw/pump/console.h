/* UART0 command line (115200 8N1): `help` lists the commands. */
#ifndef PUMP_CONSOLE_H
#define PUMP_CONSOLE_H

void console_poll(void);   /* read typed characters; run a command on Enter */

#endif
