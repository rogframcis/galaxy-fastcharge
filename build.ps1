param(
    [string]$NdkHome = $(if ($env:ANDROID_NDK_HOME) { $env:ANDROID_NDK_HOME } elseif ($env:ANDROID_NDK_ROOT) { $env:ANDROID_NDK_ROOT } else { "" }),
    [string]$ApiLevel = "29",
    [string]$OutZip = ""
)

$ErrorActionPreference = "Stop"

if (-not $NdkHome -or -not (Test-Path $NdkHome)) {
    throw "ANDROID_NDK_HOME is not set or does not exist. Pass -NdkHome or set `$env:ANDROID_NDK_HOME."
}

$RepoDir = $PSScriptRoot
$SrcFile = Join-Path $RepoDir "src\s25fc_daemon.c"
$BinDir  = Join-Path $RepoDir "module\bin"
$OutBin  = Join-Path $BinDir "s25fc_daemon"
$OutDir  = Join-Path $RepoDir "out"

if (-not $OutZip) {
    $OutZip = Join-Path $OutDir "s25u_fastcharge-v1.4.0.zip"
}

$Clang = Join-Path $NdkHome "toolchains\llvm\prebuilt\windows-x86_64\bin\aarch64-linux-android$ApiLevel-clang.cmd"
if (-not (Test-Path $Clang)) {
    throw "Clang wrapper not found: $Clang"
}

New-Item -ItemType Directory -Force -Path $BinDir, $OutDir | Out-Null

Write-Host "[1/2] Compiling s25fc_daemon (arm64-v8a, API $ApiLevel)..."
& $Clang -O2 -Wall -Wextra -fPIE -pie -s -o $OutBin $SrcFile
if ($LASTEXITCODE -ne 0) { throw "Compilation failed with exit code $LASTEXITCODE" }

Write-Host "[2/2] Packing Unix-permission zip -> $OutZip ..."
$PyCmd = Get-Command python3, python -All -ErrorAction SilentlyContinue | Where-Object { $_.Source -notmatch 'WindowsApps' } | Select-Object -First 1
if (-not $PyCmd) {
    throw "Python 3 not found in PATH."
}

$PackScript = @'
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
'@

$PackScript | & $PyCmd.Source - (Join-Path $RepoDir "module") $OutZip
if ($LASTEXITCODE -ne 0) { throw "Zip packing failed with exit code $LASTEXITCODE" }
