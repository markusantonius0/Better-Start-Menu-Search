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

; --- Typing queued during a handoff (InputHook callbacks, in order) --------------
PendingItems := ["tab"]
QueueText("c")
AssertEq(Join(PendingItems), "tabc", "text typed after text joins it")
QueueBackspace()
AssertEq(Join(PendingItems), "tab", "Backspace erases the last unsent character")
PendingItems := ["tx"]
QueueBackspace()
AssertEq(PendingItems.Length, 0, "Backspace can erase the first character")
QueueBackspace()
AssertEq(Join(PendingItems), "k{Blind}{Backspace}", "Backspace with nothing unsent is sent as a key")
PendingItems := ["k^{vk56}"]
QueueText("x")
QueueItem("k{vk25}")
QueueText("y")
QueueItem("e{vk0D}")
AssertEq(Join(PendingItems), "k^{vk56}|tx|k{vk25}|ty|e{vk0D}", "paste, text, arrow and Enter stay in order")
PendingItems := []

; --- Full handoff when Command Palette does not open -------------------------------
; Command Palette isn't installed in CI, so this runs the fallback path end to
; end: wait for Command Palette, reopen Windows Search, send the text.
StartCapture()
AssertEq(Capture.InProgress, 1, "waiting capture starts")
waiting := Capture
BeginHandoff("test")
AssertEq(waiting.InProgress, 0, "waiting capture replaced at handoff start")
AssertEq(Capture.InProgress, 1, "handoff capture running")
AssertEq(Capture.VisibleNonText, 0, "handoff capture holds back all keys")
QueueText("Ca")
start := A_TickCount
AssertNoThrow(Handoff, "handoff runs without errors when Command Palette does not open")
elapsed := A_TickCount - start
AssertEq(HandoffActive, false, "handoff flag cleared afterwards")
AssertEq(PendingItems.Length, 0, "queued typing was sent")
AssertEq(Capture.InProgress, 0, "capture stopped")
AssertEq(elapsed >= 2900 && elapsed < 8000, true, "waited ~3s for Command Palette (took " elapsed "ms)")
try Send "{Escape}"  ; close Windows Search opened by the fallback

; --- Done -------------------------------------------------------------------------
Log("")
Log(TestCount - TestFailures " passed, " TestFailures " failed")
ExitApp TestFailures ? 1 : 0
