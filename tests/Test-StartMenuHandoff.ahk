#Requires AutoHotkey v2.0
#SingleInstance Off
; ==============================================================================
; End-to-end test of the Start Menu -> Command Palette handoff, done the way a
; user does it: open Start, type a query quickly, and check what ends up in
; Command Palette's search box.
;
; Usage:  AutoHotkey64.exe /ErrorStdOut Test-StartMenuHandoff.ahk [suite]
;   us      US English layout (default)
;   de      German QWERTZ layout: umlauts, Z position, Shift+7 = /, AltGr+Q = @
;   fr      French AZERTY layout: digits need Shift, e-acute and ( are unshifted
;   click   Clicking the Start button closes Command Palette without opening Start,
;            and so does the Windows key
;   native  Command Palette is NOT running: typing must stay in Windows Search
;
; Keys are sent at SendLevel 1, so the interceptor (a separate AHK process
; whose hotkeys have InputLevel 0) treats them like physical typing.
; Set COMPAT_ARTIFACTS to a folder to get a screenshot of each failure.
; Exit code: 0 = all cases passed, 1 = a case failed. Results go to stdout.
; ==============================================================================

FileEncoding "UTF-8"
Log(msg) => FileAppend(msg "`n", "*")
Quote(s) => "[" s "]"

; An unexpected error would otherwise show a message box and hang the suite
OnError(SuiteOnError)
SuiteOnError(e, mode) {
    Log("ERROR  " e.Message " | what=" e.What " | line=" e.Line (e.HasProp("Extra") && e.Extra != "" ? " | " e.Extra : ""))
    ExitApp 3
}
; Never outlive the harness's timeout without saying where it was
SetTimer(() => (Log("ERROR  suite still running after 4.75 minutes (active: " ActiveProcess() ")"), ExitApp(4)), -285000)

global Failures := 0
global ArtifactsDir := EnvGet("COMPAT_ARTIFACTS")
global CmdPal := "ahk_exe Microsoft.CmdPal.UI.exe"

; The ARM64 runner image keeps popping up a WSL console window and Windows'
; full-screen privacy settings page, which take the focus; keep closing them
ClosePopups() {
    for exe in ["wsl.exe", "wslhost.exe", "UserOOBEBroker.exe", "WWAHost.exe", "SystemPropertiesPerformance.exe"]
        while ProcessExist(exe)
            ProcessClose exe
}
SetTimer ClosePopups, 250

SendLevel 1
SetKeyDelay 30, 10
SetStoreCapsLockMode false  ; type as a user would, with CapsLock in effect

; Each case: [keys to type (Send syntax), expected search box text, description,
;             optional "capslock" to type with CapsLock on]
Suites := Map(
    "us", {klid: "00000409", cases: [
        ["{Raw}calc",       "calc",      "lowercase word"],
        ["{Raw}Notepad 2",  "Notepad 2", "shifted first letter, space and digit"],
        ["{Raw}1+1=2",      "1+1=2",     "digit first, shifted symbol in the rest"],
        ["{Raw}(test)",     "(test)",    "shifted symbol first"],
        ["calx{Backspace}c", "calc",     "Backspace typed during the switch"],
        ["{vk43}{vk41}{vk4C}{vk43}", "CALC", "CapsLock on (keys c-a-l-c)", "capslock"]
    ]},
    "de", {klid: "00000407", cases: [
        ["{Raw}zahl",       "zahl",      "Z (swapped with Y on QWERTZ) first"],
        ["{Raw}öffnen",     "öffnen",    "umlaut key first"],
        ["{Raw}/pfad",      "/pfad",     "Shift+7 (= /) first"],
        ["{LCtrl down}{RAlt down}q{RAlt up}{LCtrl up}{Raw}mail", "@mail", "AltGr+Q (= @) first"],
        ["{Raw}mail@web",   "mail@web",  "AltGr symbol in the rest"],
        ["{Raw}Größe",      "Größe",     "umlaut and sharp s in the rest"],
        ["{vkDC}{Raw}a",    "â",         "dead key ^ first, then a"]
    ]},
    "fr", {klid: "0000040C", cases: [
        ["{Raw}azerty",    "azerty",    "A (swapped with Q on AZERTY) first"],
        ["{Raw}école",     "école",     "e-acute (unshifted 2 key) first"],
        ["{Raw}1er",       "1er",       "digit (Shift+& key) first"],
        ["{Raw}(test)",    "(test)",    "( (unshifted 5 key) first"]
    ]}
)

suiteName := A_Args.Length ? A_Args[1] : "us"
if (suiteName = "native") {
    NativeCase()
} else if (suiteName = "click") {
    ClickCases()
} else if Suites.Has(suiteName) {
    suite := Suites[suiteName]
    Log("Suite " suiteName " (keyboard layout " suite.klid ")")
    for c in suite.cases
        RunCase(c[1], c[2], c[3], suite.klid, c.Length >= 4 && c[4] = "capslock")
    CloseAll()
    SwitchLayoutOnTaskbar("00000409")
} else {
    Log("Unknown suite: " suiteName)
    ExitApp 2
}
Log(Failures ? "RESULT  " Failures " case(s) failed" : "RESULT  all cases passed")
ExitApp Failures ? 1 : 0

; --- Cases ---------------------------------------------------------------------

RunCase(keys, expected, desc, klid, capsLock := false) {
    CloseAll()
    SwitchLayoutOnTaskbar(klid)
    SetCapsLockState capsLock ? "On" : "Off"

    if !OpenStart()
        return CaseFail(desc, "Start Menu did not open" StartDiagnostics())
    Sleep 600
    if !SwitchLayout(klid)
        return CaseFail(desc, "keyboard layout " klid " is not active in Start (active: " ActiveLayout() ")")

    t0 := A_TickCount
    SendEvent keys
    Log("      " desc ": typed " keys " at " t0 "-" A_TickCount)
    if !WinWaitActive(CmdPal, , 6)
        return CaseFail(desc, "Command Palette did not become active (active: " ActiveProcess() ")")
    Sleep 1200
    ; A hidden (cloaked) Command Palette can still be the active window and
    ; take the text, but the user doesn't see it
    if !PaletteVisible()
        return CaseFail(desc, "Command Palette has the focus but isn't on screen")

    got := ReadSearchText()
    if (got == expected)
        Log("PASS  " desc ": " Quote(got))
    else
        CaseFail(desc, "search box contained " Quote(got) ", expected " Quote(expected))
}

; Command Palette is not running: Start must keep the focus and Windows Search
; must get the text, exactly as if the interceptor were not installed.
NativeCase() {
    desc := "typing in Start while Command Palette is not running"
    if ProcessExist("Microsoft.CmdPal.UI.exe")
        Log("NOTE  Command Palette is running; this suite expects it to be stopped")
    CloseAll()
    SwitchLayoutOnTaskbar("00000409")

    if !OpenStart()
        return CaseFail(desc, "Start Menu did not open" StartDiagnostics())
    Sleep 600

    SendEvent "{Raw}calc"
    t0 := A_TickCount
    while (A_TickCount - t0 < 2500) {
        if !IsStartActive()
            return CaseFail(desc, "Start/Search lost the focus " (A_TickCount - t0) "ms after typing (active: " ActiveProcess() ")")
        Sleep 50
    }
    Log("PASS  " desc ": Start/Search kept the focus")

    got := ReadSearchText()
    if (got = "")
        Log("INFO  could not read the Windows Search box")
    else if (got == "calc")
        Log("PASS  Windows Search box contains " Quote(got))
    else
        CaseFail(desc, "Windows Search box contained " Quote(got) ", expected [calc]")
    CloseAll()
}

; Clicking the Start button
ClickCases() {
    CoordMode "Mouse", "Screen"
    SwitchLayoutOnTaskbar("00000409")
    if !(pos := StartButtonPosition())
        return CaseFail("clicking Start", "could not find the Start button")
    Log("      Start button at " pos.x "," pos.y)

    ; Without Command Palette, the click must work as always
    desc := "Start button opens Start when Command Palette is closed"
    CloseAll()
    ClosePopups()
    ClickAt(pos)
    if !WaitStart(5)
        CaseFail(desc, "Start did not open" StartDiagnostics())
    else
        Log("PASS  " desc)

    Loop 2 {
        desc := "Start button closes Command Palette (round " A_Index ")"
        if !OpenPalette("calc")
            return CaseFail(desc, "Command Palette did not open (active: " ActiveProcess() ")")
        Log("      clicking Start at " A_TickCount)
        ClickAt(pos)
        t0 := A_TickCount, opened := false
        while (A_TickCount - t0 < 2500) {
            if IsStartActive()
                opened := true
            Sleep 20
        }
        if opened
            CaseFail(desc, "Start opened")
        else if WinActive(CmdPal)
            CaseFail(desc, "Command Palette is still open")
        else
            Log("PASS  " desc)
    }

    desc := "Start button opens Start again afterwards"
    ClickAt(pos)
    if !WaitStart(5)
        CaseFail(desc, "Start did not open" StartDiagnostics())
    else
        Log("PASS  " desc)

    Loop 3 {
        desc := "Windows key closes Command Palette (round " A_Index ")"
        if !OpenPalette("calc")
            return CaseFail(desc, "Command Palette did not open (active: " ActiveProcess() ")")
        Log("      pressing the Windows key at " A_TickCount)
        key := A_Index = 3 ? "RWin" : "LWin"
        Send "{" key " down}"
        Sleep 50   ; a quick tap by a person
        Send "{" key " up}"
        t0 := A_TickCount, opened := false
        while (A_TickCount - t0 < 2500) {
            if IsStartActive()
                opened := true
            Sleep 20
        }
        if opened
            CaseFail(desc, "Start opened" (IsStartActive() ? "" : " for a moment"))
        else if PaletteVisible()
            CaseFail(desc, "Command Palette is still open")
        else
            Log("PASS  " desc)
    }

    desc := "Windows key opens Start again afterwards"
    Send "{LWin}"
    if !WaitStart(5)
        CaseFail(desc, "Start did not open" StartDiagnostics())
    else
        Log("PASS  " desc)

    desc := "Win+R still works while Command Palette is open"
    if !OpenPalette("calc")
        return CaseFail(desc, "Command Palette did not open (active: " ActiveProcess() ")")
    Send "#r"
    if WinWaitActive("ahk_class #32770 ahk_exe explorer.exe", , 5) {
        Log("PASS  " desc)
        Send "{Escape}"
        Sleep 300
    } else {
        CaseFail(desc, "the Run dialog did not open (active: " ActiveProcess() ")")
    }

    desc := "clicking inside Command Palette still works"
    if !OpenPalette("calc")
        return CaseFail(desc, "Command Palette did not open (active: " ActiveProcess() ")")
    WinGetPos &x, &y, &w, , CmdPal
    ClickAt({x: x + w // 3, y: y + 30})
    Sleep 500
    if !WinActive(CmdPal)
        return CaseFail(desc, "Command Palette closed (active: " ActiveProcess() ")")
    got := ReadSearchText()
    if (got == "calc")
        Log("PASS  " desc)
    else
        CaseFail(desc, "search box contained " Quote(got) ", expected [calc]")

    ; Its settings window is an ordinary window: Start must open from there
    desc := "Start button opens Start from Command Palette's settings"
    Send "^,"
    Sleep 4000
    for hwnd in WinGetList(CmdPal)
        try Log("INFO  window " Quote(WinGetTitle(hwnd)) " exstyle=" Format("{:#x}", WinGetExStyle(hwnd)) (WinActive(hwnd) ? " active" : ""))
    if !(WinActive(CmdPal) && InStr(WinGetTitle("A"), "Settings")) {
        Log("INFO  settings window did not open; not checked")
    } else {
        settings := WinExist("A")
        ClickAt(pos)
        if !WaitStart(5)
            CaseFail(desc, "Start did not open (active: " ActiveProcess() ")")
        else
            Log("PASS  " desc)
        try WinClose settings
    }
    CloseAll()
}

PaletteVisible() {
    if !(hwnd := WinActive(CmdPal))
        return false
    cloaked := 0
    DllCall("dwmapi\DwmGetWindowAttribute", "Ptr", hwnd, "UInt", 14, "UInt*", &cloaked, "UInt", 4)   ; DWMWA_CLOAKED
    return !cloaked
}

OpenPalette(text) {
    CloseAll()
    if !OpenStart()
        return false
    Sleep 600
    SendEvent "{Raw}" text
    if !WinWaitActive(CmdPal, , 6)
        return false
    Sleep 1200
    if PaletteVisible()
        return true
    Log("NOTE  Command Palette opened and then closed by itself")
    return false
}

ClickAt(pos) {
    MouseMove pos.x, pos.y, 5
    Sleep 200
    SendEvent "{LButton down}"
    Sleep 60
    SendEvent "{LButton up}"
}

; Center of the Start button, found independently of the interceptor
StartButtonPosition() {
    file := A_Temp "\start-button.txt"
    try FileDelete file
    ps := "Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes;"
        . "$A=[System.Windows.Automation.AutomationElement];"
        . "$t=$A::FromHandle([IntPtr]" DllCall("FindWindow", "Str", "Shell_TrayWnd", "Ptr", 0, "Ptr") ");"
        . "$b=$null;foreach($p in @(@($A::AutomationIdProperty,'StartButton'),@($A::NameProperty,'Start'))){"
        . "if(-not $b){$b=$t.FindFirst('Descendants',(New-Object System.Windows.Automation.PropertyCondition($p[0],$p[1])))}};"
        . "$r=$b.Current.BoundingRectangle;"
        . "[IO.File]::WriteAllText('" file "',('{0} {1}' -f [int]($r.X+$r.Width/2),[int]($r.Y+$r.Height/2)))"
        . ";[IO.File]::AppendAllText('" file "',(' '+$b.Current.AutomationId+'|'+$b.Current.Name+'|'+$b.Current.ClassName+'|'+$b.Current.FrameworkId))"
    Loop 20 {  ; the taskbar can take a while after Explorer restarted
        try FileDelete file
        try RunWait 'powershell.exe -NoProfile -NonInteractive -Command "' ps '"', , "Hide"
        try {
            text := FileRead(file)
            Log("      Start button (AutomationId|Name|Class|Framework): " text)
            parts := StrSplit(text, " ")
            if (Integer(parts[1]) > 0 && Integer(parts[2]) > 0)
                return {x: Integer(parts[1]), y: Integer(parts[2])}
        }
        Sleep 2000
    }
    return 0
}

CaseFail(desc, why) {
    global Failures
    Failures += 1
    Log("FAIL  " desc ": " why)
    Screenshot("fail-" A_TickCount)
    CloseAll()
}

; --- Helpers -------------------------------------------------------------------

; SearchApp.exe is Windows 10's search; SearchHost.exe is Windows 11's
IsStartActive() {
    return WinActive("ahk_exe StartMenuExperienceHost.exe") || WinActive("ahk_exe SearchHost.exe") || WinActive("ahk_exe SearchApp.exe")
}

; Open Start with the Win key; if that doesn't work, try Ctrl+Esc, then the
; taskbar's "open Start" system command
OpenStart() {
    ClosePopups()
    ; The CI runner's own console window can pop up over everything
    for win in ["ahk_exe hosted-compute-agent.exe", "ahk_exe WindowsTerminal.exe", "ahk_class ConsoleWindowClass"]
        for hwnd in WinGetList(win)
            try (WinGetMinMax(hwnd) != -1) && WinMinimize(hwnd)
    Send "{LWin}"
    if WaitStart(5)
        return true
    Log("NOTE  Win key did not open Start" StartDiagnostics() "; trying Ctrl+Esc")
    Send "^{Esc}"
    if WaitStart(5)
        return true
    Log("NOTE  Ctrl+Esc did not open Start; trying the taskbar's SC_TASKLIST command")
    try PostMessage 0x112, 0xF130, 0, , "ahk_class Shell_TrayWnd"   ; WM_SYSCOMMAND, SC_TASKLIST
    return WaitStart(5)
}

; What is on screen, for when Start does not open
StartDiagnostics() {
    info := ""
    try info .= " | active: " WinGetProcessName("A") " class=" WinGetClass("A") " title=" WinGetTitle("A")
    for exe in ["StartMenuExperienceHost.exe", "SearchHost.exe", "SearchApp.exe", "ShellExperienceHost.exe"] {
        info .= " | " exe ": " (ProcessExist(exe) ? "running" : "not running")
        for hwnd in WinGetList("ahk_exe " exe) {
            try info .= " [" WinGetClass(hwnd) (DllCall("IsWindowVisible", "Ptr", hwnd) ? " visible" : "") "]"
        }
    }
    return info
}

WaitStart(seconds) {
    deadline := A_TickCount + seconds * 1000
    while (A_TickCount < deadline) {
        if IsStartActive()
            return true
        Sleep 50
    }
    return false
}

ActiveProcess() {
    try return WinGetProcessName("A")
    return "nothing"
}

ReadSearchText() {
    A_Clipboard := ""
    SendLevel 0
    Send "^a^c"
    SendLevel 1
    ClipWait 2
    return A_Clipboard
}

; Clear Command Palette's search box and close it, and close Start.
CloseAll() {
    SendLevel 0
    SetCapsLockState "Off"
    ; AltGr presses can leave Ctrl/Alt logically down on AltGr layouts
    for k in ["LCtrl", "RCtrl", "LAlt", "RAlt", "LShift", "RShift"]
        if GetKeyState(k)
            Send "{Blind}{" k " up}"
    if WinActive(CmdPal) {
        Send "^a{Delete}"
        Sleep 100
    }
    Loop 3 {
        if !WinActive(CmdPal) && !IsStartActive()
            break
        Send "{Escape}"
        Sleep 300
    }
    SendLevel 1
    Sleep 300
}

; Language ID (low word of the HKL) of the foreground window's thread
ActiveLayout() {
    hwnd := WinExist("A")
    if !hwnd
        return "none"
    tid := DllCall("GetWindowThreadProcessId", "Ptr", hwnd, "Ptr", 0, "UInt")
    return Format("{:04X}", DllCall("GetKeyboardLayout", "UInt", tid, "Ptr") & 0xFFFF)
}

; Switch the input layout the way the language switcher does: ask the
; foreground window to change it. With Windows' default per-user input mode
; the new layout then applies to every window, Start and Command Palette too.
SwitchLayout(klid) {
    lang := SubStr(klid, -4)
    if (ActiveLayout() = lang)
        return true
    hkl := DllCall("LoadKeyboardLayout", "Str", klid, "UInt", 1, "Ptr")  ; KLF_ACTIVATE
    Loop 3 {
        try PostMessage 0x50, 0, hkl, , "A"  ; WM_INPUTLANGCHANGEREQUEST
        Loop 10 {
            Sleep 100
            if (ActiveLayout() = lang)
                return true
        }
    }
    return false
}

SwitchLayoutOnTaskbar(klid) {
    try WinActivate "ahk_class Shell_TrayWnd"
    Sleep 200
    SwitchLayout(klid)
}

Screenshot(name) {
    if (ArtifactsDir = "")
        return
    file := ArtifactsDir "\" name ".png"
    ps := "Add-Type -AssemblyName System.Windows.Forms,System.Drawing;"
        . "$b=[System.Windows.Forms.SystemInformation]::VirtualScreen;"
        . "$m=New-Object System.Drawing.Bitmap $b.Width,$b.Height;"
        . "$g=[System.Drawing.Graphics]::FromImage($m);"
        . "$g.CopyFromScreen($b.Left,$b.Top,0,0,$m.Size);"
        . "$m.Save('" file "')"
    static thumbnails := 0
    if (thumbnails < 2) {
        thumbnails += 1
        ps .= ";$t=New-Object System.Drawing.Bitmap $m,640,([int](640*$b.Height/$b.Width));"
            . "$ms=New-Object System.IO.MemoryStream;$t.Save($ms,[System.Drawing.Imaging.ImageFormat]::Jpeg);"
            . "[IO.File]::WriteAllText('" file ".b64',[Convert]::ToBase64String($ms.ToArray()))"
    }
    try RunWait 'powershell.exe -NoProfile -NonInteractive -Command "' ps '"', , "Hide"
    Log("      screenshot: " file)
    if FileExist(file ".b64")
        Log("THUMB " FileRead(file ".b64"))
}
