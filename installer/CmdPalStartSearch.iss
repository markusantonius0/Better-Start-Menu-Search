#ifndef MyAppVersion
  #define MyAppVersion "0.0.0"
#endif

#define MyAppName "CmdPal Start Search"
#define MyAppPublisher "MarkusAntonius0"
#define MyAppId "{{6C37A8B2-AFB7-4A04-9B70-0AA245447B15}"

[Setup]
AppId={#MyAppId}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
DefaultDirName={localappdata}\Programs\CmdPalStartSearch
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
; 64-bit mode so {sys} is the real System32 and Setup.ps1 runs in 64-bit
; PowerShell (32-bit PowerShell sees "Program Files (x86)" as Program Files)
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputBaseFilename=BetterStartMenuSearch-Setup-{#MyAppVersion}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
LicenseFile=..\LICENSE
UninstallDisplayName={#MyAppName}

[Files]
Source: "..\PowerToys_StartSearch.ahk"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\Setup.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\Setup.bat"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\Uninstall.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\Uninstall.bat"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\README.md"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
; Setup.bat keeps its window open, so the result can be read
Name: "{group}\Configure CmdPal Start Search"; Filename: "{app}\Setup.bat"; WorkingDir: "{app}"
Name: "{group}\Uninstall CmdPal Start Search"; Filename: "{uninstallexe}"

[UninstallRun]
Filename: "{sys}\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\Uninstall.ps1"""; WorkingDir: "{app}"; Flags: runhidden waituntilterminated; RunOnceId: "CmdPalStartSearchUninstall"

[UninstallDelete]
; Written by Setup.ps1 at install time, so Inno Setup doesn't track it
Type: files; Name: "{app}\settings.ini"

[Code]
// Run Setup.ps1 (installs prerequisites, starts the interceptor) and report
// when it fails, instead of finishing as if everything worked. The message is
// suppressed in silent installs (/SUPPRESSMSGBOXES, e.g. WinGet) but logged.
procedure CurStepChanged(CurStep: TSetupStep);
var
  ResultCode: Integer;
  Started, PrevRedirection: Boolean;
  Msg, OldUninstaller: String;
begin
  if CurStep <> ssPostInstall then
    Exit;

  // v1.0.0 installed in 32-bit mode and has its own uninstaller (unins000).
  // Later versions register a new one, so the old one would be left behind
  // when uninstalling. Remove it once a newer uninstaller is registered.
  OldUninstaller := ExpandConstant('{app}\unins000.exe');
  if (CompareText(ExpandConstant('{uninstallexe}'), OldUninstaller) <> 0) and FileExists(OldUninstaller) then
  begin
    DeleteFile(OldUninstaller);
    DeleteFile(ExpandConstant('{app}\unins000.dat'));
    Log('Removed the uninstaller left by an older version: ' + OldUninstaller);
  end;

  WizardForm.StatusLabel.Caption := 'Configuring CmdPal Start Search (this can take a few minutes the first time)...';
  // Use 64-bit PowerShell: 32-bit PowerShell sees "Program Files (x86)" as Program Files
  PrevRedirection := EnableFsRedirection(False);
  try
    Started := Exec(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
      '-NoProfile -ExecutionPolicy Bypass -File "' + ExpandConstant('{app}\Setup.ps1') + '"',
      ExpandConstant('{app}'), SW_HIDE, ewWaitUntilTerminated, ResultCode);
  finally
    EnableFsRedirection(PrevRedirection);
  end;

  if Started and (ResultCode = 0) then
  begin
    Log('CmdPal Start Search setup finished');
    Exit;
  end;

  if not Started then
    ResultCode := -1;
  Msg := 'CmdPal Start Search setup did not finish (exit code ' + IntToStr(ResultCode) + ').';
  Log(Msg + ' Details: ' + ExpandConstant('{%TEMP}') + '\CmdPalStartSearch-Setup.log');
  SuppressibleMsgBox(Msg + #13#10#13#10 +
    'The files are installed, but the Start menu integration is not running yet.' + #13#10#13#10 +
    'Details are in ' + ExpandConstant('{%TEMP}') + '\CmdPalStartSearch-Setup.log' + #13#10 +
    'To try again, open Start > "Configure CmdPal Start Search".',
    mbError, MB_OK, IDOK);
end;
