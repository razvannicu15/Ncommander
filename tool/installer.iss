; Ncommander setup: no administrator rights, one folder, one shortcut.
; iscc /DVersion=0.1.200 /DSource=<release folder> /O<output> installer.iss
#ifndef Version
  #define Version "0.1"
#endif

[Setup]
AppId={{7E1C6B0A-5B7E-4F0C-9C53-2D1C0A4E7A11}
AppName=Ncommander
AppVersion={#Version}
AppVerName=Ncommander
AppPublisher=norAz
AppPublisherURL=https://noraz.ro/ncommander/
VersionInfoVersion={#Version}.0
DefaultDirName={autopf}\Ncommander
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
DisableWelcomePage=yes
DisableProgramGroupPage=yes
DisableReadyPage=yes
DisableDirPage=no
ShowLanguageDialog=no
WizardStyle=modern
SetupIconFile=..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\Ncommander.exe
OutputBaseFilename=Ncommander-setup
Compression=lzma2/max
SolidCompression=yes
CloseApplications=yes
RestartApplications=no

[Languages]
Name: "en"; MessagesFile: "compiler:Default.isl"
Name: "ro"; MessagesFile: "Romanian.isl"

[CustomMessages]
en.DropSettings=Also delete Ncommander's settings and saved connections?
ro.DropSettings=Ștergi și setările și conexiunile salvate în Ncommander?

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"

[InstallDelete]
; An unfinished automatic update must not come back over this version.
Type: filesandordirs; Name: "{app}\update"

[Files]
Source: "{#Source}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\Ncommander"; Filename: "{app}\Ncommander.exe"
Name: "{autodesktop}\Ncommander"; Filename: "{app}\Ncommander.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\Ncommander.exe"; Description: "{cm:LaunchProgram,Ncommander}"; Flags: nowait postinstall skipifsilent

[UninstallDelete]
Type: filesandordirs; Name: "{app}\data"
Type: filesandordirs; Name: "{app}\update"
Type: files; Name: "{app}\*.dll"

[Code]
procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if (CurUninstallStep = usPostUninstall) and not UninstallSilent then
    if FileExists(ExpandConstant('{app}\Ncommander.json')) then
      if MsgBox(CustomMessage('DropSettings'), mbConfirmation, MB_YESNO or MB_DEFBUTTON2) = IDYES then
      begin
        DeleteFile(ExpandConstant('{app}\Ncommander.json'));
        RemoveDir(ExpandConstant('{app}'));
      end;
end;
