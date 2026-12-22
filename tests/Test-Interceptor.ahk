#Requires AutoHotkey v2.0
; ==============================================================================
; Runtime tests for PowerToys_StartSearch.ahk (run by CI on Windows).
;
; Loads the real interceptor script, then exercises its functions. Any
; unhandled runtime error fails the run. Results go to stdout; exit code is
; 0 on success, 1 on assertion failures, 2 on an unhandled error.
;
;   AutoHotkey64.exe /ErrorStdOut tests\Test-Interceptor.ahk > results.txt
; ==============================================================================

global TestFailures := 0
global TestCount := 0

OnError(TestOnError)
TestOnError(e, mode) {
    Log("UNHANDLED ERROR: " e.Message " | what=" e.What " | line=" e.Line " | file=" e.File)
    ExitApp 2
}

Log(msg) {
    FileAppend msg "`n", "*"
}

AssertEq(actual, expected, name) {
    global TestFailures, TestCount
    TestCount += 1
    if (actual == expected) {
        Log("PASS  " name)
    } else {
        TestFailures += 1
        Log("FAIL  " name "  expected [" expected "] got [" actual "]")
    }
}

AssertNoThrow(fn, name) {
    global TestFailures, TestCount
    TestCount += 1
    try {
        fn()
        Log("PASS  " name)
    } catch as e {
        TestFailures += 1
        Log("FAIL  " name "  threw: " e.Message)
    }
}

; --- Load the interceptor (its auto-execute section runs here) -----------------
#Include %A_ScriptDir%\..\PowerToys_StartSearch.ahk

; The state and Start-watching timers would race with the tests below
SetTimer UpdateCmdPalState, 0
SetTimer WatchStart, 0

Join(arr, sep := "|") {
    out := ""
    for i, v in arr
        out .= (i > 1 ? sep : "") v
    return out
}

; Names from `names` that are not registered under the current HotIf criterion
MissingHotkeys(names) {
    missing := ""
    for name in names {
        try
            Hotkey(name, , "On")
        catch
            missing .= name " "
    }
    return Trim(missing)
}

; --- Command Palette state and hotkey --------------------------------------------
AssertEq(CmdPalRunning, false, "Command Palette is not running in this test environment")
AssertEq(CmdPalHotkey, "!#{Space}", "default hotkey without Command Palette settings or settings.ini")
AssertNoThrow(UpdateCmdPalState, "state update runs without PowerToys installed")

iniFile := A_Temp "\cmdpal-test-settings.ini"
try FileDelete iniFile
FileAppend "[CmdPal]`r`nHotkey=^+{F5}`r`n", iniFile
AssertEq(IniRead(iniFile, "CmdPal", "Hotkey", "!#{Space}"), "^+{F5}", "hotkey read from a Setup.ps1-style settings.ini")
FileDelete iniFile

AssertEq(ParseCmdPalHotkey('{"Hotkey":{"win":true,"ctrl":false,"alt":true,"shift":false,"code":32,"key":""}}'),
    "#!{vk20}", "Command Palette default hotkey Win+Alt+Space")
pretty := '{`n'
    . '  "Name": "a \"quoted\" {brace} [bracket] \\",`n'
    . '  "CommandHotkeys": [ { "Hotkey": { "win": false, "ctrl": true, "code": 75 }, "CommandId": "x" } ],`n'
    . '  "Hotkey": {`n    "win": false,`n    "ctrl": true,`n    "alt": false,`n    "shift": true,`n    "code": 32,`n    "key": ""`n  },`n'
    . '  "HotkeyGoesHome": true`n}'
AssertEq(ParseCmdPalHotkey(pretty), "^+{vk20}", "top-level Hotkey only (not per-command hotkeys or text in strings)")
AssertEq(ParseCmdPalHotkey('{"hotkey": {"Win": true, "Code": 82}}'), "#{vk52}", "setting names in any letter case")
AssertEq(ParseCmdPalHotkey('{"Hotkey": {"alt": true, "code": 112}}'), "!{vk70}", "function key (F1)")
AssertEq(ParseCmdPalHotkey('{"Hotkey": {"ctrl": true, "code": 0}}'), "", "hotkey without a key code")
AssertEq(ParseCmdPalHotkey('{"Theme": 1}'), "", "no Hotkey setting")
AssertEq(ParseCmdPalHotkey('not json'), "", "unreadable settings")

elev := IsProcessElevated(ProcessExist())
AssertEq(elev = 0 || elev = 1, true, "elevation check works on this script's own process (" elev ", admin=" A_IsAdmin ")")
AssertEq(IsProcessElevated(0x7FFFFFF0), false, "elevation check of a process that doesn't exist")
AssertEq(CmdPalElevated, false, "no elevation warning without Command Palette")

; --- Hotkey registration ----------------------------------------------------------
HotIfWinActive "ahk_group StartMenu"
AssertEq(MissingHotkeys(["^v"]), "", "Ctrl+V registered for Start")
HotIfWinActive
AssertEq(MissingHotkeys(["#s", "#q"]), "", "Win+S and Win+Q registered")
AssertEq(ForegroundHook != 0, true, "foreground-change event hook installed")

; --- On only while Command Palette runs --------------------------------------------
AssertEq(A_IsSuspended, 1, "hotkeys off: Command Palette is not running")
WatchStart()
AssertEq(Capture = "" || !Capture.InProgress, true, "no capture while Command Palette is not running")
CmdPalRunning := true
ApplySuspend()
AssertEq(A_IsSuspended, 0, "hotkeys on when Command Palette is running")
WatchStart()
AssertEq(Capture = "" || !Capture.InProgress, true, "no capture while Start is not in front")
AssertNoThrow(ToggleSuspend, "Suspend via tray menu")
AssertEq(A_IsSuspended, 1, "hotkeys off when suspended from the tray")
AssertEq(A_IconTip, "PowerToys Command Palette - Start Search (Suspended)", "tray tip shows suspended")
AssertNoThrow(ToggleSuspend, "Resume via tray menu")
AssertEq(A_IsSuspended, 0, "hotkeys back on after resume")
AssertEq(A_IconTip, "PowerToys Command Palette - Start Search", "tray tip shows active")
CmdPalRunning := false
ApplySuspend()
AssertEq(A_IsSuspended, 1, "hotkeys off again when Command Palette stops")

; --- Sending typed text as it changes ---------------------------------------------
TC(old, new) {
    c := TextChange(old, new)
    return c.erase "|" c.add
}
AssertEq(TC("", "c"), "0|c", "first character is typed")
AssertEq(TC("c", "calc"), "0|alc", "only the new characters are typed")
AssertEq(TC("calx", "cal"), "1|", "Backspace after sending erases one character")
AssertEq(TC("calx", "calc"), "1|c", "erase then type when a sent character was replaced")
AssertEq(TC("abc", "abc"), "0|", "nothing to do when nothing changed")
AssertEq(TC("Gr" Chr(0xF6), "Gr" Chr(0xF6) Chr(0xDF) "e"), "0|" Chr(0xDF) "e", "non-ASCII text")

; --- Full handoff when Command Palette does not open -------------------------------
; Command Palette isn't installed in CI, so this runs the fallback path end to
; end: wait for Command Palette, retry, then give the text to Windows Search.
StartCapture()
AssertEq(Capture.InProgress, 1, "capture starts")
first := Capture
BeginHandoff("test")
AssertEq(Capture = first, true, "the same capture keeps holding the typing")
AssertEq(Capture.InProgress, 1, "the capture is left running unchanged")
start := A_TickCount
AssertNoThrow(Handoff, "handoff runs without errors when Command Palette does not open")
elapsed := A_TickCount - start
AssertEq(HandoffActive, false, "handoff flag cleared afterwards")
AssertEq(Capture.InProgress, 0, "capture stopped")
AssertEq(elapsed >= 2900 && elapsed < 8000, true, "waited ~3s for Command Palette (took " elapsed "ms)")
try Send "{Escape}"  ; close Windows Search opened by the fallback

; --- Safety net: a handoff that never finished --------------------------------------
AssertEq(CmdPalShown(), 0, "Command Palette not on screen when it isn't running")
StartCapture()
HandoffActive := true
HandoffStarted := A_TickCount
WatchStart()
AssertEq(Capture.InProgress, 1, "a running handoff keeps the capture")
HandoffStarted := A_TickCount - 31000
AssertNoThrow(WatchStart, "watchdog runs")
AssertEq(HandoffActive, false, "watchdog ends a handoff stuck for 30s")
AssertEq(Capture.InProgress, 0, "watchdog stops holding the keyboard")

; --- Clicking Start while Command Palette is open -------------------------------------
AssertNoThrow(WatchStartClick, "click watch runs without Command Palette")
AssertEq(StartClickOn, false, "the mouse is left alone while Command Palette is not in front")
AssertEq(IsClickOnStartButton(), false, "clicks are not taken while Command Palette is not in front")
AssertNoThrow(FindStartButtons, "Start button lookup runs")
for r in StartButtonRects
    Log("INFO  Start button at " r.l "," r.t "-" r.r "," r.b " (" r.from ")")
if (StartButtonError != "")
    Log("INFO  " StartButtonError)
Log("INFO  AutoHotkey " A_AhkVersion ", " A_PtrSize * 8 "-bit, " A_OSVersion)
for hidden in [false, true] {
    DetectHiddenWindows hidden
    for hwnd in WinGetList("ahk_class Shell_TrayWnd") {
        r := Buffer(16, 0), DllCall("GetWindowRect", "Ptr", hwnd, "Ptr", r)
        Log("INFO  taskbar (hidden=" hidden ") " hwnd " visible=" DllCall("IsWindowVisible", "Ptr", hwnd) " cloaked=" IsCloaked(hwnd)
            " rect=" NumGet(r, 0, "Int") "," NumGet(r, 4, "Int") "," NumGet(r, 8, "Int") "," NumGet(r, 12, "Int")
            " start window=" DllCall("FindWindowEx", "Ptr", hwnd, "Ptr", 0, "Str", "Start", "Ptr", 0, "Ptr"))
        u := StartButtonFromUIA(hwnd)
        Log("INFO  UI Automation: " (u ? u.l "," u.t "-" u.r "," u.b : "nothing; " StartButtonError))
    }
}
DetectHiddenWindows false
AssertEq(StartButtonRects.Length >= 1, true, "Start button found")
AssertEq(WindowBelowPalette() != 0, true, "a window to give the focus to")

; --- Done -------------------------------------------------------------------------
Log("")
Log(TestCount - TestFailures " passed, " TestFailures " failed")
ExitApp TestFailures ? 1 : 0
