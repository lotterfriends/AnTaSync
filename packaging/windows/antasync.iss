; The installer for Windows, see build.sh. Installs for the current user, without administrator rights.

[Setup]
AppId=io.github.lotterfriends.antasync
AppName=AnTaSync
AppVersion={#Version}
AppPublisher=lotterfriends
AppPublisherURL=https://antasync.de
AppSupportURL=https://github.com/lotterfriends/AnTaSync/issues
SourceDir=..\..
OutputDir=dist
OutputBaseFilename=antasync-windows-x64-setup
SetupIconFile=app\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\antasync.exe
LicenseFile=LICENSE
DefaultDirName={autopf}\AnTaSync
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
WizardStyle=modern
Compression=lzma2/max
SolidCompression=yes
; A running AnTaSync is closed before its files are replaced.
CloseApplications=force
RestartApplications=no

[InstallDelete]
Type: filesandordirs; Name: "{app}\data"

[Files]
Source: "app\build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs

[Icons]
Name: "{autoprograms}\AnTaSync"; Filename: "{app}\antasync.exe"

[Registry]
; Set by the app, if it is to start with Windows.
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: none; ValueName: "AnTaSync"; Flags: uninsdeletevalue dontcreatekey

[Run]
Filename: "{app}\antasync.exe"; Description: "{cm:LaunchProgram,AnTaSync}"; Flags: nowait postinstall skipifsilent

[UninstallRun]
Filename: "{sys}\taskkill.exe"; Parameters: "/f /im antasync.exe"; Flags: runhidden; RunOnceId: "StopApp"
