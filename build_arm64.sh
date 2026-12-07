#!/usr/bin/env bash
set -Eeuo pipefail

# Reproducible ARM64 build of the patched official meta-overlayfs v1.3.1.
# This script builds only; it does NOT install anything on a connected device.

REPO_URL="https://github.com/KernelSU-Modules-Repo/meta-overlayfs.git"
PINNED_COMMIT="7143eb7"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PATCH_FILE="$SCRIPT_DIR/mount.rs.patch"
PATCH_PREPARER="$SCRIPT_DIR/prepare_patch.py"
WORKDIR="${1:-$PWD/meta-overlayfs-1.3.1-build}"

for cmd in git cargo cargo-ndk zip unzip readelf sha256sum python3; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "ERROR: required command not found: $cmd" >&2
    exit 1
  }
done

if [[ ! -f "$PATCH_FILE" ]]; then
  echo "ERROR: patch file not found: $PATCH_FILE" >&2
  exit 1
fi
if [[ ! -f "$PATCH_PREPARER" ]]; then
  echo "ERROR: patch validator not found: $PATCH_PREPARER" >&2
  exit 1
fi

if [[ -e "$WORKDIR" ]]; then
  echo "ERROR: work directory already exists: $WORKDIR" >&2
  echo "Choose a new path or remove that directory yourself." >&2
  exit 1
fi

mkdir -p "$(dirname "$WORKDIR")"
WORKDIR="$(cd "$(dirname "$WORKDIR")" && pwd)/$(basename "$WORKDIR")"
git clone --no-checkout "$REPO_URL" "$WORKDIR"
cd "$WORKDIR"
git checkout --detach "$PINNED_COMMIT"
ACTUAL_COMMIT="$(git rev-parse HEAD)"
[[ "$ACTUAL_COMMIT" == "$(git rev-parse "$PINNED_COMMIT^{commit}")" ]] || {
  echo "ERROR: checked-out source does not match pinned commit $PINNED_COMMIT" >&2
  exit 1
}

# Refuse to patch an unexpected source revision. Emit exact source context and
# hashes before checking, so a future mismatch is diagnosable from the CI log.
echo "Pinned source commit: $ACTUAL_COMMIT"
echo "src/mount.rs first 12 lines:"
nl -ba src/mount.rs | sed -n '1,12p'
echo "Source and patch SHA256:"
sha256sum src/mount.rs "$PATCH_FILE"
EXPECTED_SOURCE_SHA256="dc33f9dbecc6d689805d24280dfd8990515e19f6d25e41e7ecfde9d520e8167e"
EXPECTED_PATCH_SHA256="9c4e4f7c12bf6c07762a4bc8447265dce9d39e228510e16e889ca7fd8fa73695"
ACTUAL_SOURCE_SHA256="$(sha256sum src/mount.rs | awk '{print $1}')"
ACTUAL_PATCH_SHA256="$(sha256sum "$PATCH_FILE" | awk '{print $1}')"
[[ "$ACTUAL_SOURCE_SHA256" == "$EXPECTED_SOURCE_SHA256" ]] || {
  echo "ERROR: pinned src/mount.rs content hash mismatch" >&2; exit 1;
}
[[ "$ACTUAL_PATCH_SHA256" == "$EXPECTED_PATCH_SHA256" ]] || {
  echo "ERROR: mount.rs.patch content hash mismatch" >&2; exit 1;
}
echo "Checking patch format..."
if grep -nE '^\*\*\* (Begin|End) Patch$' "$PATCH_FILE"; then
  echo "ERROR: editor-only patch markers found; mount.rs.patch must be Unified Diff." >&2
  exit 1
fi

# Normalize only line endings and trailing horizontal whitespace in this one
# Rust source file. This is semantics-preserving and prevents invisible CRLF /
# trailing-space differences from breaking exact Unified Diff matching.
python3 - "$WORKDIR/src/mount.rs" <<'PY_NORMALIZE'
from pathlib import Path
import sys
p = Path(sys.argv[1])
data = p.read_bytes().replace(b"\r\n", b"\n").replace(b"\r", b"\n")
lines = data.split(b"\n")
normalized = b"\n".join(line.rstrip(b" \t") for line in lines)
if data.endswith(b"\n") and not normalized.endswith(b"\n"):
    normalized += b"\n"
p.write_bytes(normalized)
PY_NORMALIZE

NORMALIZED_PATCH="$WORKDIR/mount.rs.normalized.patch"
python3 "$PATCH_PREPARER" "$PATCH_FILE" "$NORMALIZED_PATCH"
echo "Checking patch against the normalized, clean pinned source..."
# This patch intentionally contains zero-context hunks. Git requires the
# explicit --unidiff-zero switch for such hunks; the source commit and SHA256
# are pinned above, and all hunk line counts are validated before application.
git apply --unidiff-zero --verbose --check "$NORMALIZED_PATCH"
echo "Applying patch..."
git apply --unidiff-zero --verbose "$NORMALIZED_PATCH"

# Apply rustfmt to the patched source before compiling. The pinned upstream
# tree is clean; this formats the edited Rust file and prevents a formatting
# check from aborting on hand-written patch line wrapping.
cargo fmt --all
git diff --check
cargo ndk -t arm64-v8a check
cargo ndk -t x86_64 check
cargo ndk -t arm64-v8a build --release
cargo ndk -t x86_64 build --release

ARM64_BIN="target/aarch64-linux-android/release/meta-overlayfs"
X86_64_BIN="target/x86_64-linux-android/release/meta-overlayfs"
[[ -s "$ARM64_BIN" ]] || { echo "ERROR: ARM64 binary missing: $ARM64_BIN" >&2; exit 1; }
[[ -s "$X86_64_BIN" ]] || { echo "ERROR: x86_64 binary missing: $X86_64_BIN" >&2; exit 1; }

# Verify ELF architecture, not merely file existence.
readelf -h "$ARM64_BIN" | grep -Eq 'Machine:.*AArch64' || {
  echo "ERROR: ARM64 output is not an AArch64 ELF binary" >&2; exit 1;
}
readelf -h "$X86_64_BIN" | grep -Eq 'Machine:.*Advanced Micro Devices X86-64' || {
  echo "ERROR: x86_64 output is not an x86_64 ELF binary" >&2; exit 1;
}

STAGE="$WORKDIR/target/patched-module"
mkdir -p "$STAGE"
cp -a metamodule/. "$STAGE/"
# Match the official build output permissions for lifecycle/install scripts.
find "$STAGE" -maxdepth 1 -type f -name '*.sh' -exec chmod 0755 {} +
install -m 0755 "$ARM64_BIN" "$STAGE/meta-overlayfs-aarch64"
install -m 0755 "$X86_64_BIN" "$STAGE/meta-overlayfs-x86_64"

# Validate required module metadata and install scripts before packaging.
for required in module.prop customize.sh metamount.sh metauninstall.sh post-mount.sh \
                meta-overlayfs-aarch64 meta-overlayfs-x86_64; do
  [[ -s "$STAGE/$required" ]] || {
    echo "ERROR: required module file missing or empty: $required" >&2
    exit 1
  }
done

# Include both binaries, matching the official release package layout.
OUT="$WORKDIR/target/meta-overlayfs-v1.3.1-arm64-patched.zip"
(
  cd "$STAGE"
  zip -qr "$OUT" .
)

# Verify the finished archive and ensure required files are present.
unzip -t "$OUT" >/dev/null
for required in module.prop customize.sh metamount.sh metauninstall.sh post-mount.sh \
                meta-overlayfs-aarch64 meta-overlayfs-x86_64; do
  unzip -Z1 "$OUT" | grep -Fxq "$required" || {
    echo "ERROR: packaged ZIP is missing: $required" >&2
    exit 1
  }
done

printf '\nBUILD SUCCESSFUL\n'
printf 'Patched source base: %s\n' "$(git rev-parse HEAD)"
printf 'Patched source diff summary:\n'
git diff --stat -- src/mount.rs
printf 'ARM64 binary:   %s\n' "$ARM64_BIN"
printf 'x86_64 binary:  %s\n' "$X86_64_BIN"
printf 'Package:        %s\n' "$OUT"
printf 'ARM64 SHA256:   '; sha256sum "$ARM64_BIN"
printf 'x86_64 SHA256:  '; sha256sum "$X86_64_BIN"
printf 'ZIP SHA256:     '; sha256sum "$OUT"
printf '\nNOT INSTALLED. Review the package and test in a recoverable environment first.\n'
