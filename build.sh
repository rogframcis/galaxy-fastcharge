#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
NDK_HOME="${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}"
API_LEVEL="${API_LEVEL:-29}"
OUT_ZIP="${1:-$REPO_DIR/out/s25u_fastcharge-v1.4.0.zip}"

if [ -z "$NDK_HOME" ] || [ ! -d "$NDK_HOME" ]; then
    echo "ERROR: ANDROID_NDK_HOME is not set or does not exist." >&2
    exit 1
fi

case "$(uname -s)" in
    Darwin) HOST_TAG="darwin-x86_64" ;;
    *)      HOST_TAG="linux-x86_64" ;;
esac

CLANG="$NDK_HOME/toolchains/llvm/prebuilt/$HOST_TAG/bin/aarch64-linux-android${API_LEVEL}-clang"
if [ ! -x "$CLANG" ]; then
    echo "ERROR: Clang wrapper not found: $CLANG" >&2
    exit 1
fi

mkdir -p "$REPO_DIR/module/bin" "$REPO_DIR/out"

echo "[1/2] Compiling s25fc_daemon (arm64-v8a, API ${API_LEVEL})..."
"$CLANG" -O2 -Wall -Wextra -fPIE -pie -s -o "$REPO_DIR/module/bin/s25fc_daemon" "$REPO_DIR/src/s25fc_daemon.c"

echo "[2/2] Packing Unix-permission zip -> $OUT_ZIP ..."
python3 - "$REPO_DIR/module" "$OUT_ZIP" <<'PY'
import os, sys, zipfile

src_dir, out_zip = sys.argv[1], sys.argv[2]
exec_names = {"service.sh", "action.sh", "uninstall.sh", "core.sh", "webui.sh", "s25fc_daemon"}

os.makedirs(os.path.dirname(os.path.abspath(out_zip)), exist_ok=True)
with zipfile.ZipFile(out_zip, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
    for root, dirs, files in os.walk(src_dir):
        dirs.sort()
        for fn in sorted(files):
            full = os.path.join(root, fn)
            rel = os.path.relpath(full, src_dir).replace("\\", "/")
            data = open(full, "rb").read()
            if fn.endswith((".sh", ".prop", ".default", ".js", ".css", ".html", ".json")):
                data = data.replace(b"\r\n", b"\n")
            zi = zipfile.ZipInfo(rel)
            zi.compress_type = zipfile.ZIP_DEFLATED
            zi.create_system = 3
            mode = 0o100755 if (fn in exec_names or fn.endswith(".sh")) else 0o100644
            zi.external_attr = mode << 16
            zf.writestr(zi, data)
print(f"Packed {out_zip} ({os.path.getsize(out_zip)} bytes)")
PY
