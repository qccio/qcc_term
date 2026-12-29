# 在 Windows 上编译 Qcc_term，打成可以直接分发的 zip（带 VC++ 运行库）。
#   powershell -ExecutionPolicy Bypass -File deploy\windows_release.ps1
$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..')
$v = [regex]::Match((Get-Content pubspec.yaml -Raw), '(?m)^version: ([0-9.]+)').Groups[1].Value
if (-not $v) { throw '读不到 pubspec.yaml 里的 version' }
Write-Host "== 编译 Qcc_term $v"
flutter build windows --release
if ($LASTEXITCODE -ne 0) { throw '编译失败' }
$rel = 'build\windows\x64\runner\Release'
if (-not (Test-Path "$rel\qcc_term.exe")) { throw "找不到 $rel\qcc_term.exe" }
$out = 'build\win'; $dir = "$out\Qcc_term"; $zip = "$out\Qcc_term-windows.zip"
if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }
New-Item -ItemType Directory -Force $dir | Out-Null
Copy-Item "$rel\*" $dir -Recurse
foreach ($f in 'msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll') { Copy-Item "$env:SystemRoot\System32\$f" $dir }
Copy-Item LICENSE $dir
Compress-Archive -Path $dir -DestinationPath $zip -Force
Write-Host "完成：$(Resolve-Path $zip)"
Write-Host "SHA-256 $((Get-FileHash $zip -Algorithm SHA256).Hash.ToLower())"
Write-Host '把 zip 拷到 Mac，执行：bash deploy/site_release.sh 这个zip'
