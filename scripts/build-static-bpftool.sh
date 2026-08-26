#!/usr/bin/env bash
#
# Build a statically-linked bpftool with LLVM-based BPF instruction
# disassembly.
#
# bpftool's disassembler can be backed either by binutils (libbfd) or by LLVM.
# For a portable static binary we use LLVM, but the distro LLVM packages ship
# only shared libraries, so we build the LLVM static archives ourselves. To
# keep that build small we compile the BPF target only -- bpftool just needs
# to disassemble BPF, not every architecture LLVM supports.
#
# The script is idempotent: an existing LLVM build or bpftool build is reused.
# Force a rebuild by removing the relevant output (see CLEAN / re-clone notes).
#
# Tunables (all optional, set as environment variables):
#   LLVM_DIR   Where llvm-project + llvm_build live. Default: <repo>/../llvm
#   LLVM_REF   git ref to build LLVM from when cloning. Default: known-good
#              commit pinned below. Ignored if the source tree already exists.
#   JOBS       Parallelism. Default: nproc.
#   CLEAN      "1" to `make clean` bpftool before building. Default: 1.
#   OUTPUT     Directory for build artifacts and the bpftool binary.
#              Default: build in-tree (<repo>/src/).
#
# Build dependencies (Debian/Ubuntu): build-essential cmake git clang
#   libelf-dev libz-dev libcap-dev libssl-dev pkg-config

set -euo pipefail

# --- paths -----------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

LLVM_DIR="${LLVM_DIR:-$(cd "$REPO_ROOT/.." && pwd)/llvm}"
LLVM_SRC="$LLVM_DIR/llvm-project"
LLVM_BUILD="$LLVM_DIR/llvm_build"
LLVM_REPO="https://github.com/llvm/llvm-project.git"
# Pinned so re-runs reproduce the same toolchain. Override with LLVM_REF.
LLVM_REF="${LLVM_REF:-721cddfd8f06}"

JOBS="${JOBS:-$(nproc)}"
CLEAN="${CLEAN:-1}"

# bpftool's Makefile uses OUTPUT as a raw path prefix ($(OUTPUT)bpftool), so it
# must end in "/". Without it, artifacts are scattered as /path/outputNAME and
# the build fails to find its own generated vmlinux.h.
OUTPUT="${OUTPUT:-$REPO_ROOT/src}"
OUTPUT="${OUTPUT%/}/"
mkdir -p "$OUTPUT"

# The marker we treat as "LLVM is built": the BPF disassembler archive.
LLVM_DISASM_LIB="$LLVM_BUILD/lib/libLLVMBPFDisassembler.a"

log() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
err() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# --- sanity checks ---------------------------------------------------------
for tool in cmake git make cc; do
	command -v "$tool" >/dev/null 2>&1 || err "missing required tool: $tool"
done

# --- step 1: build LLVM (BPF target only) if needed ------------------------
if [ -f "$LLVM_DISASM_LIB" ]; then
	log "LLVM already built at $LLVM_BUILD (skipping)"
else
	mkdir -p "$LLVM_DIR"

	if [ ! -d "$LLVM_SRC" ]; then
		log "Cloning LLVM ($LLVM_REF) into $LLVM_SRC"
		git clone "$LLVM_REPO" "$LLVM_SRC"
		git -C "$LLVM_SRC" checkout --quiet "$LLVM_REF"
	else
		log "Using existing LLVM source at $LLVM_SRC ($(git -C "$LLVM_SRC" rev-parse --short HEAD 2>/dev/null || echo '?'))"
	fi

	log "Configuring LLVM (BPF target only)"
	cmake -S "$LLVM_SRC/llvm" -B "$LLVM_BUILD" \
		-DCMAKE_BUILD_TYPE=Release \
		-DLLVM_TARGETS_TO_BUILD=BPF \
		-DLLVM_ENABLE_PROJECTS="" \
		-DLLVM_INCLUDE_TESTS=OFF \
		-DLLVM_INCLUDE_EXAMPLES=OFF \
		-DLLVM_INCLUDE_BENCHMARKS=OFF \
		-DLLVM_ENABLE_ZSTD=OFF

	log "Building LLVM libraries (-j$JOBS)"
	make -j"$JOBS" -C "$LLVM_BUILD"

	[ -f "$LLVM_DISASM_LIB" ] || err "LLVM build finished but $LLVM_DISASM_LIB is missing"
fi

LLVM_CONFIG="$LLVM_BUILD/bin/llvm-config"
[ -x "$LLVM_CONFIG" ] || err "llvm-config not found at $LLVM_CONFIG"

# --- step 2: build bpftool, statically linked ------------------------------
# Pass an ABSOLUTE LLVM_CONFIG path. `make -C src` runs from inside src/, so a
# relative path would be resolved against src/ and silently fail to find
# llvm-config -- the feature check swallows the error and disables LLVM.
if [ "$CLEAN" = "1" ]; then
	log "Cleaning previous bpftool build"
	OUTPUT="$OUTPUT" make -C "$REPO_ROOT/src" clean
fi

log "Building static bpftool (-j$JOBS)"
LLVM_CONFIG="$LLVM_CONFIG" EXTRA_LDFLAGS=-static OUTPUT="$OUTPUT" \
	make -j"$JOBS" -C "$REPO_ROOT/src"

# --- step 3: verify --------------------------------------------------------
BIN="${OUTPUT}bpftool"
[ -x "$BIN" ] || err "build reported success but $BIN is missing"

if ! file "$BIN" | grep -q "statically linked"; then
	err "bpftool was built but is not statically linked: $(file "$BIN")"
fi
if ! "$BIN" version 2>&1 | grep -qw llvm; then
	err "bpftool is missing the llvm feature: $("$BIN" version 2>&1)"
fi

log "Done."
"$BIN" version
file "$BIN"
