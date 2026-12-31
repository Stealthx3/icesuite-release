; IceSuite's shared Windows installer (Inno Setup 6), used by .github/workflows/windows.yml for every app.
; A per-user install: no admin prompt, into %LOCALAPPDATA%\Programs\IceSuite\<AppName>, with a Start menu entry and
; an uninstaller. Everything app-specific comes in as /D defines:
;
;   iscc /DAppId=IceSuite.<app> /DAppName=... /DAppVersion=... /DAppVersionNumber=X.Y.Z.0 /DAppExe=... /DSourceDir=... /DOutputDir=... /DOutputBase=...
;        [/DArch=x64|arm64] [/DPublisher=...] [/DAppUrl=...] tools/windows/installer.iss
;
; AppId must never change for an app: it is how Windows finds the installed copy to update or uninstall. It is always
; IceSuite.<catalog slug>, so the uninstall key is IceSuite.<slug>_is1, the only one the manager accepts for the app.

#ifndef AppId
  #error AppId is required
#endif
#ifndef AppName
  #error AppName is required
#endif
#ifndef AppVersion
  #error AppVersion is required
#endif
#ifndef AppVersionNumber
  #error AppVersionNumber is required (X.Y.Z.0 of AppVersion)
#endif
#ifndef AppExe
  #error AppExe is required
#endif
#ifndef SourceDir
  #error SourceDir is required
#endif
#ifndef OutputDir
  #define OutputDir "dist"
#endif
#ifndef OutputBase
  #define OutputBase AppName + "-Setup"
#endif
#ifndef Arch
  #define Arch "x64"
#endif
#ifndef Publisher
  #define Publisher "IceSuite"
#endif
#ifndef AppUrl
  #define AppUrl "https://github.com/Stealthx3"
#endif

[Setup]
AppId={#AppId}
AppName={#AppName}
AppVersion={#AppVersion}
AppVerName={#AppName} {#AppVersion}
; the installer file's own version information: the manager reads it before running anything, so an old installer
; can't pass as a new one. The text version is the whole one (0.2.0-beta.1); Windows' numeric fields hold only X.Y.Z.0
VersionInfoVersion={#AppVersionNumber}
VersionInfoTextVersion={#AppVersion}
VersionInfoProductName={#AppName}
VersionInfoProductVersion={#AppVersionNumber}
VersionInfoProductTextVersion={#AppVersion}
AppPublisher={#Publisher}
AppPublisherURL={#AppUrl}
AppSupportURL={#AppUrl}
DefaultDirName={autopf}\IceSuite\{#AppName}
DefaultGroupName=IceSuite
DisableProgramGroupPage=yes
DisableDirPage=auto
PrivilegesRequired=lowest
; per-user by default; /ALLUSERS or /CURRENTUSER on the command line (the manager's scopes) or the dialog override it
PrivilegesRequiredOverridesAllowed=commandline dialog
#if Arch == "arm64"
ArchitecturesAllowed=arm64
ArchitecturesInstallIn64BitMode=arm64
#else
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
#endif
OutputDir={#OutputDir}
OutputBaseFilename={#OutputBase}
UninstallDisplayIcon={app}\{#AppExe}
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
CloseApplications=yes

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\{#AppName}"; Filename: "{app}\{#AppExe}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\{#AppExe}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#AppExe}"; Description: "{cm:LaunchProgram,{#AppName}}"; Flags: nowait postinstall skipifsilent
