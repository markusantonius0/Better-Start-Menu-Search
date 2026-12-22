<#
.SYNOPSIS
    Runs one compatibility scenario on a clean Windows machine (used by CI).

.DESCRIPTION
    Each scenario sets up a situation other people's PCs are in, installs
    CmdPal Start Search the way a user would (silent installer, or Setup.bat
    from a folder), and checks the result, including real typing in the Start
    Menu with tests\Test-StartMenuHandoff.ahk.

    Scenarios:
      fresh                Nothing installed. Install, type in US/German/French
                           layouts, reinstall over itself, uninstall.
      existing-prereqs     PowerToys (all users) and AutoHotkey already installed,
                           Command Palette disabled, legacy PowerToys Run enabled.
      custom-hotkey        Command Palette hotkey changed to Ctrl+Shift+Space,
                           then setup re-run with Setup.bat.
      manual-unicode-path  Manual install with Setup.bat from a folder whose
                           path has spaces and non-ASCII characters.
      upgrade              Released v1.0.0 -> v1.0.1 -> this build, then uninstall.
      cmdpal-not-running   PowerToys quit: typing in Start must stay in Windows
                           Search; after PowerToys restarts the handoff works again.
      no-winget            No prerequisites and no winget: setup must fail
                           clearly and leave nothing half-configured.

    Writes logs and failure screenshots to $env:RUNNER_TEMP\compat-artifacts.
    Exit code 0 when every check passes.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('fresh', 'existing-prereqs', 'custom-hotkey', 'manual-unicode-path', 'upgrade', 'cmdpal-not-running', 'no-winget')]
    [string]$Scenario,

    # The installer built from this commit
    [Parameter(Mandatory)]
    [string]$Installer
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$RepoRoot   = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$Installer  = (Resolve-Path $Installer).Path
$WorkDir    = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { $env:TEMP }
$Artifacts  = Join-Path $WorkDir 'compat-artifacts'
New-Item -ItemType Directory -Force -Path $Artifacts | Out-Null
$env:COMPAT_ARTIFACTS = $Artifacts

$AppDir     = Join-Path $env:LOCALAPPDATA 'Programs\CmdPalStartSearch'
$StartupLnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'CmdPalStartSearch.lnk'
$SetupLog   = Join-Path $env:TEMP 'CmdPalStartSearch-Setup.log'
$UninstallKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\{6C37A8B2-AFB7-4A04-9B70-0AA245447B15}_is1'
$PTSettings = Join-Path $env:LOCALAPPDATA 'Microsoft\PowerToys\settings.json'
# The interceptor logs key events here (it inherits this through the installer)
$env:CMDPAL_STARTSEARCH_DEBUG = '1'
$DebugLog   = Join-Path $env:TEMP 'CmdPalStartSearch-debug.log'
$script:Failures = 0

# -- Reporting ------------------------------------------------------------------

function Step([string]$m) { Write-Host "`n=== $m ===" -ForegroundColor Cyan }
function Info([string]$m) { Write-Host "INFO  $m" }
function Pass([string]$m) { Write-Host "PASS  $m" -ForegroundColor Green }
function Fail([string]$m) {
    Write-Host "FAIL  $m" -ForegroundColor Red
    $script:Failures++
    Save-Screenshot "fail-$($script:Failures)"
}
function Check([bool]$Ok, [string]$m) { if ($Ok) { Pass $m } else { Fail $m } }

function Save-Screenshot([string]$Name) {
    try {
        Add-Type -AssemblyName System.Windows.Forms, System.Drawing
        $b = [System.Windows.Forms.SystemInformation]::VirtualScreen
        $bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.CopyFromScreen($b.Left, $b.Top, 0, 0, $bmp.Size)
        $bmp.Save((Join-Path $Artifacts "$Name.png"))
        $g.Dispose(); $bmp.Dispose()
    } catch { Info "screenshot failed: $($_.Exception.Message)" }
}

function Invoke-Download([string]$Url, [string]$OutFile) {
    for ($i = 1; ; $i++) {
        try { Invoke-WebRequest $Url -OutFile $OutFile; return }
        catch {
            if ($i -ge 4) { throw }
            Info "download failed ($($_.Exception.Message)), retrying"
            Start-Sleep -Seconds (5 * $i)
        }
    }
}

function Wait-Until([scriptblock]$Condition, [int]$Seconds = 60) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        if (& $Condition) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return [bool](& $Condition)
}

# -- Processes ------------------------------------------------------------------

function Get-Interceptor {
    @(Get-CimInstance Win32_Process -Filter "Name LIKE 'AutoHotkey%.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like '*PowerToys_StartSearch.ahk*' })
}

# Explorer (the taskbar and desktop): process ids and start times
function Get-Shell {
    (Get-CimInstance Win32_Process -Filter "Name = 'explorer.exe'" -ErrorAction SilentlyContinue | Sort-Object CreationDate |
        ForEach-Object { "$($_.ProcessId) $($_.CreationDate.ToString('HH:mm:ss'))" }) -join ', '
}

function Get-PowerToysExe {
    $running = Get-Process PowerToys -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($running -and $running.Path) { return $running.Path }
    foreach ($c in @((Join-Path $env:LOCALAPPDATA 'PowerToys\PowerToys.exe'), (Join-Path $env:ProgramFiles 'PowerToys\PowerToys.exe'))) {
        if (Test-Path $c) { return $c }
    }
    return $null
}

function Stop-PowerToys {
    Get-Process -Name 'PowerToys*', 'Microsoft.CmdPal.UI' -ErrorAction SilentlyContinue |
        Stop-Process -Force -ErrorAction SilentlyContinue
    Wait-Until { -not (Get-Process -Name 'PowerToys', 'Microsoft.CmdPal.UI' -ErrorAction SilentlyContinue) } 30 | Out-Null
}

function Start-PowerToys([string]$Exe = (Get-PowerToysExe)) {
    Start-Process $Exe
    Check (Wait-Until { Get-Process Microsoft.CmdPal.UI -ErrorAction SilentlyContinue } 120) 'Command Palette started with PowerToys'
    Start-Sleep -Seconds 5
    Close-PopupWindows
}

# PowerToys' first-run / settings window (and, on the ARM64 runner image, a WSL
# console window and Windows' full-screen "Choose privacy settings" page) could
# take the focus during typing tests
function Close-PopupWindows {
    # Turn the post-setup privacy page off (it is shown by CloudExperienceHost)
    $oobe = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\OOBE'
    New-Item -Path $oobe -Force -ErrorAction SilentlyContinue | Out-Null
    Set-ItemProperty -Path $oobe -Name DisablePrivacyExperience -Value 1 -Type DWord -ErrorAction SilentlyContinue
    Get-Process -Name 'PowerToys.Settings', 'PowerToys.OOBE', 'wsl', 'wslhost', 'UserOOBEBroker', 'WWAHost' -ErrorAction SilentlyContinue |
        Stop-Process -Force -ErrorAction SilentlyContinue
    # A Quick Settings / notification flyout left open by an earlier step
    # (released v1.0.1 could turn a typed "a" into Win+A). Windows restarts
    # these hosts by itself.
    Get-Process -Name 'ShellHost', 'ShellExperienceHost' -ErrorAction SilentlyContinue |
        Stop-Process -Force -ErrorAction SilentlyContinue
}

# Edit one flat JSON object (no nested braces) in a settings file, leaving the
# rest of the file byte-for-byte as the app wrote it
function Edit-JsonObject([string]$Path, [string]$Name, [scriptblock]$Edit) {
    $raw = [IO.File]::ReadAllText($Path)
    $m = [regex]::Match($raw, '"' + [regex]::Escape($Name) + '"\s*:\s*\{[^{}]*\}', 'IgnoreCase')
    if (-not $m.Success) { throw "no flat '$Name' object in $Path" }
    $brace = $m.Value.IndexOf('{')
    $obj = $m.Value.Substring($brace) | ConvertFrom-Json
    & $Edit $obj
    $text = $m.Value.Substring(0, $brace) + ($obj | ConvertTo-Json -Compress)
    [IO.File]::WriteAllText($Path, $raw.Substring(0, $m.Index) + $text + $raw.Substring($m.Index + $m.Length), [Text.UTF8Encoding]::new($false))
    return $obj
}

function Get-CmdPalSettingsPath {
    Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Packages') -Directory -Filter 'Microsoft.CommandPalette*' -ErrorAction SilentlyContinue |
        ForEach-Object { Join-Path $_.FullName 'LocalState\settings.json' } |
        Where-Object { Test-Path $_ } |
        Select-Object -First 1
}

# -- Install / uninstall --------------------------------------------------------

function Install-App([string]$Exe, [string]$Label) {
    $log = Join-Path $Artifacts "inno-$Label.log"
    Remove-Item $SetupLog -ErrorAction SilentlyContinue
    $start = Get-Date
    # Wait for the installer process only (as WinGet does), not the apps it starts
    $p = Start-Process $Exe -ArgumentList "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- /LOG=`"$log`"" -PassThru
    $null = $p.Handle
    if (-not $p.WaitForExit(15 * 60 * 1000)) {
        Fail "installer ($Label) still running after 15 minutes"
        Get-CimInstance Win32_Process | Where-Object { $_.Name -match 'powershell|winget|AutoHotkey|Setup|PowerToys|unins' } |
            ForEach-Object { Info "running: $($_.Name) $($_.CommandLine)" }
        if (Test-Path $SetupLog) { Get-Content $SetupLog -Tail 30 | ForEach-Object { Info "setup log: $_" } }
        $p.Kill()
        return -1
    }
    Info "installer ($Label) exit code $($p.ExitCode) after $([int]((Get-Date) - $start).TotalSeconds)s"
    if (Test-Path $SetupLog) { Copy-Item $SetupLog (Join-Path $Artifacts "setup-$Label.log") }
    return $p.ExitCode
}

function Uninstall-App([string]$Dir) {
    # Use the uninstaller Windows has registered (what Settings > Apps and WinGet run)
    $u = Join-Path $Dir 'unins000.exe'
    $reg = Get-ItemProperty $UninstallKey -ErrorAction SilentlyContinue
    if ($reg -and $reg.UninstallString) { $u = $reg.UninstallString.Trim('"') }
    Info "uninstaller: $u"
    if (-not (Test-Path $u)) { Fail "uninstaller not found at $u"; return }
    $p = Start-Process $u -ArgumentList '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART' -PassThru
    $null = $p.Handle
    $p.WaitForExit()
    # The Inno uninstaller re-launches itself from %TEMP%; wait for it to finish
    Wait-Until { -not (Test-Path $Dir) } 90 | Out-Null
    Start-Sleep -Seconds 2
}

# Run a .bat the way a double-click would, with stdin from NUL so its closing
# "pause" returns immediately. Returns the exit code.
function Invoke-Bat([string]$Bat, [string]$Label) {
    $out = Join-Path $Artifacts "$Label.txt"
    $p = Start-Process cmd.exe -ArgumentList "/d /c `"`"$Bat`" < NUL > `"$out`" 2>&1`"" -PassThru -WindowStyle Hidden
    $null = $p.Handle
    $p.WaitForExit()
    Get-Content $out -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "  | $_" }
    Info "$Label exit code $($p.ExitCode)"
    return $p.ExitCode
}

function Assert-Installed([string]$Dir) {
    Check (Test-Path (Join-Path $Dir 'PowerToys_StartSearch.ahk')) "script present in $Dir"
    $ini = Join-Path $Dir 'settings.ini'
    Check (Test-Path $ini) 'settings.ini written by setup'
    if (-not (Test-Path $ini)) {
        # Setup.ps1 did not finish: show why
        if (Test-Path $SetupLog) { Get-Content $SetupLog -Tail 40 | ForEach-Object { Info "setup log: $_" } }
        else { Info "no setup log at $SetupLog" }
        $inno = Get-ChildItem $Artifacts -Filter 'inno-*.log' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1
        if ($inno) { Get-Content $inno.FullName -Tail 25 | ForEach-Object { Info "installer log: $_" } }
    }
    if (Test-Path $ini) { Info "settings.ini: $((Get-Content $ini) -join ' ')" }

    Check (Test-Path $StartupLnk) 'startup shortcut exists'
    if (Test-Path $StartupLnk) {
        $sc = (New-Object -ComObject WScript.Shell).CreateShortcut($StartupLnk)
        Check (Test-Path $sc.TargetPath) "startup shortcut target exists ($($sc.TargetPath))"
        Check ($sc.Arguments -like "*$Dir\PowerToys_StartSearch.ahk*") "startup shortcut runs the script in $Dir"
    }

    Wait-Until { (Get-Interceptor).Count -ge 1 } 30 | Out-Null
    $procs = Get-Interceptor
    Check ($procs.Count -eq 1) "exactly one interceptor running (found $($procs.Count))"
    foreach ($p in $procs) { Info "interceptor: $($p.CommandLine)" }

    Check ($null -ne (Get-Process PowerToys -ErrorAction SilentlyContinue)) 'PowerToys is running'
    $cmdPalUp = Wait-Until { Get-Process Microsoft.CmdPal.UI -ErrorAction SilentlyContinue } 120
    Check $cmdPalUp 'Command Palette is running'
    if (Test-Path $SetupLog) {
        if (-not $cmdPalUp) { Get-Content $SetupLog -Tail 60 | ForEach-Object { Info "setup log: $_" } }
        elseif (Select-String -Path $SetupLog -Pattern 'Restarting PowerToys|not running anymore' -Quiet) { Info 'setup had to start or restart PowerToys at the end' }
    }
    if (-not $cmdPalUp) {
        Info "Command Palette package: $((powershell.exe -NoProfile -Command "Get-AppxPackage *CommandPalette* | ForEach-Object { `$_.PackageFullName + ' ' + `$_.Status }") -join '; ')"
    }
}

function Assert-Uninstalled([string]$Dir, [switch]$AllowEmptyFolder) {
    $left = @(if (Test-Path $Dir) { Get-ChildItem $Dir -Recurse -Force })
    if ($AllowEmptyFolder -and (Test-Path $Dir) -and $left.Count -eq 0) {
        Info "install folder is empty but still present (in use as another process's working folder)"
    } else {
        Check (-not (Test-Path $Dir)) "install folder removed ($Dir)"
    }
    $left | ForEach-Object { Info "left behind: $($_.FullName)" }
    Check (-not (Test-Path $StartupLnk)) 'startup shortcut removed'
    Check ((Get-Interceptor).Count -eq 0) 'interceptor stopped'
    Check (-not (Test-Path $UninstallKey)) 'uninstall entry removed'
}

# -- Typing tests -----------------------------------------------------------------

function Invoke-Handoff([string]$Suite, [switch]$InfoOnly, [switch]$Again) {
    Close-PopupWindows
    $interceptor = Get-Interceptor | Select-Object -First 1
    $shell = Get-Shell
    $ahk = $interceptor.ExecutablePath
    if (-not $ahk) { Fail "no interceptor running, cannot run typing suite '$Suite'"; return }
    $out = Join-Path $Artifacts "typing-$Suite-$(Get-Date -Format HHmmss).txt"
    $debugStart = if (Test-Path $DebugLog) { (Get-Content $DebugLog).Count } else { 0 }
    $p = Start-Process $ahk -ArgumentList "/ErrorStdOut `"$RepoRoot\tests\Test-StartMenuHandoff.ahk`" $Suite" `
        -PassThru -NoNewWindow -RedirectStandardOutput $out -RedirectStandardError "$out.err"
    $null = $p.Handle
    if (-not $p.WaitForExit(300000)) {
        $p.Kill()
        Get-Content $out, "$out.err" -Encoding utf8 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "  $_" }
        Fail "typing suite '$Suite' timed out"
        return
    }
    Get-Content $out, "$out.err" -Encoding utf8 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "  $_" }
    if ($p.ExitCode -ne 0 -and (Test-Path $DebugLog)) {
        Write-Host "  --- interceptor debug log for this suite ---"
        Get-Content $DebugLog | Select-Object -Skip $debugStart | Where-Object { $_ -notmatch ' check .* -> 0 ' } | ForEach-Object { Write-Host "  | $_" }
        # Raw end of the file and the interceptor processes, to tell a log that
        # stopped being written from an interceptor that stopped
        $fi = Get-Item $DebugLog
        # The running interceptor has the file open for writing
        $fs = [IO.File]::Open($DebugLog, 'Open', 'Read', 'ReadWrite')
        $ms = [IO.MemoryStream]::new(); $fs.CopyTo($ms); $fs.Dispose()
        $bytes = $ms.ToArray()
        $tail = [Text.Encoding]::UTF8.GetString($bytes, [Math]::Max(0, $bytes.Length - 300), [Math]::Min(300, $bytes.Length))
        Write-Host "  debug log: $($fi.Length) bytes, $(@(Get-Content $DebugLog).Count) lines, last written $($fi.LastWriteTime.ToString('HH:mm:ss.fff'))"
        Write-Host "  debug log tail (escaped): $(($tail -replace "`r", '\r' -replace "`n", '\n' -replace '[\x00-\x08\x0B\x0C\x0E-\x1F]', '<ctl>'))"
        Get-CimInstance Win32_Process -Filter "Name LIKE 'AutoHotkey%.exe'" |
            ForEach-Object { Write-Host "  process: $($_.ProcessId) started $($_.CreationDate.ToString('HH:mm:ss')) $($_.CommandLine)" }
    }
    # On the slow ARM64 runner Windows can run the Startup folder minutes after
    # sign-in. Its shortcut then replaces the running interceptor in the middle
    # of a case. That happens once, so run the suite again.
    $now = Get-Interceptor | Select-Object -First 1
    $shellAfter = Get-Shell
    if ($shellAfter -ne $shell) { Info "Explorer changed during the suite: [$shell] -> [$shellAfter]" }
    if ($p.ExitCode -ne 0) {
        Get-WinEvent -FilterHashtable @{ LogName = 'Application'; Id = 1000, 1002; StartTime = (Get-Date).AddMinutes(-10) } -ErrorAction SilentlyContinue |
            Select-Object -First 6 | ForEach-Object { Info "crash log $($_.TimeCreated.ToString('HH:mm:ss')): $((($_.Message -split "`r?`n")[0..3]) -join ' | ')" }
    }
    if ($p.ExitCode -ne 0 -and -not $Again -and $now -and $now.ProcessId -ne $interceptor.ProcessId) {
        $parent = Get-CimInstance Win32_Process -Filter "ProcessId = $($now.ParentProcessId)" -ErrorAction SilentlyContinue
        Info "the interceptor was replaced during the suite (process $($interceptor.ProcessId) -> $($now.ProcessId), started by $($now.ParentProcessId) $($parent.Name) $($parent.CommandLine)); running it again"
        Invoke-Handoff $Suite -InfoOnly:$InfoOnly -Again
        return
    }
    if ($InfoOnly) { Info "typing suite '$Suite' exit code $($p.ExitCode) (not checked)" }
    else { Check ($p.ExitCode -eq 0) "typing suite '$Suite'" }
}

function Add-TestKeyboardLayouts {
    # Windows PowerShell has the International module on every Windows edition
    $cmd = '$l = Get-WinUserLanguageList; foreach ($t in ''de-DE'', ''fr-FR'') { if (-not ($l | Where-Object LanguageTag -eq $t)) { $l.Add($t) } }; ' +
           'Set-WinUserLanguageList $l -Force -WarningAction SilentlyContinue; (Get-WinUserLanguageList).LanguageTag -join '', '''
    $langs = & powershell.exe -NoProfile -NonInteractive -Command $cmd 2>&1
    Info "input languages: $langs"
}

# Machines without winget (Windows 10 LTSC, Windows Server, some managed PCs):
# install PowerToys and AutoHotkey from their official GitHub releases, the way
# a user without winget would, so the rest of the scenario can run.
function Install-PrerequisitesWithoutWinget {
    Step 'No winget here: install PowerToys and AutoHotkey from their official installers'
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }
    $headers = @{ 'User-Agent' = 'compat-test' }
    if ($env:GITHUB_TOKEN) { $headers.Authorization = "Bearer $env:GITHUB_TOKEN" }

    $pt = (Invoke-RestMethod -Headers $headers 'https://api.github.com/repos/microsoft/PowerToys/releases/latest').assets |
        Where-Object name -like "PowerToysUserSetup-*-$arch.exe" | Select-Object -First 1
    $ahk = (Invoke-RestMethod -Headers $headers 'https://api.github.com/repos/AutoHotkey/AutoHotkey/releases?per_page=20') |
        ForEach-Object { $_.assets } | Where-Object name -like 'AutoHotkey_2.*_setup.exe' | Select-Object -First 1

    foreach ($a in @(@{ Asset = $pt; Args = '/quiet /norestart' }, @{ Asset = $ahk; Args = '/silent' })) {
        $file = Join-Path $WorkDir $a.Asset.name
        Info "downloading $($a.Asset.browser_download_url)"
        Invoke-Download $a.Asset.browser_download_url $file
        $p = Start-Process $file -ArgumentList $a.Args -PassThru
        $null = $p.Handle
        $p.WaitForExit()
        Check ($p.ExitCode -eq 0) "$($a.Asset.name) installed (exit $($p.ExitCode))"
    }
}

function Show-Environment {
    $os = Get-CimInstance Win32_OperatingSystem
    Info "OS: $($os.Caption) $($os.Version) ($env:PROCESSOR_ARCHITECTURE)"
    $wg = Get-Command winget -ErrorAction SilentlyContinue
    Info "winget: $(if ($wg) { & winget --version } else { 'not available' })"
}

# -- Scenarios --------------------------------------------------------------------

try {
    Show-Environment

    switch ($Scenario) {
        'fresh' {
            if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { Install-PrerequisitesWithoutWinget }
            Step 'Silent install on a clean machine (WinGet switches)'
            Check ((Install-App $Installer 'install') -eq 0) 'installer exit code 0'
            Assert-Installed $AppDir
            $cp = Get-CmdPalSettingsPath
            if ($cp) { Info "Command Palette hotkey: $((Get-Content $cp -Raw | ConvertFrom-Json).Hotkey | ConvertTo-Json -Compress)" }

            if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64' -or $env:PROCESSOR_IDENTIFIER -like 'ARM*') {
                # This runner seems to run the Startup folder minutes after
                # sign-in, which replaces the interceptor in the middle of a test.
                # The shortcut was checked above.
                Remove-Item $StartupLnk -ErrorAction SilentlyContinue
                Info 'removed the startup shortcut for the tests that follow'
            }

            Step 'Typing in Start: US English layout'
            Invoke-Handoff 'us'

            Step 'Clicking the Start button while Command Palette is open'
            Invoke-Handoff 'click'

            Step 'Typing in Start: German and French layouts'
            Add-TestKeyboardLayouts
            Invoke-Handoff 'de'
            Invoke-Handoff 'fr'

            Step 'Reinstall over the existing install'
            Check ((Install-App $Installer 'reinstall') -eq 0) 'reinstall exit code 0'
            Assert-Installed $AppDir
            Invoke-Handoff 'us'

            Step 'Uninstall'
            Uninstall-App $AppDir
            Assert-Uninstalled $AppDir
        }

        'existing-prereqs' {
            Step 'Pre-install PowerToys (all users) and AutoHotkey v2'
            & winget install --id Microsoft.PowerToys --exact --scope machine --silent --accept-source-agreements --accept-package-agreements --disable-interactivity | Out-Host
            Check ($LASTEXITCODE -eq 0) "winget installed PowerToys for all users (exit $LASTEXITCODE)"
            & winget install --id AutoHotkey.AutoHotkey --exact --scope machine --silent --accept-source-agreements --accept-package-agreements --disable-interactivity | Out-Host
            Check ($LASTEXITCODE -eq 0) "winget installed AutoHotkey for all users (exit $LASTEXITCODE)"
            $ptExe = Join-Path $env:ProgramFiles 'PowerToys\PowerToys.exe'
            Check (Test-Path $ptExe) "PowerToys installed at $ptExe"
            Start-Process $ptExe
            Check (Wait-Until { Test-Path $PTSettings } 120) 'PowerToys created its settings file'
            Start-Sleep -Seconds 10

            Step 'Turn Command Palette off and legacy PowerToys Run on'
            Stop-PowerToys
            $enabled = Edit-JsonObject $PTSettings 'enabled' {
                param($o)
                $o | Add-Member -NotePropertyName 'CmdPal' -NotePropertyValue $false -Force
                $o | Add-Member -NotePropertyName 'PowerToys Run' -NotePropertyValue $true -Force
            }
            Info "PowerToys modules: $($enabled | ConvertTo-Json -Compress)"
            Start-Process $ptExe
            Start-Sleep -Seconds 15
            Info "Command Palette running before install: $([bool](Get-Process Microsoft.CmdPal.UI -ErrorAction SilentlyContinue))"

            Step 'Install'
            Check ((Install-App $Installer 'install') -eq 0) 'installer exit code 0'
            $log = Get-Content (Join-Path $Artifacts 'setup-install.log') -Raw -ErrorAction SilentlyContinue
            Check ($log -match 'PowerToys is installed') 'setup used the existing PowerToys'
            Check ($log -notmatch 'Installing PowerToys') 'setup did not reinstall PowerToys'
            Check ($log -match 'AutoHotkey v2 found at') 'setup used the existing AutoHotkey'
            Check ($log -match 'Enabled Command Palette') 'setup turned Command Palette on'
            Check ($log -match 'Disabled legacy PowerToys Run') 'setup turned PowerToys Run off'
            $j = Get-Content $PTSettings -Raw | ConvertFrom-Json
            Check ($j.enabled.CmdPal -eq $true) 'PowerToys settings: Command Palette on'
            Check ($j.enabled.'PowerToys Run' -eq $false) 'PowerToys settings: PowerToys Run off'
            Assert-Installed $AppDir
            Invoke-Handoff 'us'

            Step 'Uninstall keeps PowerToys and AutoHotkey'
            Uninstall-App $AppDir
            Assert-Uninstalled $AppDir
            Check (Test-Path $ptExe) 'PowerToys still installed'
        }

        'custom-hotkey' {
            Step 'Install'
            Check ((Install-App $Installer 'install') -eq 0) 'installer exit code 0'
            Assert-Installed $AppDir

            Step 'Change the Command Palette hotkey to Ctrl+Shift+Space'
            $cp = Get-CmdPalSettingsPath
            Check ([bool]$cp) "Command Palette settings file found ($cp)"
            $ptExe = Get-PowerToysExe
            Stop-PowerToys
            Info "hotkey before: $(((Get-Content $cp -Raw | ConvertFrom-Json).Hotkey) | ConvertTo-Json -Compress)"
            $hk = Edit-JsonObject $cp 'Hotkey' {
                param($o)
                foreach ($p in $o.PSObject.Properties) {
                    switch ($p.Name) {
                        'win'   { $p.Value = $false }
                        'alt'   { $p.Value = $false }
                        'ctrl'  { $p.Value = $true }
                        'shift' { $p.Value = $true }
                        'code'  { $p.Value = 32 }
                    }
                }
            }
            Info "hotkey after: $($hk | ConvertTo-Json -Compress)"
            Start-PowerToys $ptExe

            Step 'The new hotkey works right away, without re-running setup'
            Start-Sleep -Seconds 3
            Invoke-Handoff 'us'
            Invoke-Handoff 'click'

            Step 'Re-run setup with Setup.bat (the Start menu "Configure" route)'
            Check ((Invoke-Bat (Join-Path $AppDir 'Setup.bat') 'setup-bat') -eq 0) 'Setup.bat exit code 0'
            Copy-Item $SetupLog (Join-Path $Artifacts 'setup-rerun.log') -ErrorAction SilentlyContinue
            $ini = Get-Content (Join-Path $AppDir 'settings.ini') -Raw -ErrorAction SilentlyContinue
            Check ($ini -match 'Hotkey=\^\+\{Space\}') 'settings.ini has the new hotkey (^+{Space})'
            Assert-Installed $AppDir
            Invoke-Handoff 'us'

            Step 'Uninstall'
            Uninstall-App $AppDir
            Assert-Uninstalled $AppDir
        }

        'manual-unicode-path' {
            # C:\T(e-acute)st (U-umlaut)n(i-umlaut)code\Better Start Menu Search, built from
            # char codes so this file stays ASCII
            $dir = 'C:\T' + [char]0xE9 + 'st ' + [char]0xDC + 'n' + [char]0xEF + 'code\Better Start Menu Search'
            Step "Manual install with Setup.bat from '$dir'"
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
            foreach ($f in 'PowerToys_StartSearch.ahk', 'Setup.ps1', 'Setup.bat', 'Uninstall.ps1', 'Uninstall.bat') {
                Copy-Item (Join-Path $RepoRoot $f) $dir
            }
            Check ((Invoke-Bat (Join-Path $dir 'Setup.bat') 'setup-bat') -eq 0) 'Setup.bat exit code 0'
            Copy-Item $SetupLog (Join-Path $Artifacts 'setup-manual.log') -ErrorAction SilentlyContinue
            Assert-Installed $dir
            Invoke-Handoff 'us'

            Step 'Uninstall.bat'
            Check ((Invoke-Bat (Join-Path $dir 'Uninstall.bat') 'uninstall-bat') -eq 0) 'Uninstall.bat exit code 0'
            Check (-not (Test-Path $StartupLnk)) 'startup shortcut removed'
            Check ((Get-Interceptor).Count -eq 0) 'interceptor stopped'
        }

        'upgrade' {
            $released = @{}
            foreach ($v in '1.0.0', '1.0.1') {
                $f = Join-Path $WorkDir "BetterStartMenuSearch-Setup-$v.exe"
                Invoke-Download "https://github.com/markusantonius0/Better-Start-Menu-Search/releases/download/v$v/BetterStartMenuSearch-Setup-$v.exe" $f
                $released[$v] = $f
            }

            # v1.0.0 runs "winget list" without accepting the source agreements, which
            # waits forever at a hidden prompt on a machine where winget was never used.
            # Model a machine where winget has been used before.
            & winget list --accept-source-agreements --disable-interactivity | Out-Null

            Step 'Install released v1.0.0'
            $rc = Install-App $released['1.0.0'] 'v1.0.0'
            Info "v1.0.0: exit code $rc, settings.ini=$(Test-Path "$AppDir\settings.ini"), shortcut=$(Test-Path $StartupLnk), interceptors=$((Get-Interceptor).Count)"

            Step 'Upgrade to released v1.0.1'
            Check ((Install-App $released['1.0.1'] 'v1.0.1') -eq 0) 'v1.0.1 installer exit code 0'
            Assert-Installed $AppDir
            Invoke-Handoff 'us' -InfoOnly   # the released v1.0.1 has the typing bugs fixed here

            Step 'Upgrade to this build'
            Check ((Install-App $Installer 'upgrade') -eq 0) 'installer exit code 0'
            Assert-Installed $AppDir
            $reg = Get-ItemProperty $UninstallKey -ErrorAction SilentlyContinue
            Check ($null -ne $reg) "one uninstall entry, version $($reg.DisplayVersion)"
            Invoke-Handoff 'us'

            Step 'Uninstall'
            Uninstall-App $AppDir
            # PowerToys started by the v1.0.0/v1.0.1 setup keeps the install folder
            # as its working folder until it restarts, so Windows can't remove the
            # (empty) folder yet. Fixed for installs made by this version.
            Assert-Uninstalled $AppDir -AllowEmptyFolder
        }

        'cmdpal-not-running' {
            Step 'Install'
            Check ((Install-App $Installer 'install') -eq 0) 'installer exit code 0'
            Assert-Installed $AppDir
            Invoke-Handoff 'us'
            $pid1 = (Get-Interceptor | Select-Object -First 1).ProcessId

            Step 'Quit PowerToys (Command Palette stops too)'
            $ptExe = Get-PowerToysExe
            Stop-PowerToys
            Check (-not (Get-Process Microsoft.CmdPal.UI -ErrorAction SilentlyContinue)) 'Command Palette is not running'
            Start-Sleep -Seconds 5
            Invoke-Handoff 'native'

            Step 'Start PowerToys again: the handoff resumes without restarting the interceptor'
            Start-PowerToys $ptExe
            Invoke-Handoff 'us'
            $pid2 = (Get-Interceptor | Select-Object -First 1).ProcessId
            Check ($pid1 -eq $pid2) "same interceptor process ($pid1 -> $pid2)"
        }

        'no-winget' {
            Step 'Hide winget'
            $env:PATH = ($env:PATH -split ';' | Where-Object { $_ -and $_ -notmatch 'WindowsApps|DesktopAppInstaller' }) -join ';'
            Check (-not (Get-Command winget -ErrorAction SilentlyContinue)) 'winget is not on PATH'

            Step 'Install with no prerequisites and no winget'
            $rc = Install-App $Installer 'install'
            Info "installer exit code $rc"
            $log = Get-Content (Join-Path $Artifacts 'setup-install.log') -Raw -ErrorAction SilentlyContinue
            Check ($log -match 'winget is not available') 'setup log explains that winget is missing'
            $inno = Get-Content (Join-Path $Artifacts 'inno-install.log') -Raw -ErrorAction SilentlyContinue
            Check ($inno -match 'CmdPal Start Search setup did not finish') 'installer reports that setup did not finish'
            Check ((Get-Interceptor).Count -eq 0) 'no interceptor left running'
            Check (-not (Test-Path $StartupLnk)) 'no startup shortcut left behind'

            Step 'Uninstall after the failed setup'
            Uninstall-App $AppDir
            Assert-Uninstalled $AppDir
        }
    }
} catch {
    Fail "unexpected error: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"
}

Write-Host ''
if ($script:Failures) {
    Write-Host "$($script:Failures) check(s) failed in scenario '$Scenario'" -ForegroundColor Red
    exit 1
}
Write-Host "All checks passed in scenario '$Scenario'" -ForegroundColor Green
exit 0
