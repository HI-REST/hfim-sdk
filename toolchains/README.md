# sdk/toolchains

Per-host symlinks to cross-compilers, referenced by logical name so a
campaign never carries an absolute path.

A campaign selects a toolchain by name, and hfim-core passes it to
`build.sh` as an argument (by hand, pass `--toolchain <name>`):

```yaml
build_toolchain: xpack-riscv-none-elf
build_optflag: Og
```

`sdk/build.sh --toolchain <name>` resolves that name in order:

1. `sdk/toolchains/<name>` if it is a symlink/file pointing straight at a `gcc`
2. `sdk/toolchains/<name>/bin/*-gcc` if `<name>` is a linked toolchain dir
3. `<name>` on `$PATH`

Create the link once per host (the link target IS host-specific, the benchmark
is not). Example, the xpack RISC-V baremetal gcc that SOFIA uses:

```bash
ln -sf /path/to/xpack/riscv-none-elf-gcc-12.1.0-2/bin/riscv-none-elf-gcc \
    sdk/toolchains/xpack-riscv-none-elf
```

The symlinks themselves are not committed (they point at host paths); only this
README is tracked. Re-create the links on each machine that needs them.
