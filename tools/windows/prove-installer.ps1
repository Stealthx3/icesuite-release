# Proves on this machine which scopes an .exe installer really supports, and writes installer.json for
# publish-windows --installer-meta. Used by windows.yml on every installer it builds; needs an elevated session (CI).
#
# An Inno Setup installer declares asInvoker whatever it was built with, so its file doesn't say whether it obeys
# /CURRENTUSER (PrivilegesRequired=lowest, or PrivilegesRequiredOverridesAllowed=commandline). Only running it does:
# each scope is installed, must be listed by Windows in that scope and in no other, with the right version, must pass
# the app's self-test, and must uninstall cleanly. The user scope has to pass or this throws, so nothing is published
# with a user scope the installer ignores. The machine scope is written only if it passes too.
#
# IceSuite Manager uninstalls by running the command in Windows' entry, so in each scope that entry is checked
# (Get-Uninstaller) and the uninstaller it names is the one run here.
#
# Before running it, the file's own version information must name the app and its version, as the manager will check.
#
# installer.json also names the installer's sha256 and version. publish-windows uses the fields only for exactly that file.
param(
  [Parameter(Mandatory)] [string] $Installer,
  [Parameter(Mandatory)] [string] $AppId,
  [Parameter(Mandatory)] [string] $Name,
  [Parameter(Mandatory)] [string] $Version,
  [Parameter(Mandatory)] [string] $Exe,
  [string] $SelfTest = "",
  [Parameter(Mandatory)] [string] $Out
)
$ErrorActionPreference = "Stop"
$silent = @("/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART")
$key = "${AppId}_is1"
$temp = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { $env:TEMP }
# every place Windows lists installed programs: per user, and per machine for 64-bit and 32-bit installers
$places = [ordered]@{
  user    = @("HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\$key")
  machine = @("HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\$key",
              "HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\$key")
}
function Get-Entry([string] $scope) {
  $places[$scope] | Where-Object { Test-Path $_ } | ForEach-Object { Get-ItemProperty $_ } | Select-Object -First 1
}
# The uninstaller the entry names, if the manager can rely on it: the command is one quoted path to unins<digits>.exe and
# nothing else, directly in InstallLocation, with what it needs to work beside it.
function Get-Uninstaller([string] $scope, $entry) {
  $command = "$($entry.UninstallString)"
  if ($command -cnotmatch '\A"([A-Za-z]:\\[^"]*\\(unins[0-9]+)\.exe)"\z') {
    throw "${scope}: the uninstall command is not one quoted path to unins<digits>.exe without arguments: $command"
  }
  $exe = $Matches[1]; $base = $Matches[2]
  $folder = [IO.Path]::GetDirectoryName($exe)
  if ([IO.Path]::GetFullPath($exe) -ne $exe -or $folder -ne "$($entry.InstallLocation)".TrimEnd('\')) {
    throw "${scope}: the uninstaller $exe is not directly in InstallLocation '$($entry.InstallLocation)'"
  }
  if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw "${scope}: the uninstaller $exe doesn't exist" }
  # the uninstaller's log. An interrupted install leaves an empty one, and such an app can't be uninstalled
  $needed = @("$base.dat")
  # a signed uninstaller can't hold its messages itself; Inno Setup keeps them in a .msg. Any signature counts, trusted or not
  if ((Get-AuthenticodeSignature -LiteralPath $exe).Status -ne "NotSigned") { $needed += "$base.msg" }
  foreach ($name in $needed) {
    $file = Get-Item -LiteralPath (Join-Path $folder $name) -Force -ErrorAction SilentlyContinue
    if (-not $file) { throw "${scope}: $name is missing beside the uninstaller" }
    if (-not $file.Length) { throw "${scope}: $name beside the uninstaller is empty" }
  }
  $exe
}
function Test-Scope([string] $scope, [string] $flag, [string] $other) {
  foreach ($s in $places.Keys) { if (Get-Entry $s) { throw "${scope}: $key is already listed for the $s scope before the test" } }
  $dir = Join-Path $temp "install-$AppId-$scope"
  $p = Start-Process $Installer -ArgumentList ($silent + @($flag, "/DIR=`"$dir`"")) -Wait -PassThru
  if ($p.ExitCode) { throw "${scope}: installer exited $($p.ExitCode)" }
  if (Get-Entry $other) { throw "${scope}: the installer ignored $flag, Windows lists it for the $other scope" }
  $entry = Get-Entry $scope
  if (-not $entry) { throw "${scope}: Windows doesn't list $key for this scope" }
  if ($entry.DisplayVersion -ne $Version) { throw "${scope}: Windows lists version $($entry.DisplayVersion), not $Version" }
  $app = Join-Path $dir $Exe
  if (-not (Test-Path $app)) { throw "${scope}: $app not installed" }
  Write-Output "${scope}: installed with $flag, listed only for the $scope scope, version $($entry.DisplayVersion)"
  if ($SelfTest) {
    $result = Join-Path $temp "selftest-$AppId-$scope.txt"
    $p = Start-Process $app -ArgumentList $SelfTest, "`"$result`"" -Wait -PassThru
    $text = if (Test-Path $result) { Get-Content $result -Raw } else { "" }
    Write-Output "${scope}: self-test (exit $($p.ExitCode)): $text"
    if ($p.ExitCode -or -not $text.StartsWith("ok")) { throw "${scope}: self-test failed" }
  }
  $uninstaller = Get-Uninstaller $scope $entry
  Write-Output "${scope}: the entry's uninstaller is $uninstaller"
  $p = Start-Process $uninstaller -ArgumentList $silent -Wait -PassThru
  if ($p.ExitCode) { throw "${scope}: uninstaller exited $($p.ExitCode)" }
  Start-Sleep -Seconds 3
  if (Test-Path $app) { throw "${scope}: uninstall left $app behind" }
  if (Get-Entry $scope) { throw "${scope}: uninstall left its entry" }
  Write-Output "${scope}: uninstalled"
}
$Installer = (Resolve-Path $Installer).Path
$sha = (Get-FileHash $Installer -Algorithm SHA256).Hash.ToLower()
# Inno Setup pads its version strings with spaces, so they are compared without them
$info = (Get-Item $Installer).VersionInfo
$number = ($Version -replace '[-+].*$', '') + ".0"
$found = [ordered]@{
  ProductName = "$($info.ProductName)".Trim(); ProductVersion = "$($info.ProductVersion)".Trim(); FileVersion = "$($info.FileVersion)".Trim()
  FileVersionNumber = "$($info.FileVersionRaw)"; ProductVersionNumber = "$($info.ProductVersionRaw)"
}
$wanted = [ordered]@{ ProductName = $Name; ProductVersion = $Version; FileVersion = $Version; FileVersionNumber = $number; ProductVersionNumber = $number }
foreach ($k in $wanted.Keys) {
  if ($found[$k] -cne $wanted[$k]) { throw "version information: the installer file says $k '$($found[$k])', not '$($wanted[$k])'" }
}
Write-Output "version information: $($found.ProductName) $($found.ProductVersion) (raw '$($info.ProductVersion)'), number $number"
Test-Scope "user" "/CURRENTUSER" "machine"
$scopes = [ordered]@{ user = @("/CURRENTUSER") }
try {
  Test-Scope "machine" "/ALLUSERS" "user"
  $scopes["machine"] = @("/ALLUSERS")
} catch {
  Write-Output "::warning::the machine scope is not proven, so only the user scope is written: $_"
}
$meta = [ordered]@{
  installer = [ordered]@{ name = (Split-Path $Installer -Leaf); sha256 = $sha; version = $Version; product = $found.ProductName }
  silentArgs = $silent; scopes = $scopes; identity = [ordered]@{ uninstallKey = $key }
}
[IO.File]::WriteAllText([IO.Path]::GetFullPath($Out, $PWD.Path), (ConvertTo-Json -InputObject $meta -Depth 5) + "`n")
Get-Content $Out
