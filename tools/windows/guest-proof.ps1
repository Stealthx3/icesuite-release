# WS2 proof in a Windows lab guest, run against an installer that CI built. A quick per-user check: the full proof
# (version information, both scopes, the exact uninstall key) is prove-installer.ps1, which CI runs. A per-user silent install, the app's self-test, a silent uninstall, and a
# check that nothing is left behind. Windows PowerShell 5.1 or later.
# Usage: powershell -NoProfile -ExecutionPolicy Bypass -File guest-proof.ps1 -Installer <Setup.exe> -Exe <App.exe> [-SelfTest --selftest]
param(
  [Parameter(Mandatory)] [string] $Installer,
  [Parameter(Mandatory)] [string] $Exe,
  [string] $SelfTest = "--selftest"
)
$ErrorActionPreference = "Stop"
$sig = Get-AuthenticodeSignature $Installer
Write-Output "installer: $(Split-Path $Installer -Leaf), sha256 $((Get-FileHash $Installer -Algorithm SHA256).Hash.ToLower()), signature $($sig.Status)"
$dir = Join-Path $env:LOCALAPPDATA ("IceSuiteProof-" + [IO.Path]::GetFileNameWithoutExtension($Exe))
if (Test-Path $dir) { Remove-Item -Recurse -Force $dir }
$p = Start-Process $Installer -ArgumentList "/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART", "/CURRENTUSER", "/DIR=`"$dir`"" -Wait -PassThru
if ($p.ExitCode) { throw "installer exited $($p.ExitCode)" }
$app = Join-Path $dir $Exe
if (-not (Test-Path $app)) { throw "$app not installed" }
$uninst = Get-ChildItem HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall |
  Where-Object { (Get-ItemProperty $_.PSPath).InstallLocation -like "$dir*" }
Write-Output "installed per-user: $Exe (uninstall entry under HKCU: $([bool]$uninst))"
if ($SelfTest) {
  $out = Join-Path $env:TEMP ("selftest-" + [IO.Path]::GetFileNameWithoutExtension($Exe) + ".txt")
  if (Test-Path $out) { Remove-Item $out }
  $p = Start-Process $app -ArgumentList $SelfTest, "`"$out`"" -Wait -PassThru
  $text = if (Test-Path $out) { (Get-Content $out -Raw).Trim() } else { "" }
  Write-Output "self-test (exit $($p.ExitCode)): $text"
  if ($p.ExitCode -or -not $text.StartsWith("ok")) { throw "self-test failed" }
}
$p = Start-Process (Join-Path $dir "unins000.exe") -ArgumentList "/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART" -Wait -PassThru
if ($p.ExitCode) { throw "uninstaller exited $($p.ExitCode)" }
Start-Sleep -Seconds 3
if (Test-Path $app) { throw "uninstall left $app behind" }
Write-Output "uninstalled, nothing left: $(-not (Test-Path $dir))"
Write-Output "PROOF OK: $Exe"
