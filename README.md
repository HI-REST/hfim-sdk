# hfim-sdk

Turns a benchmark's C source into an ELF that HFIM can inject faults
into. Two things live here, and nothing else does.

**The injection contract.** `hfim.h` declares `fim_init()` and
`fim_exit()`. A benchmark calls the first where the measured work begins
and the second where it ends; between them is the window a fault can
land in, and at `fim_exit` the framework reads the observable state.
Both are compiled non-inline so they keep stable addresses in the symbol
table for a debugger to break on. The implementation handles the
shutdown mechanism per architecture, so a benchmark never has to know
whether it is on RISC-V or AArch64.

**The build script.** `build.sh` compiles a benchmark directory against
that contract and produces `build/<name>_<arch>.elf`.

    hfim-sdk/build.sh benchmarks/fibonacci
    hfim-sdk/build.sh benchmarks/fibonacci --target gem5-se

What is deliberately absent is the boot layer: `start.S`, the linker
script, the UART driver. Those name a specific machine, where its RAM
begins and where its serial port is, so they belong to the platform and
travel with the template. This repository is board-agnostic, which is
what lets one copy serve every board.

## Where the startup comes from

For a bare-metal target the script needs boot code. It looks, in order,
at `--startup <dir>`, then `HFIM_STARTUP`, then `startup/<arch>` in the
repository holding the benchmark. Run it from inside a template and the
third case applies with nothing to configure.

`--target gem5-se` needs none of it: gem5's system-emulation mode loads
the ELF and emulates Linux syscalls, so there is no machine to bring up.

## Targets and toolchains

| Target | Produces | Needs |
|---|---|---|
| `qemu-bare` (default) | a freestanding ELF that boots on the bare machine | a bare-metal cross compiler, `riscv64-unknown-elf-gcc` |
| `gem5-se` | an ordinary static Linux userspace ELF | a Linux cross compiler, `riscv64-linux-gnu-gcc` |

Both toolchains ship inside the
[hfim-sim-qemu](https://github.com/HI-REST/hfim-sim-qemu) image, so a
build inside that container needs nothing installed on the host. A
benchmark can pin its own compiler with `build_toolchain` in `fim.yaml`,
resolved through `toolchains/`, so a campaign never records an absolute
path.

## Provenance

Each ELF is stamped with the commit, branch and dirty flag of the
repository the *benchmark* lives in, not of this one. What a result must
be traceable to is the source that produced it, which is the campaign
fork.
