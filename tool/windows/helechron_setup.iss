; Helechron Windows 安装包脚本（简体中文，支持 ARM64 / x64）
; 编译示例：
;   iscc /DAppVersion=0.2.1 /DArchMode=arm64 /DSourceDir="D:\Helechron\build\windows\arm64\runner\Release" /DOutputDir="D:\Helechron\build\dist" tool\windows\helechron_setup.iss

#ifndef AppVersion
  #define AppVersion "0.2.2"
#endif

#ifndef ArchMode
  #define ArchMode "arm64"
#endif

#ifndef SourceDir
  #define SourceDir "..\..\build\windows\arm64\runner\Release"
#endif

#ifndef OutputDir
  #define OutputDir "..\..\build\dist"
#endif

#define MyAppName "Helechron"
#define MyAppDisplayName "Helechron"
#define MyAppPublisher "胡天泽"
#define MyAppURL "https://github.com/Kepler16f/Helechron"
#define MyAppExeName "celechron.exe"

[Setup]
AppId={{9B2D3E1C-6A84-4C9E-B1D5-8E7A19F4C302}
AppName={#MyAppDisplayName}
AppVersion={#AppVersion}
AppVerName={#MyAppDisplayName} {#AppVersion}
AppPublisher={#MyAppPublisher}
AppPublisherURL={#MyAppURL}
AppSupportURL={#MyAppURL}
AppUpdatesURL={#MyAppURL}
DefaultDirName={autopf}\{#MyAppName}
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
LicenseFile=..\..\LICENSE
OutputDir={#OutputDir}
OutputBaseFilename=Helechron_{#AppVersion}_windows_{#ArchMode}_setup
SetupIconFile=..\..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#MyAppExeName}
UninstallDisplayName={#MyAppDisplayName}
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
CloseApplications=yes
CloseApplicationsFilter=*.exe,*.dll
RestartApplications=no
#if ArchMode == "arm64"
ArchitecturesAllowed=arm64
ArchitecturesInstallIn64BitMode=arm64
#else
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
#endif

[Languages]
Name: "chinesesimplified"; MessagesFile: "ChineseSimplified.isl"

[Messages]
WelcomeLabel1=欢迎使用 [name] 安装向导
WelcomeLabel2=本程序将在您的计算机上安装 [name/ver]（{#ArchMode} 架构）。%n%n日程一览 · 课表查看 · DDL 助手 · 成绩查询 · 智云课堂。%n%n建议在继续之前关闭已运行的 Helechron 实例。
FinishedHeadingLabel=已完成 [name] 安装
FinishedLabelNoIcons=安装程序已在您的计算机上成功安装 [name]。
FinishedLabel=安装程序已在您的计算机上成功安装 [name]。您可以从桌面快捷方式或开始菜单启动本应用。

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式(&D)"; GroupDescription: "附加任务："

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\{#MyAppDisplayName}"; Filename: "{app}\{#MyAppExeName}"; Comment: "Helechron 浙大日程与学业助手"
Name: "{autodesktop}\{#MyAppDisplayName}"; Filename: "{app}\{#MyAppExeName}"; Tasks: desktopicon; Comment: "Helechron 浙大日程与学业助手"

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "立即启动 {#MyAppDisplayName}"; Flags: nowait postinstall skipifsilent

[UninstallDelete]
Type: filesandordirs; Name: "{app}"
