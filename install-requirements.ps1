#requires -RunAsAdministrator

# Requires: Elevated PowerShell, WinGet 1.6+
# 1) Install WDK (adjust version if needed)
winget install --source winget --exact --id Microsoft.WindowsWDK.10.0.26100 --accept-package-agreements --accept-source-agreements

# 2) Locate latest devcon.exe for current architecture
$toolsRoot = "${env:ProgramFiles(x86)}\Windows Kits\10\Tools"
$latestTools = Get-ChildItem -Path $toolsRoot -Directory |
  Where-Object { $_.Name -match '^\d+\.\d+\.\d+\.\d+$' } |
  Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1
$arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } elseif ($env:PROCESSOR_ARCHITECTURE -eq 'AMD64') { 'x64' } else { 'x86' }
$devcon = Join-Path $latestTools.FullName "$arch\devcon.exe"

# 3) Copy to a stable tools path and add PATH (Machine)
$target = "C:\Tools\DevCon"
New-Item -ItemType Directory -Force -Path $target | Out-Null
Copy-Item -Path $devcon -Destination (Join-Path $target "devcon.exe") -Force
$machinePath = [Environment]::GetEnvironmentVariable('Path','Machine')
if ($machinePath -notlike "*$target*") {
  [Environment]::SetEnvironmentVariable('Path', "$machinePath;$target", 'Machine')
  Write-Host "PATH updated. Open a new terminal to use devcon globally."
}