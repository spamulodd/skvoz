$ErrorActionPreference = "Stop"
$zig = if ($env:ZIG) {
    $env:ZIG
} elseif (Get-Command zig -ErrorAction SilentlyContinue) {
    (Get-Command zig).Source
} else {
    throw "zig.exe not found. Install Zig or set the ZIG environment variable."
}

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$outDir = Join-Path $here "out"
New-Item -ItemType Directory -Force -Path $outDir | Out-Null

$cflags = @("-std=c11", "-O3", "-Wall", "-Wextra", "-Werror", "-pthread", "-static", "-s")

Write-Host "Building rvpn-fast-client (mipsel-linux-musleabi mips32r2+soft_float)..."
& $zig cc -target mipsel-linux-musleabi "-mcpu=mips32r2+soft_float" @cflags `
    (Join-Path $here "rvpn_fast_client.c") `
    -o (Join-Path $outDir "rvpn-fast-client")
if ($LASTEXITCODE -ne 0) { throw "client build failed" }

Write-Host "Building rvpn-fast-server (x86_64-linux-musl)..."
& $zig cc -target x86_64-linux-musl @cflags `
    (Join-Path $here "rvpn_fast_server.c") `
    -o (Join-Path $outDir "rvpn-fast-server")
if ($LASTEXITCODE -ne 0) { throw "server build failed" }

Get-Item (Join-Path $outDir "rvpn-fast-*") | Select-Object Name, Length
