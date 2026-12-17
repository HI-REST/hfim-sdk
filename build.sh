#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 HI-REST and the HFIM contributors
# SPDX-License-Identifier: MIT
# HFIM SDK build - compiles a benchmark into an injectable ELF
#
# Usage:
#   ./build.sh <benchmark_dir> [--arch riscv64|riscv32|aarch64] [--target qemu-bare|gem5-se]
#              [--startup <dir>] [--optflag <level>] [--runtime <name>]
#              [--toolchain <name>] [--cc <compiler>] [--git-dirty true|false]
#              [--settings-given] [--print-settings]
#
# --optflag, --runtime and --toolchain are the Build Settings, and they come
# from the arguments only: a setting not given takes its default (O1,
# nostdlib, the usual compiler names on PATH). The benchmark's fim.yaml is
# never read; what a benchmark is built with is the campaign's to say, and
# hfim passes it as arguments. Run by hand, the environment (OPTFLAG,
# RISCV_CC, AARCH64_CC, HFIM_STARTUP) still overrides them.
#
# --settings-given makes the build a function of its arguments alone, the
# way hfim runs it: no environment, and --optflag, --runtime and (for
# qemu-bare) --startup must be given. --cc names the compiler; hfim
# passes the one its Build Record fingerprints.
# --print-settings prints the settings in effect and exits without
# compiling (no compiler needed).
#
# For C projects:   detects *.c / *.s / *.S files, links with SDK startup + fim_instrumentation.c
# For Rust projects: detects Cargo.toml, builds with cargo + target spec
#
# Output: <benchmark_dir>/build/<name>_<arch>.elf, and beside it
#         <name>_<arch>.elf.build.json with the build time and git state.
#
# A C build is reproducible: the same sources, settings and compiler give
# the same ELF bytes in any directory, at any time. Nothing time- or
# VCS-dependent goes into the ELF; that is what the .build.json is for.
#
set -euo pipefail

SDK_DIR="$(cd "$(dirname "$0")" && pwd)"

# The compiler's messages, the order `sort` gives the build hash, and any
# time the toolchain formats must not depend on who runs the build.
export LC_ALL=C TZ=UTC

# Defaults
ARCH="riscv64"
TARGET="qemu-bare"   # qemu-bare = bare-metal QEMU virt | gem5-se = gem5 SE-mode Linux userspace
BENCHMARK_DIR=""
STARTUP_DIR_OPT=""
# Build Settings. Precedence, highest first:
#   optimisation level: OPTFLAG env > --optflag > O1
#   toolchain:          --cc > RISCV_CC / AARCH64_CC env > --toolchain
#                       > the usual compiler names on PATH
#   runtime:            --runtime > nostdlib
# The environment is the operator's explicit override, so it stays on top;
# hfim records OPTFLAG as a Build Input for the same reason. Matching an
# external simulator's build (e.g. -Og to reproduce SOFIA's xpack build for
# cross-sim parity) only changes the compile; FIM is binary-agnostic and the
# injection path is unaffected.
if [ -n "${OPTFLAG:-}" ]; then OPTFLAG_ENV_SET=1; fi
OPTFLAG="${OPTFLAG:-O1}"
OPT_ARG=""
RUNTIME_ARG=""
TOOLCHAIN_ARG=""
CC_ARG=""
GIT_DIRTY_ARG=""
SETTINGS_GIVEN=""
PRINT_SETTINGS=""

# Parse args
while [[ $# -gt 0 ]]; do
    case "$1" in
        --arch) ARCH="$2"; shift 2 ;;
        --target) TARGET="$2"; shift 2 ;;
        --startup) STARTUP_DIR_OPT="$2"; shift 2 ;;
        --optflag) OPT_ARG="$2"; shift 2 ;;
        --runtime) RUNTIME_ARG="$2"; shift 2 ;;
        --toolchain) TOOLCHAIN_ARG="$2"; shift 2 ;;
        --cc) CC_ARG="$2"; shift 2 ;;
        --git-dirty) GIT_DIRTY_ARG="$2"; shift 2 ;;
        --settings-given) SETTINGS_GIVEN=1; shift ;;
        --print-settings) PRINT_SETTINGS=1; shift ;;
        -h|--help)
            echo "Usage: $0 <benchmark_dir> [--arch riscv64|riscv32|aarch64] [--target qemu-bare|gem5-se] [--startup <dir>]"
            echo "                   [--optflag <level>] [--runtime nostdlib|newlib|zephyr] [--toolchain <name>]"
            echo "                   [--cc <compiler>] [--git-dirty true|false] [--settings-given] [--print-settings]"
            exit 0 ;;
        *) BENCHMARK_DIR="$1"; shift ;;
    esac
done

if [ -z "$BENCHMARK_DIR" ]; then
    echo "Error: specify benchmark directory"
    echo "Usage: $0 <benchmark_dir> [--arch riscv64|riscv32|aarch64]"
    exit 1
fi

# --settings-given: the arguments are the whole input. The environment may
# not change the build, and a setting left out is an error rather than a
# default this script picks.
if [ -n "$SETTINGS_GIVEN" ]; then
    unset OPTFLAG_ENV_SET RISCV_CC AARCH64_CC HFIM_STARTUP
    MISSING=()
    [ -z "$OPT_ARG" ] && MISSING+=(--optflag)
    [ -z "$RUNTIME_ARG" ] && MISSING+=(--runtime)
    if [ "$TARGET" = "qemu-bare" ] && [ -z "$STARTUP_DIR_OPT" ] && [ "$RUNTIME_ARG" != "zephyr" ]; then
        MISSING+=(--startup)
    fi
    if [ ${#MISSING[@]} -gt 0 ]; then
        echo "Error: --settings-given needs ${MISSING[*]}" >&2
        exit 2
    fi
    OPTFLAG="$OPT_ARG"
fi
# --cc names the compiler, over RISCV_CC / AARCH64_CC and any toolchain name.
if [ -n "$CC_ARG" ]; then
    if [ "$ARCH" = "aarch64" ]; then AARCH64_CC="$CC_ARG"; else RISCV_CC="$CC_ARG"; fi
fi

# Resolve paths
BENCHMARK_DIR="$(cd "$BENCHMARK_DIR" && pwd)"
NAME="$(basename "$BENCHMARK_DIR")"
BUILD_DIR="${BENCHMARK_DIR}/build"
mkdir -p "$BUILD_DIR"

# The repository the benchmark sits in: the nearest directory holding
# hfim.yaml, as hfim finds it, else ../.. of the benchmarks/<name>
# layout. Debug information names source files relative to it.
_repo_root() {  # _repo_root <benchmark_dir> -> prints the repository root
    local d="$1"
    while :; do
        if [ -f "$d/hfim.yaml" ]; then printf '%s' "$d"; return 0; fi
        [ "$d" = "/" ] && break
        d="$(dirname "$d")"
    done
    cd "$1/../.." && pwd
}
REPO_ROOT="$(_repo_root "$BENCHMARK_DIR")"

# Build Settings come from the arguments; see the precedence above. A
# setting a benchmark needs (e.g. SOFIA's xpack -Og for cross-sim parity)
# is stated by its campaign, and hfim passes it here as an argument.
# The settings in effect are part of the rebuild hash, so changing any of
# them retriggers a rebuild.

# Resolve a --toolchain name to an executable gcc, so a campaign names a
# toolchain and never records its absolute path. Lookup order:
#   1. sdk/toolchains/<name>            (a symlink to the real gcc binary)
#   2. sdk/toolchains/<name>/bin/<name>-gcc OR <name>/bin/*-gcc (linked dir)
#   3. <name> already on PATH
# The sdk/toolchains/ folder holds per-host symlinks (created once, outside
# the benchmark) so a benchmark only names the toolchain, never its location.
_resolve_toolchain() {  # _resolve_toolchain <name> -> prints gcc path or empty
    local name="$1" tdir="${SDK_DIR}/toolchains" cand
    [ -z "$name" ] && return 0
    if [ -e "${tdir}/${name}" ] && [ ! -d "${tdir}/${name}" ]; then
        printf '%s' "${tdir}/${name}"; return 0
    fi
    if [ -d "${tdir}/${name}" ]; then
        cand=$(find "${tdir}/${name}/bin" -maxdepth 1 -name '*-gcc' 2>/dev/null | head -1)
        [ -n "$cand" ] && { printf '%s' "$cand"; return 0; }
    fi
    command -v "$name" 2>/dev/null
}

# Build runtime: how the binary starts and whether libc is linked.
#   nostdlib (default) -> FIM's own start.S + link.ld, -nostdlib -ffreestanding.
#   newlib             -> newlib crt0 (_start) + libc, via crt_shim + link_newlib.ld.
# The newlib path exists for cross-sim parity with simulators that link newlib
# (e.g. SOFIA/OVPSim): same crt0/__libc_init_array startup and same libc mem*/
# str* routines, so the binary diverges from SOFIA only in codegen, not runtime.
BUILD_RUNTIME="nostdlib"

# For build_runtime: newlib, locate the toolchain's crt0.o for the ABI actually
# in use. Ask the compiler itself (-print-file-name resolves the active multilib),
# so we never hardcode an ABI subdir path.
_resolve_crt0() {  # _resolve_crt0 <cc> <march> <mabi> -> prints crt0.o path or empty
    local cc="$1" march="$2" mabi="$3" p
    p=$("$cc" -march="$march" -mabi="$mabi" -print-file-name=crt0.o 2>/dev/null)
    [ -n "$p" ] && [ -f "$p" ] && [ "$p" != "crt0.o" ] && printf '%s' "$p"
}

_tc_name="$TOOLCHAIN_ARG"
[ -n "$RUNTIME_ARG" ] && BUILD_RUNTIME="$RUNTIME_ARG"
if [ -n "$_tc_name" ] && [ -z "${RISCV_CC:-}" ] && [ -z "${AARCH64_CC:-}" ] \
   && [ -z "$PRINT_SETTINGS" ]; then
    # `|| true`: under set -e a failed lookup would end the script here,
    # silently, before the message below says why.
    _tc_path="$(_resolve_toolchain "$_tc_name" || true)"
    if [ -z "$_tc_path" ]; then
        echo "Error: toolchain '$_tc_name' not found in ${SDK_DIR}/toolchains/ or on PATH" >&2
        exit 1
    fi
    if [ "$ARCH" = "aarch64" ]; then AARCH64_CC="$_tc_path"; else RISCV_CC="$_tc_path"; fi
fi
if [ -n "$OPT_ARG" ] && [ -z "${OPTFLAG_ENV_SET:-}" ]; then
    OPTFLAG="$OPT_ARG"
fi
# The flag is written as -${OPTFLAG}, so `-O2` and `O2` both mean -O2.
OPTFLAG="${OPTFLAG#-}"

# ELF naming:
#   qemu-bare → <name>_<arch>.elf       (legacy, unchanged for QEMU campaigns)
#   gem5-se   → <name>_<arch>_gem5.elf  (gem5 SE-mode variant, separate output)
if [ "$TARGET" = "gem5-se" ]; then
    ELF_SUFFIX="_gem5"
else
    ELF_SUFFIX=""
fi
ELF_CHECK="${BUILD_DIR}/${NAME}_${ARCH}${ELF_SUFFIX}.elf"

# SDK paths
# The boot layer is the platform's, not the SDK's: a linker script names
# where RAM starts and start.S sets up that specific machine, so it lives
# in the template and a fork is free to change it. Resolution order:
#   1. --startup <dir>
#   2. HFIM_STARTUP
#   3. <benchmark>/../../startup/<arch>, then <benchmark>/../../startup
# gem5 SE needs none of it: the kernel loads the ELF and emulates syscalls.
_find_startup() {
    local bdir="$1" root
    if [ -n "$STARTUP_DIR_OPT" ]; then printf '%s' "$STARTUP_DIR_OPT"; return; fi
    if [ -n "${HFIM_STARTUP:-}" ]; then printf '%s' "$HFIM_STARTUP"; return; fi
    root="$(cd "$bdir/../.." 2>/dev/null && pwd)" || root=""
    if [ -n "$root" ] && [ -d "${root}/startup/${ARCH}" ]; then
        printf '%s' "${root}/startup/${ARCH}"; return
    fi
    if [ -n "$root" ] && [ -f "${root}/startup/start.S" ]; then
        printf '%s' "${root}/startup"; return
    fi
    printf '%s' "${root}/startup/${ARCH}"
}
BARE_DIR="$(_find_startup "$BENCHMARK_DIR")"
FIM_INCLUDE="${SDK_DIR}/include"
FIM_SRC="${SDK_DIR}/src/fim_instrumentation.c"
FIM_SRC_SE="${SDK_DIR}/src/fim_instrumentation_se.c"
# Freestanding mem*/str* so -nostdlib benchmarks that emit calls to memcmp/
# memcpy/memset (incl. compiler-lowered __builtin_*) link without libc.
FIM_CSTRING="${SDK_DIR}/src/c_string.c"

if [ -n "$PRINT_SETTINGS" ]; then
    if [ "$ARCH" = "aarch64" ]; then _cc_given="${AARCH64_CC:-}"; else _cc_given="${RISCV_CC:-}"; fi
    echo "arch=${ARCH}"
    echo "target=${TARGET}"
    echo "optflag=${OPTFLAG}"
    echo "runtime=${BUILD_RUNTIME}"
    echo "toolchain=${_tc_name}"
    echo "cc=${_cc_given}"
    echo "startup=$([ "$TARGET" = "gem5-se" ] || printf '%s' "$BARE_DIR")"
    exit 0
fi

# ─── Skip rebuild if nothing that decides the build changed ────────
# The sources (benchmark, startup, SDK and this script) and the Build
# Settings in effect: a build asked for at -O2 over an -O1 ELF of unchanged
# sources is not up to date. The same function computes the hash checked
# here and the one saved after a build, so the two cannot disagree.
# Every line is a content hash and a name relative to its own tree, never an
# absolute path, so the same repository hashes the same wherever it sits.
# Each part may fail (a startup without the newlib files, as aarch64's has
# none) without cutting the list short: under set -e a failing sha256sum
# used to end the group before the settings line, so the settings never
# reached the hash on such a startup.
_cc_id() {  # _cc_id <compiler>: its content hash when it resolves to a file, else the name given
    local p
    [ -z "$1" ] && return 0
    p="$(command -v "$1" 2>/dev/null || true)"
    if [ -n "$p" ] && [ -f "$p" ]; then
        sha256sum < "$p" | cut -d' ' -f1
    else
        printf '%s' "$1"
    fi
}
_build_hash() {
    { (cd "$BENCHMARK_DIR" && find . -maxdepth 2 \( -name "*.c" -o -name "*.s" -o -name "*.S" -o -name "*.rs" -o -name "*.h" -o -name "Cargo.toml" -o -name "zephyr.elf" \) \
            -exec sha256sum {} +) 2>/dev/null || true
        (cd "$BARE_DIR" && sha256sum start.S link.ld crt_shim_newlib.S link_newlib.ld) 2>/dev/null \
            | sed 's|  |  startup/|' || true
        (cd "$SDK_DIR" && sha256sum build.sh include/*.h src/*.c) 2>/dev/null \
            | sed 's|  |  hfim-sdk/|' || true
        echo "settings target=${TARGET} optflag=${OPTFLAG} runtime=${BUILD_RUNTIME} riscv_cc=$(_cc_id "${RISCV_CC:-}") aarch64_cc=$(_cc_id "${AARCH64_CC:-}")"
    } | sort | sha256sum | cut -d' ' -f1
}
HASH_FILE="${BUILD_DIR}/.build_hash_${ARCH}"
if [ -f "$ELF_CHECK" ] && [ -f "$HASH_FILE" ]; then
    CURRENT_HASH=$(_build_hash)
    SAVED_HASH=$(cat "$HASH_FILE" 2>/dev/null)
    if [ "$CURRENT_HASH" = "$SAVED_HASH" ]; then
        echo "Up to date: ${NAME}_${ARCH}.elf (no source changes)"
        # Still show symbols
        echo ""
        echo "Symbols:"
        nm "$ELF_CHECK" 2>/dev/null | grep -E "fim_init|fim_exit|main|_start" | head -5
        echo ""
        echo "Size: $(wc -c < "$ELF_CHECK") bytes"
        exit 0
    fi
fi

# --no-warn-rwx-segments only silences a warning on newer binutils; older
# linkers (e.g. the xpack riscv-none-elf 12.1 toolchain SOFIA uses) reject it
# outright. Emit it only when the active linker accepts it.
_rwx_flag() {
    local cc="$1"
    if echo 'int main(){return 0;}' | "$cc" -nostdlib -Wl,--no-warn-rwx-segments \
        -x c - -o /dev/null &>/dev/null; then
        printf -- '-Wl,--no-warn-rwx-segments'
    fi
}

# Arch-specific compiler settings
case "$ARCH" in
    riscv64)
        # --cc / RISCV_CC, then the usual names on PATH, in the order
        # hfim looks for them (Debian and Ubuntu ship the cross
        # compiler as riscv64-linux-gnu-gcc; -nostdlib builds run on it).
        if [ -n "${RISCV_CC:-}" ]; then
            CC="$RISCV_CC"
        elif command -v riscv64-unknown-elf-gcc &>/dev/null; then
            CC="riscv64-unknown-elf-gcc"
        elif command -v riscv64-unknown-linux-gnu-gcc &>/dev/null; then
            CC="riscv64-unknown-linux-gnu-gcc"
        elif command -v riscv64-linux-gnu-gcc &>/dev/null; then
            CC="riscv64-linux-gnu-gcc"
        elif [ -z "${HFIM_SDK_IN_CONTAINER:-}" ] && command -v docker &>/dev/null \
             && docker image inspect hfim-sim-qemu:latest &>/dev/null; then
            # No cross-compiler on the host, but the QEMU package image carries
            # one (it needs it for its own gem5/qemu-bare builds). Re-run this
            # exact invocation inside that image instead of failing - this is
            # the manual `docker run -v "$PWD:/w" hfim-sim-qemu ... build.sh`
            # recipe from the install guide, done automatically so a reader
            # never has to know it exists. HFIM_SDK_IN_CONTAINER guards against
            # infinite re-entry if that image somehow also lacks the compiler.
            echo "no RISC-V GCC on PATH; building inside hfim-sim-qemu instead"
            # The settings resolved here go in as arguments: the container
            # sees neither this shell's OPTFLAG nor the --optflag/--runtime
            # given to it, and would otherwise build with the defaults.
            SETTING_ARGS=(--optflag "$OPTFLAG" --runtime "$BUILD_RUNTIME")
            [ -n "$SETTINGS_GIVEN" ] && SETTING_ARGS+=(--settings-given)
            # Mount the common ancestor of the SDK and the benchmark so both
            # keep the same relative layout inside the container that
            # _find_startup's ../../ walk (below) depends on.
            MOUNT_ROOT="$(cd "$SDK_DIR/.." && pwd)"
            case "$BENCHMARK_DIR" in
                "$MOUNT_ROOT"/*) SHARED_ROOT=1 ;;
                *) SHARED_ROOT=0 ;;
            esac
            if [ "$SHARED_ROOT" = 1 ]; then
                # One mount keeps the relative layout _find_startup walks.
                REL_SDK="${SDK_DIR#$MOUNT_ROOT/}"
                REL_BENCH="${BENCHMARK_DIR#$MOUNT_ROOT/}"
                CONTAINER_ARGS=(/w/"${REL_BENCH}" --arch "$ARCH" --target "$TARGET" "${SETTING_ARGS[@]}")
                [ -n "$STARTUP_DIR_OPT" ] && CONTAINER_ARGS+=(--startup "/w/${STARTUP_DIR_OPT#$MOUNT_ROOT/}")
                exec docker run --rm -v "$MOUNT_ROOT:/w" -e HFIM_SDK_IN_CONTAINER=1 \
                    hfim-sim-qemu:latest \
                    "/w/${REL_SDK}/build.sh" "${CONTAINER_ARGS[@]}"
            fi
            # A registered SDK lives wherever it was installed, which is
            # no longer beside the benchmark. Mounting the whole
            # filesystem to reach both is refused outright on macOS, so
            # mount each tree on its own: the SDK read-only at a fixed
            # path, the benchmark's own parent where the startup walk
            # still finds what it expects.
            BENCH_ROOT="$(cd "$BENCHMARK_DIR/../.." && pwd)"
            REL_BENCH="${BENCHMARK_DIR#$BENCH_ROOT/}"
            CONTAINER_ARGS=(/w/"${REL_BENCH}" --arch "$ARCH" --target "$TARGET" "${SETTING_ARGS[@]}")
            [ -n "$STARTUP_DIR_OPT" ] && CONTAINER_ARGS+=(--startup "/w/${STARTUP_DIR_OPT#$BENCH_ROOT/}")
            exec docker run --rm \
                -v "$BENCH_ROOT:/w" -v "$SDK_DIR:/sdk:ro" \
                -e HFIM_SDK_IN_CONTAINER=1 \
                hfim-sim-qemu:latest \
                /sdk/build.sh "${CONTAINER_ARGS[@]}"
        else
            echo "Error: no RISC-V GCC found. Set RISCV_CC, install riscv64-unknown-elf-gcc,"
            echo "       or build hfim-sim-qemu (its image carries the cross-compiler):"
            echo "         git clone git@github.com:HI-REST/hfim-sim-qemu.git && cd hfim-sim-qemu && ./build.sh"
            exit 1
        fi
        if [ "$TARGET" = "gem5-se" ]; then
            # gem5 SE-mode: standard Linux userspace ELF. No bare-metal startup,
            # no custom linker script, no mstatus tricks. gem5 SE wraps the
            # ELF in a Process object and emulates Linux syscalls (write, exit, ...).
            # Force a Linux-libc toolchain - riscv64-unknown-elf-gcc is bare-metal
            # only and can't link a libc-based ELF.
            CFLAGS="-${OPTFLAG} -g -march=rv64imafdc -mabi=lp64d -mcmodel=medany -static"
        elif [ "$BUILD_RUNTIME" = "newlib" ]; then
            # newlib runtime: keep libc, do not free-stand. crt0 + our shim drive
            # startup; -nostartfiles so the shim's _boot is the entry but newlib's
            # crt0.o (linked explicitly below) still provides _start.
            CFLAGS="-${OPTFLAG} -g -march=rv64imafdc -mabi=lp64d -mcmodel=medany -static -nostartfiles"
        else
            CFLAGS="-${OPTFLAG} -g -march=rv64imafdc -mabi=lp64d -mcmodel=medany -nostdlib -static -ffreestanding $(_rwx_flag "$CC")"
        fi
        ;;
    riscv32)
        # RV32I bare metal (a soft core such as PicoRV32, on the RTL backend):
        # the multilib rv32i/ilp32 of a riscv64-unknown-elf GCC. No FPU, no M
        # extension: libgcc supplies multiply and divide. qemu-bare only.
        CC="${RISCV_CC:-riscv64-unknown-elf-gcc}"
        if [ "$TARGET" != "qemu-bare" ] || [ "$BUILD_RUNTIME" != "nostdlib" ]; then
            echo "Error: riscv32 builds the qemu-bare target with the nostdlib runtime only"
            exit 1
        fi
        CFLAGS="-${OPTFLAG} -g -march=rv32i -mabi=ilp32 -mcmodel=medlow -nostdlib -static -ffreestanding $(_rwx_flag "$CC")"
        LDLIBS="-lgcc"
        ;;
    aarch64)
        CC="${AARCH64_CC:-aarch64-linux-gnu-gcc}"
        if [ "$TARGET" = "gem5-se" ]; then
            CFLAGS="-${OPTFLAG} -g -static"
        else
            CFLAGS="-${OPTFLAG} -g -nostdlib -static -ffreestanding $(_rwx_flag "$CC")"
        fi
        ;;
    *)
        echo "Error: unsupported arch '$ARCH' (use riscv64, riscv32 or aarch64)"
        exit 1
        ;;
esac

ELF_OUT="${BUILD_DIR}/${NAME}_${ARCH}${ELF_SUFFIX}.elf"

# ─── Provenance: which commit, read and never guessed ──────────────
# The git state is that of the repository the BENCHMARK lives in (a
# campaign fork), not the SDK's: what a result must be traceable to is the
# source that produced it. None of it enters the ELF; it goes to the
# .build.json written beside it at the end. Outside a repository the record
# says so. The simulator image, where hfim builds, has no git: there
# the commit is read from .git's own files, and the dirty flag is the one
# --git-dirty gives (hfim runs git on the host), else recorded as
# unknown rather than guessed.
_git_dir() {  # _git_dir <dir>: the git directory of the nearest repository above, or nothing
    local d="$1" g
    while :; do
        if [ -d "$d/.git" ]; then printf '%s' "$d/.git"; return 0; fi
        if [ -f "$d/.git" ]; then   # a worktree or submodule: "gitdir: <path>"
            g="$(sed -n 's/^gitdir: //p' "$d/.git")"
            case "$g" in /*) ;; *) g="$d/$g" ;; esac
            printf '%s' "$g"; return 0
        fi
        [ "$d" = "/" ] && return 0
        d="$(dirname "$d")"
    done
}
_head_commit() {  # _head_commit <git dir>: HEAD's commit read from the files, or nothing
    local gd="$1" common="$1" head sha="" c
    if [ -f "$gd/commondir" ]; then
        c="$(cat "$gd/commondir")"
        case "$c" in /*) common="$c" ;; *) common="$gd/$c" ;; esac
    fi
    head="$(cat "$gd/HEAD" 2>/dev/null || true)"
    case "$head" in
        "ref: "*)
            if [ -f "$common/${head#ref: }" ]; then
                sha="$(cat "$common/${head#ref: }")"
            elif [ -f "$common/packed-refs" ]; then
                sha="$(awk -v r="${head#ref: }" '$2 == r { print $1; exit }' "$common/packed-refs")"
            fi ;;
        *) sha="$head" ;;
    esac
    if [[ "$sha" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then printf '%s' "$sha"; fi
}
_git_json() {  # _git_json <dir>: the build record's "git" value for the repository holding <dir>
    local dir="$1" gd commit="" status dirty why=""
    gd="$(_git_dir "$dir")"
    if [ -z "$gd" ]; then printf '"not a repository"'; return 0; fi
    if command -v git &>/dev/null; then
        commit="$(git -C "$dir" rev-parse --verify -q HEAD 2>/dev/null || true)"
        if status="$(git -C "$dir" status --porcelain 2>/dev/null)"; then
            if [ -n "$status" ]; then dirty=true; else dirty=false; fi
        else
            dirty=null; why="git status failed here"
        fi
    elif [ "$GIT_DIRTY_ARG" = true ] || [ "$GIT_DIRTY_ARG" = false ]; then
        # No git here (the simulator image), but the caller ran git on the
        # same repository before starting this build: hfim does, and
        # passes what it saw with --git-dirty.
        dirty="$GIT_DIRTY_ARG"
    else
        dirty=null; why="git is not installed where the build ran"
    fi
    # Only a hash counts: on a repository with no commits yet some git
    # versions print advice text to stdout instead.
    [[ "$commit" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] || commit="$(_head_commit "$gd")"
    if [ -n "$commit" ]; then commit="\"${commit}\""; else commit=null; fi
    printf '{"commit": %s, "dirty": %s' "$commit" "$dirty"
    [ -n "$why" ] && printf ', "dirty_unknown": "%s"' "$why"
    printf '}'
}
GIT_JSON="$(_git_json "$BENCHMARK_DIR")"

# ─── Reproducible output ───────────────────────────────────────────
# The same sources, settings and compiler give the same ELF bytes in any
# directory, at any time:
#   - debug information names files relative to the repository (".") and
#     to the SDK ("hfim-sdk"); gcc does not hand -ffile-prefix-map to the
#     assembler, so gas gets the same maps as --debug-prefix-map. The last
#     map given wins, so the SDK's holds even inside the repository;
#   - no build-id note: it hashes all of the above, and the aarch64
#     toolchain loads it into the image;
#   - __DATE__ and __TIME__ read SOURCE_DATE_EPOCH, the last commit's time
#     (0 outside a repository or without git), and -Wdate-time warns when
#     a source uses them;
#   - every compile and the link run from the benchmark directory, so
#     DWARF's compilation directory maps to ./benchmarks/<name> however
#     build.sh was called.
SOURCE_DATE_EPOCH="$(git -C "$BENCHMARK_DIR" log -1 --format=%ct 2>/dev/null || true)"
[[ "$SOURCE_DATE_EPOCH" =~ ^[0-9]+$ ]] || SOURCE_DATE_EPOCH=0
export SOURCE_DATE_EPOCH
REPRO_CFLAGS=(-Wdate-time
    "-ffile-prefix-map=${REPO_ROOT}=." "-ffile-prefix-map=${SDK_DIR}=hfim-sdk"
    "-Wa,--debug-prefix-map=${REPO_ROOT}=." "-Wa,--debug-prefix-map=${SDK_DIR}=hfim-sdk")
REPRO_LDFLAGS=(-Wl,--build-id=none)

# ─── Detect project type ───────────────────────────────────────────

if [ -f "${BENCHMARK_DIR}/Cargo.toml" ]; then
    # ─── Rust project ──────────────────────────────────────────────
    # Ensure cargo is in PATH (rustup installs to ~/.cargo/bin)
    [ -f "$HOME/.cargo/env" ] && source "$HOME/.cargo/env"
    if ! command -v cargo &>/dev/null; then
        echo "Error: cargo not found - install Rust: curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh"
        exit 1
    fi
    echo "Building Rust project: ${NAME} (${ARCH})"

    case "$ARCH" in
        riscv64) RUST_TARGET="riscv64gc-unknown-none-elf" ;;
        aarch64) RUST_TARGET="aarch64-unknown-none" ;;
        *)       echo "Error: Rust target not configured for $ARCH"; exit 1 ;;
    esac

    # Build with cargo
    cd "$BENCHMARK_DIR"
    cargo build --release --target "$RUST_TARGET" 2>&1

    # Find the ELF output
    CARGO_ELF=$(find "target/${RUST_TARGET}/release" -maxdepth 1 -type f -executable ! -name "*.d" 2>/dev/null | head -1)
    if [ -z "$CARGO_ELF" ]; then
        CARGO_ELF="target/${RUST_TARGET}/release/${NAME}"
    fi

    if [ -f "$CARGO_ELF" ]; then
        cp "$CARGO_ELF" "$ELF_OUT"
        echo "Built: ${ELF_OUT}"
    else
        echo "Error: cargo build produced no ELF at ${CARGO_ELF}"
        exit 1
    fi

elif [ "$BUILD_RUNTIME" = "zephyr" ]; then
    # ─── Zephyr RTOS: bring-your-own-ELF ───────────────────────────────
    # Zephyr's own build (west/cmake) already produced the ELF with its
    # startup, libc and scheduler, so nothing is compiled here: the shipped
    # zephyr.elf becomes $ELF_OUT. This must short-circuit BEFORE the
    # C-project branch, which requires a top-level .c and would fail on a
    # Zephyr app whose sources live under src/ and are built by Zephyr.
    # Everything downstream (nm symbols, breakpoints, injection) treats the
    # RTOS ELF like any other.
    echo "Building (zephyr runtime): ${NAME} (${ARCH})"
    ZEPHYR_ELF="${BENCHMARK_DIR}/zephyr.elf"
    if [ ! -f "$ZEPHYR_ELF" ]; then
        echo "Error: build_runtime: zephyr requires a prebuilt zephyr.elf"
        echo "       in ${BENCHMARK_DIR}/ (bring-your-own-ELF). Build it with"
        echo "       cmake/west for a riscv64 SMP board and ship the ELF."
        exit 1
    fi
    echo "  Runtime: zephyr (prebuilt ELF, bring-your-own)"
    echo "  ELF:     $ZEPHYR_ELF"
    cp "$ZEPHYR_ELF" "$ELF_OUT"
    echo "Built: ${ELF_OUT}"

else
    # ─── C project ─────────────────────────────────────────────────
    echo "Building C project: ${NAME} (${ARCH})"

    # Check SDK files exist (only required for the bare-metal target)
    if [ "$TARGET" != "gem5-se" ] && [ ! -f "${BARE_DIR}/start.S" ]; then
        echo "Error: no startup code for ${ARCH} at ${BARE_DIR}/start.S"
        echo "The boot layer belongs to the platform. Run this from inside a"
        echo "template (which carries startup/), or pass --startup <dir>."
        exit 1
    fi

    # Top-level entry: prefer main.c, else the single top-level source,
    # C or assembly. A whole program may arrive as one .s (a protection
    # tool's output, main included). A benchmark may ALSO keep extra
    # translation units under src/; those are compiled in alongside, so
    # more than one source is only an error at the TOP level (ambiguous
    # entry point).
    if [ -f "${BENCHMARK_DIR}/main.c" ]; then
        C_FILES="${BENCHMARK_DIR}/main.c"
    else
        TOP_SRC=$(find "$BENCHMARK_DIR" -maxdepth 1 \( -name "*.c" -o -name "*.s" -o -name "*.S" \) | sort)
        C_COUNT=$(printf '%s' "$TOP_SRC" | grep -c . || true)
        if [ "$C_COUNT" -eq 1 ]; then
            C_FILES="$TOP_SRC"
        elif [ "$C_COUNT" -gt 1 ]; then
            echo "Error: multiple top-level sources found - create a main.c or move the rest under src/"
            printf '%s\n' "$TOP_SRC" | xargs -n1 basename
            exit 1
        else
            echo "Error: no .c, .s or .S source found in ${BENCHMARK_DIR}"
            exit 1
        fi
    fi

    # Pull in any additional translation units under src/: C, and
    # assembly (.s as-is, .S through the preprocessor), such as the output
    # of a protection tool that rewrites the code under test.
    SRC_INC=""
    if [ -d "${BENCHMARK_DIR}/src" ]; then
        SRC_C=$(find "${BENCHMARK_DIR}/src" -maxdepth 1 \( -name "*.c" -o -name "*.s" -o -name "*.S" \) | sort)
        if [ -n "$SRC_C" ]; then
            C_FILES="${C_FILES} ${SRC_C}"
        fi
        SRC_INC="-I${BENCHMARK_DIR}/src"
    fi

    echo "  Sources: $(echo $C_FILES | xargs -n1 basename | tr '\n' ' ')"
    echo "  CC:      $CC"

    # Each translation unit compiles to its own named object, and one link
    # joins them in the order the single gcc call used to take them. That
    # call assembled into temporary /tmp/ccXXXXXX.o files, and the linker
    # writes an object's name into the symbol table when it has no file
    # symbol of its own (start.S), so two builds of the same source
    # differed. Objects mirror where their source came from: startup/,
    # hfim-sdk/, and the benchmark's own layout.
    OBJ_DIR="${BUILD_DIR}/obj_${ARCH}${ELF_SUFFIX}"
    rm -rf "$OBJ_DIR"
    OBJS=()
    _compile() {  # _compile <source> <object>: one translation unit, appended to OBJS
        mkdir -p "$(dirname "$2")"
        $CC $CFLAGS "${REPRO_CFLAGS[@]}" -I"$FIM_INCLUDE" $SRC_INC -c "$1" -o "$2" 2>&1
        OBJS+=("$2")
    }
    _compile_benchmark() {  # the benchmark's sources, in the order C_FILES names them
        local f rel
        for f in $C_FILES; do
            rel="${f#"$BENCHMARK_DIR"/}"
            _compile "$f" "${OBJ_DIR}/${rel%.*}.o"
        done
    }
    cd "$BENCHMARK_DIR"

    if [ "$TARGET" = "gem5-se" ]; then
        # gem5 SE-mode Linux userspace: rely on libc-provided _start + crt.
        # No custom start.S, no custom linker script.
        # Replace bare-metal fim_instrumentation.c with the SE-mode shim,
        # which provides fim_init/fim_exit stubs that call libc exit().
        # Benchmarks should print via printf() - gem5 SE captures it as
        # Linux stdout via the write() syscall.
        echo "  SDK:     fim_instrumentation_se.c (gem5 SE-mode userspace)"
        echo "  Linker:  default (libc)"
        _compile "$FIM_SRC_SE" "${OBJ_DIR}/hfim-sdk/fim_instrumentation_se.o"
        _compile_benchmark
        $CC $CFLAGS "${REPRO_LDFLAGS[@]}" \
            "${OBJS[@]}" \
            -o "$ELF_OUT" 2>&1
    elif [ "$BUILD_RUNTIME" = "newlib" ]; then
        # newlib runtime: newlib crt0 (_start) + libc, entered via crt_shim_newlib
        # (_boot sets sp/argc). No -nostdlib, no c_string.c (newlib provides mem*/
        # str*). Matches the startup+libc a newlib simulator (SOFIA) links.
        if [ "$ARCH" != "riscv64" ]; then
            echo "Error: build_runtime: newlib is only wired for riscv64"
            exit 1
        fi
        CRT0="$(_resolve_crt0 "$CC" rv64imafdc lp64d || true)"
        if [ -z "$CRT0" ]; then
            echo "Error: build_runtime: newlib needs crt0.o for rv64imafdc/lp64d;"
            echo "       the toolchain '$CC' has no matching newlib multilib"
            exit 1
        fi
        echo "  SDK:     crt_shim_newlib.S + newlib crt0 + fim_instrumentation.c"
        echo "  Linker:  link_newlib.ld"
        echo "  crt0:    $CRT0"
        _compile "${BARE_DIR}/crt_shim_newlib.S" "${OBJ_DIR}/startup/crt_shim_newlib.o"
        OBJS+=("$CRT0")
        _compile "$FIM_SRC" "${OBJ_DIR}/hfim-sdk/fim_instrumentation.o"
        _compile_benchmark
        $CC $CFLAGS "${REPRO_LDFLAGS[@]}" \
            -T "${BARE_DIR}/link_newlib.ld" \
            "${OBJS[@]}" \
            -lc -lm -lgcc \
            -o "$ELF_OUT" 2>&1
    else
        echo "  SDK:     start.S + fim_instrumentation.c"
        echo "  Linker:  link.ld"
        _compile "${BARE_DIR}/start.S" "${OBJ_DIR}/startup/start.o"
        _compile "$FIM_SRC" "${OBJ_DIR}/hfim-sdk/fim_instrumentation.o"
        _compile "$FIM_CSTRING" "${OBJ_DIR}/hfim-sdk/c_string.o"
        _compile_benchmark
        $CC $CFLAGS "${REPRO_LDFLAGS[@]}" \
            -T "${BARE_DIR}/link.ld" \
            "${OBJS[@]}" ${LDLIBS:-} \
            -o "$ELF_OUT" 2>&1
    fi

    echo "Built: ${ELF_OUT}"
fi

# ─── Build record beside the ELF ───────────────────────────────────
# When it was built and from which commit, gathered above. It lives in its
# own file because anything time- or VCS-dependent inside the ELF would make
# two builds of the same source differ.
BUILD_JSON="${ELF_OUT}.build.json"
_name="${NAME//\\/\\\\}"; _name="${_name//\"/\\\"}"
printf '{\n  "benchmark": "%s",\n  "build_time": "%s",\n  "git": %s\n}\n' \
    "$_name" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$GIT_JSON" > "$BUILD_JSON"
echo "Build record: ${BUILD_JSON} (git: ${GIT_JSON})"

# Save the build hash for incremental build detection
_build_hash > "${BUILD_DIR}/.build_hash_${ARCH}"

# Show symbols
echo ""
echo "Symbols:"
if command -v nm &>/dev/null; then
    nm "$ELF_OUT" 2>/dev/null | grep -E "fim_init|fim_exit|main|_start" | head -5
fi
echo ""
echo "Size: $(wc -c < "$ELF_OUT") bytes"
