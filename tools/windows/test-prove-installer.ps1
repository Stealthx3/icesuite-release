# Tests prove-installer.ps1 on installers built to be wrong in one way each (windows-test's proof-refuses job). It installs
# programs for one user and for all users, so it runs in CI only, from the repository root, elevated.
$ErrorActionPreference = "Stop"
$iscc = "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe"
if (-not (Test-Path $iscc)) { choco install innosetup -y --no-progress | Out-Null }
if (-not (Test-Path $iscc)) { throw "Inno Setup not found" }
# $more: further lines after [Files], such as a [Code] section
function Build([string] $id, [string[]] $privileges, [string[]] $more = @(), [string[]] $flags = @()) {
  if (-not ($privileges -match "^DefaultDirName=")) { $privileges += "DefaultDirName={autopf}\IceSuite\$id" }
  $iss = @("[Setup]", "AppId=$id", "AppName=$id", "AppVersion=1.0.0",
           "OutputDir=$PWD\proof", "OutputBaseFilename=$id", "VersionInfoProductName=$id",
           "VersionInfoVersion=1.0.0.0", "VersionInfoTextVersion=1.0.0", "VersionInfoProductVersion=1.0.0.0", "VersionInfoProductTextVersion=1.0.0") + $privileges +
         @("[Files]", "Source: `"$PWD\README.md`"; DestDir: `"{app}`"; DestName: `"app.txt`"") + $more
  $iss | Set-Content "$env:RUNNER_TEMP\$id.iss"
  & $iscc /Qp @flags "$env:RUNNER_TEMP\$id.iss" | Out-Null
  if ($LASTEXITCODE) { throw "iscc failed for $id" }
}
function Prove([string] $id, [string] $version = "1.0.0") {
  tools\windows\prove-installer.ps1 -Installer "proof\$id.exe" -AppId $id -Name $id -Version $version -Exe app.txt -Out "proof\$id.json"
}
# built for administrators only: /CURRENTUSER is ignored, so the proof must stop and write nothing
Build "ProofAdminOnly" @("PrivilegesRequired=admin")
$why = ""
try { Prove "ProofAdminOnly" } catch { $why = "$_" }
Write-Output "admin only: $why"
if ($why -notmatch "ignored /CURRENTUSER, Windows lists it for the machine scope") { throw "an installer that ignores /CURRENTUSER was not refused" }
if (Test-Path proof\ProofAdminOnly.json) { throw "installer.json was written for it" }
# built per user with no override: /ALLUSERS is ignored, so only the user scope may be written
Build "ProofUserOnly" @("PrivilegesRequired=lowest")
Prove "ProofUserOnly"
$scopes = (Get-Content proof\ProofUserOnly.json -Raw | ConvertFrom-Json).scopes
if (($scopes.PSObject.Properties.Name -join ",") -ne "user") { throw "a per-user installer was listed for: $scopes" }
# an old installer labelled as a newer version: refused from its version information, before it runs
$why = ""
try { Prove "ProofUserOnly" "1.0.1" } catch { $why = "$_" }
Write-Output "old as new: $why"
if ($why -notmatch "ProductVersion '1.0.0', not '1.0.1'") { throw "an old installer labelled as new was not refused" }
# administrators by default, switches allowed: both scopes
Build "ProofOverride" @("PrivilegesRequired=admin", "PrivilegesRequiredOverridesAllowed=commandline")
Prove "ProofOverride"
$scopes = (Get-Content proof\ProofOverride.json -Raw | ConvertFrom-Json).scopes
if (($scopes.PSObject.Properties.Name -join ",") -ne "user,machine") { throw "expected both scopes, got: $scopes" }

# ---- the uninstall entry. Each installer below is fine except for one thing, done to its entry or files after installing.
$both = @("PrivilegesRequired=lowest", "PrivilegesRequiredOverridesAllowed=commandline")
function Spoil([string] $code) {
  @("[Code]", "procedure CurStepChanged(CurStep: TSetupStep);", "begin", "  if CurStep = ssPostInstall then begin", "    $code", "  end;", "end;")
}
function Set-Command([string] $id, [string] $value) {   # $value: a Pascal expression
  "if not RegWriteStringValue(HKA, 'Software\Microsoft\Windows\CurrentVersion\Uninstall\${id}_is1', 'UninstallString', $value) then RaiseException('not written');"
}
function Refused([string] $id, [string] $pattern) {
  $why = ""
  try { Prove $id | Out-Host } catch { $why = "$_" }
  Write-Output "${id}: $why"
  if ($why -notmatch $pattern) { $script:wrong += "${id}: not refused for the expected reason ($pattern)" }
  elseif (Test-Path "proof\$id.json") { $script:wrong += "${id}: installer.json was written for it" }
}
$wrong = @()   # so that one run shows every fault that slipped through
$command = "user: the uninstall command is not one quoted path"
$bad = [ordered]@{
  ProofArguments = "'`"' + ExpandConstant('{uninstallexe}') + '`" /SILENT'"
  ProofUnquoted  = "ExpandConstant('{uninstallexe}')"
  ProofOtherName = "'`"' + ExpandConstant('{app}\remove.exe') + '`"'"
}
foreach ($id in $bad.Keys) {
  Build $id $both (Spoil (Set-Command $id $bad[$id]))
  Refused $id $command
}
Build "ProofNoExe" $both (Spoil (Set-Command "ProofNoExe" "'`"' + ExpandConstant('{app}\unins999.exe') + '`"'"))
Refused "ProofNoExe" "user: the uninstaller .*unins999\.exe doesn't exist"
Build "ProofSubfolder" ($both + "UninstallFilesDir={app}\sub")
Refused "ProofSubfolder" "user: the uninstaller .*\\sub\\unins000\.exe is not directly in InstallLocation"
# the right text in the wrong registry type: the manager reads only plain strings, PowerShell shows both alike
$values = [ordered]@{
  UninstallString = "'`"' + ExpandConstant('{uninstallexe}') + '`"'"; InstallLocation = "ExpandConstant('{app}\')"; DisplayVersion = "'1.0.0'"
}
foreach ($name in $values.Keys) {
  $id = "ProofExpand$name"
  Build $id $both (Spoil (Set-Command $id $values[$name]).Replace("RegWriteStringValue", "RegWriteExpandStringValue").Replace("'UninstallString'", "'$name'"))
  Refused $id "user: $name is not a plain string in the registry \(ExpandString\)"
}
# the same folder written in a roundabout way, in the command and in InstallLocation alike
$round = "ExpandConstant('{app}\sub\..')"
Build "ProofRoundabout" $both (Spoil ((Set-Command "ProofRoundabout" "'`"' + $round + '\unins000.exe`"'") + " " +
  (Set-Command "ProofRoundabout" $round).Replace("'UninstallString'", "'InstallLocation'")))
Refused "ProofRoundabout" "user: the uninstaller .*\\sub\\\.\.\\unins000\.exe is not directly in InstallLocation"
Build "ProofNoDat" $both (Spoil "if not DeleteFile(ExpandConstant('{app}\unins000.dat')) then RaiseException('not deleted');")
Refused "ProofNoDat" "user: unins000\.dat is missing"
$emptyDat = "if not SaveStringToFile(ExpandConstant('{app}\unins000.dat'), '', False) then RaiseException('not emptied');"
Build "ProofEmptyDat" $both (Spoil $emptyDat)
Refused "ProofEmptyDat" "user: unins000\.dat beside the uninstaller is empty"
# installs somewhere else when nobody names a folder, as the manager never does
Build "ProofElsewhere" ($both + "DefaultDirName={autopf}\ProofElsewhere")
Refused "ProofElsewhere" "user: without /DIR it installs into .*\\Programs\\ProofElsewhere\\, not the standard folder .*\\Programs\\IceSuite\\ProofElsewhere"

# an uninstaller that leaves its own .dat or .exe: the manager would say that the removal wasn't finished
foreach ($left in "dat", "exe") {
  $id = "ProofLeft$left"
  Build $id $both @("[Code]", "procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);", "begin",
    "  if CurUninstallStep = usDone then begin", "    ForceDirectories(ExpandConstant('{app}'));",
    "    SaveStringToFile(ExpandConstant('{app}\unins000.$left'), 'left', False);", "  end;", "end;")
  Refused $id "user: uninstall left .*\\unins000\.$left behind"
}

# the all-users entry is checked as well: wrong only there, so only the user scope may be written
Build "ProofMachineDat" $both (Spoil "if IsAdminInstallMode then $emptyDat")
$log = Prove "ProofMachineDat" | Out-String
Write-Output $log
if ($log -notmatch "machine: unins000\.dat beside the uninstaller is empty") { throw "the all-users entry was not refused for its empty .dat" }
$scopes = (Get-Content proof\ProofMachineDat.json -Raw | ConvertFrom-Json).scopes
if (($scopes.PSObject.Properties.Name -join ",") -ne "user") { throw "a broken all-users entry was listed: $scopes" }

# a signed uninstaller needs its .msg. Signed with a certificate made here and thrown away, which nothing trusts
$cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject "CN=IceSuite proof test" -CertStoreLocation Cert:\CurrentUser\My
$sign = "$env:RUNNER_TEMP\sign.ps1"
@"
param([string] `$file)
`$ErrorActionPreference = "Stop"
`$exe = "`$file.signing.exe"   # Inno Setup hands over the uninstaller under a temporary name
Copy-Item -LiteralPath `$file `$exe
`$s = Set-AuthenticodeSignature -LiteralPath `$exe -Certificate (Get-Item Cert:\CurrentUser\My\$($cert.Thumbprint)) -HashAlgorithm SHA256
if (-not `$s.SignerCertificate) { throw "not signed: `$(`$s.StatusMessage)" }
Move-Item -LiteralPath `$exe `$file -Force
"@ | Set-Content $sign
$tool = @("/Sproof=pwsh.exe -NoProfile -File $sign `$f")
Build "ProofSigned" ($both + "SignTool=proof") @() $tool
Prove "ProofSigned"
$scopes = (Get-Content proof\ProofSigned.json -Raw | ConvertFrom-Json).scopes
if (($scopes.PSObject.Properties.Name -join ",") -ne "user,machine") { throw "a signed installer: expected both scopes, got: $scopes" }
Build "ProofNoMsg" ($both + "SignTool=proof") (Spoil "if not DeleteFile(ExpandConstant('{app}\unins000.msg')) then RaiseException('not deleted');") $tool
Refused "ProofNoMsg" "user: unins000\.msg is missing"
Build "ProofEmptyMsg" ($both + "SignTool=proof") (Spoil $emptyDat.Replace(".dat", ".msg")) $tool
Refused "ProofEmptyMsg" "user: unins000\.msg beside the uninstaller is empty"

# the uninstaller that runs is the entry's: with unins000 taken in the folder, Inno Setup writes unins001.exe
Build "ProofSecond" $both
foreach ($s in "user", "machine") {
  $dir = New-Item -ItemType Directory "$env:RUNNER_TEMP\install-ProofSecond-$s"
  "another program's" | Set-Content "$dir\unins000.dat"
}
$log = Prove "ProofSecond" | Out-String
Write-Output $log
foreach ($s in "user", "machine") {
  if ($log -notmatch "${s}: the entry's uninstaller is .*\\unins001\.exe") { throw "${s}: unins001.exe was not the uninstaller run" }
  if ($log -notmatch "${s}: uninstalled") { throw "${s}: not uninstalled" }
}
if ($wrong) { throw "slipped through:`n$($wrong -join "`n")" }
Write-Output "every wrong installer and uninstall entry was refused for its own reason"
