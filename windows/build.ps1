param(
    [switch]$SkipCore,
    [string]$Configuration = "Release"
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$config = Get-Content -LiteralPath (Join-Path $PSScriptRoot "build.json") -Raw | ConvertFrom-Json

$cargo = $config.cargo
$dotnet = $config.dotnet
$toolchain = $config.toolchain

if (-not $SkipCore) {
    Write-Host "正在编译 Rust 传输核心..."
    Push-Location (Join-Path $root "core")
    try {
        if ($toolchain) {
            & $cargo "+$toolchain" build --release
        } else {
            & $cargo build --release
        }
        if ($LASTEXITCODE -ne 0) { throw "Rust 核心编译失败" }
    }
    finally {
        Pop-Location
    }
}

$outputDir = Join-Path $root "build\windows\x64\$Configuration"
Write-Host "正在发布 Windows 客户端到 $outputDir ..."
& $dotnet publish (Join-Path $PSScriptRoot "QuickTransfer.csproj") -c $Configuration -r win-x64 --self-contained true -o $outputDir
if ($LASTEXITCODE -ne 0) { throw "Windows 客户端发布失败" }

$desktopExe = Join-Path $outputDir "QuickTransfer.Desktop.exe"
$finalExe = Join-Path $outputDir "QuickTransfer.exe"
if (Test-Path $desktopExe) {
    Move-Item -LiteralPath $desktopExe -Destination $finalExe -Force
}
Write-Host "Windows 构建完成：$finalExe"
