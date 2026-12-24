; UpdateScan Commercial-Ready Inno Setup 6 Installer Script
; Works seamlessly with UpdateScan v3.17+ Dual-Mode Data Directory (%LOCALAPPDATA%\UpdateScan when installed under Program Files)

#ifndef MyAppVersion
  #define MyAppVersion "3.27"
#endif
#define MyAppName "UpdateScan"
#define MyAppPublisher "UpdateScan Contributors"
#define MyAppExeName "UpdateScan.exe"

[Setup]
AppId={{8F6E4A72-5C1D-4E9B-9A31-2D8F7C4E19B0}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppVerName={#MyAppName} v{#MyAppVersion}
AppPublisher={#MyAppPublisher}
DefaultDirName={autopf}\{#MyAppName}
DefaultGroupName={#MyAppName}
PrivilegesRequired=admin
PrivilegesRequiredOverridesAllowed=dialog
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
DisableProgramGroupPage=yes
SetupIconFile=..\UpdateScan.ico
UninstallDisplayIcon={app}\{#MyAppExeName}
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern
OutputDir=..\dist
OutputBaseFilename=UpdateScan-Setup-v{#MyAppVersion}
CloseApplications=yes

[Languages]
#define CnIsl CompilerPath + "Languages\ChineseSimplified.isl"
#if FileExists(CnIsl)
Name: "chinesesimplified"; MessagesFile: "compiler:Languages\ChineseSimplified.isl"
#endif
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"

[Files]
Source: "..\UpdateScan.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\UpdateScan.Host.cs"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\UpdateScanGUI.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\UpdateScan.Shared.psm1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\UpdateScan.Mcp.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\UpdateScan.Resources.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\UpdateScan.PaviseUpdate.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\UpdateScan.ElevatedInstall.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\Check-Updates.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\Config.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\Menu.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\PCTools.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\PCTools.vbs"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\UpdateScan.vbs"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\Run-DailyScan.vbs"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\Register-DailyTask.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\Repair-UpdateTask.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\appdb.json"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\UpdateScan.ico"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\PCTools.ico"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\UpdateScan.Dragon.png"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\UpdateScan.WhiteDragon.gif"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\UpdateScan.WhiteDragon.LICENSE.txt"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\README.md"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\Modules\*.ps1"; DestDir: "{app}\Modules"; Flags: ignoreversion

[Icons]
Name: "{autoprograms}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; IconFilename: "{app}\UpdateScan.ico"
Name: "{autoprograms}\PC 助手 (UpdateScan)"; Filename: "wscript.exe"; Parameters: """{app}\PCTools.vbs"""; WorkingDir: "{app}"; IconFilename: "{app}\PCTools.ico"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; IconFilename: "{app}\UpdateScan.ico"; Tasks: desktopicon

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "{cm:LaunchProgram,{#StringChange(MyAppName, '&', '&&')}}"; Flags: nowait postinstall skipifsilent

[UninstallRun]
Filename: "schtasks.exe"; Parameters: "/Delete /TN ""Daily-UpdateScan"" /F"; Flags: runhidden; RunOnceId: "RemoveDailyUpdateScanTask"
