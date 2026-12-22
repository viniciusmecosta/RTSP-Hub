#ifndef AppVersion
#define AppVersion "1.0.0"
#endif

[Setup]
AppId={{2B5542C7-8A4D-4A4D-9808-52CA24710EC8}
AppName=RTSP Hub
AppVersion={#AppVersion}
AppVerName=RTSP Hub {#AppVersion}
AppPublisher=RTSP Hub
AppPublisherURL=https://github.com/viniciusmecosta/RTSP-Hub
AppUpdatesURL=https://github.com/viniciusmecosta/RTSP-Hub/releases
VersionInfoVersion={#AppVersion}
VersionInfoProductName=RTSP Hub
VersionInfoDescription=Instalador do RTSP Hub
MinVersion=10.0
DefaultDirName={autopf}\RTSP Hub
DefaultGroupName=RTSP Hub
OutputDir=..\dist
OutputBaseFilename=RTSP-Hub-Setup-{#AppVersion}-x64
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequired=lowest
Compression=lzma2/ultra64
SolidCompression=yes
CloseApplications=yes
RestartApplications=no
DisableProgramGroupPage=yes
WizardStyle=modern
SetupIconFile=..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\rtsp_hub.exe
UninstallDisplayName=RTSP Hub

[Languages]
Name: "brazilianportuguese"; MessagesFile: "compiler:Languages\BrazilianPortuguese.isl"
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Criar atalho na área de trabalho"; GroupDescription: "Atalhos:"; Flags: unchecked
Name: "startup"; Description: "Iniciar automaticamente com o Windows"; GroupDescription: "Inicialização:"; Flags: unchecked

[Files]
Source: "..\build\windows\x64\runner\Release\*"; DestDir: "{app}"; Excludes: "\rtsp_ffi.dll"; Flags: recursesubdirs createallsubdirs ignoreversion
#ifndef WithoutRtspFfi
Source: "..\build\windows\x64\runner\Release\rtsp_ffi.dll"; DestDir: "{app}"; Flags: ignoreversion
#endif

[InstallDelete]
Type: filesandordirs; Name: "{app}\data\flutter_assets"
#ifdef WithoutRtspFfi
Type: files; Name: "{app}\rtsp_ffi.dll"
#endif

[Icons]
Name: "{group}\RTSP Hub"; Filename: "{app}\rtsp_hub.exe"
Name: "{autodesktop}\RTSP Hub"; Filename: "{app}\rtsp_hub.exe"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "RTSP Hub"; ValueData: """{app}\rtsp_hub.exe"""; Tasks: startup; Flags: uninsdeletevalue

[Run]
Filename: "{app}\rtsp_hub.exe"; Description: "Abrir RTSP Hub"; Flags: postinstall nowait skipifsilent
