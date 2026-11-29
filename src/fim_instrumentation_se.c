/* SPDX-FileCopyrightText: 2026 HI-REST and the HFIM contributors */
/* SPDX-License-Identifier: MIT */

/*
 * fim_instrumentation_se.c
 * ------------------------
 * gem5 SE-mode stubs for fim_init() / fim_breakpoint() / fim_exit().
 *
 * In QEMU bare-metal mode, fim_init/fim_exit are noinline markers that the
 * FIM framework uses as GDB breakpoint anchors. In gem5 SE-mode there is
 * no GDB; the FIMController SimObject triggers on a fixed instruction
 * count instead. So the markers don't need to do anything special -
 * they just need to be linkable and fim_exit() must actually terminate
 * the process so gem5 exits cleanly.
 *
 * Built into the gem5-se ELF variant by sdk/build.sh when --target gem5-se.
 */

#include <stdlib.h>
#include <unistd.h>
#include "hfim.h"

__attribute__((noinline)) void fim_init(void) {
    /* gem5 FIMController watches CPU commit count, not symbol breakpoints.
     * Keep the function noinline so it shows up in the symbol table for
     * post-hoc debugging (e.g. mapping injection_id back to PC), but no
     * IO/CSR side effect - gem5 SE forbids it anyway. */
    asm volatile("" ::: "memory");
}

__attribute__((noinline)) void fim_breakpoint(void) {
    /* The punctual injection point of hfim.h, as on bare metal: a fixed
     * PC in the code under test, kept in the symbol table by noinline.
     * The same 0xF1000003 marker store gives it a body the compiler
     * cannot drop; it is an ordinary stack write, legal in SE's user mode. */
    volatile unsigned int marker = 0xF1000003u;
    (void)marker;
    asm volatile("" ::: "memory");
}

__attribute__((noinline, noreturn)) void fim_exit(int code) {
    /* Raw _exit() syscall - bypasses libc atexit() handlers that crash
     * gem5 v23.0.1.0's SE-mode stats finalisation (validated 2026-05-18
     * via vanilla gem5 SE smoke). exit() runs atexit chain → glibc
     * cleanup → segfault inside Py_FinalizeEx. _exit() goes straight to
     * exit_group syscall which gem5 SE handles cleanly. */
    _exit(code);
}
