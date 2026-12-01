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

; The 2-second state timer would race with the tests below that set state
SetTimer UpdateCmdPalState, 0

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

; --- KeystrokeFor --------------------------------------------------------------
for c in [["vk41", "{vk41}"], ["+vk41", "+{vk41}"], ["^!vk51", "^!{vk51}"], ["+^!vk41", "+^!{vk41}"],
          ["^vk56", "^{vk56}"], ["^+Backspace", "^+{Backspace}"], ["Enter", "{Enter}"]]
    AssertEq(KeystrokeFor(c[1]), c[2], "KeystrokeFor(" c[1] ")")

; --- Hotkey registration ----------------------------------------------------------
AssertEq(TypingKeyCodes().Length, 52, "52 typing keys (space, 0-9, A-Z, 15 punctuation keys)")
typing := []
for vk in TypingKeyCodes()
    for mods in ["", "+", "^!", "+^!"]
        typing.Push(mods Format("vk{:02X}", vk))
numpad := []
for vk in NumpadKeyCodes()
    numpad.Push(Format("vk{:02X}", vk))
editing := []
for key in ["Backspace", "Delete", "Enter", "NumpadEnter", "Escape", "Tab", "Left", "Right", "Up", "Down", "Home", "End"]
    for mods in ["", "+", "^", "^+"]
        editing.Push(mods key)

HotIf TypingKeysActive
AssertEq(MissingHotkeys(typing), "", "typing keys registered: plain, Shift, AltGr, Shift+AltGr (" typing.Length ")")
AssertEq(MissingHotkeys(numpad), "", "numpad keys registered (" numpad.Length ")")
AssertEq(MissingHotkeys(["^vk56"]), "", "Ctrl+V registered")
HotIf HandoffKeysActive
AssertEq(MissingHotkeys(editing), "", "editing keys registered for the switch (" editing.Length ")")
HotIf CmdPalAvailable
AssertEq(MissingHotkeys(["#s", "#q"]), "", "Win+S and Win+Q registered")
HotIf

; --- Conditions -------------------------------------------------------------------
AssertEq(!!TypingKeysActive(), false, "typing keys pass through when Command Palette is not running")
AssertEq(!!CmdPalAvailable(), false, "Win+S/Win+Q pass through when Command Palette is not running")
CmdPalRunning := true
AssertEq(!!TypingKeysActive(), false, "typing keys pass through when Start is not focused")
AssertEq(!!CmdPalAvailable(), true, "Win+S/Win+Q open Command Palette when it is running")
HandoffActive := true
AssertEq(!!TypingKeysActive(), true, "typing keys are caught during a handoff")
AssertEq(!!HandoffKeysActive(), true, "editing keys are caught during a handoff")
HandoffActive := false
AssertEq(!!HandoffKeysActive(), false, "editing keys pass through outside a handoff")
CmdPalRunning := false

; --- Queueing ---------------------------------------------------------------------
HandoffActive := true
PendingKeys := ["{vk41}"]
OnKey("+vk42")
OnKey("^!vk51")
OnKey("Backspace")
AssertEq(Join(PendingKeys), "{vk41}|+{vk42}|^!{vk51}|{Backspace}", "keys typed during a handoff are queued in order")
AssertEq(HandoffActive, true, "no second handoff starts while one is running")
HandoffActive := false
PendingKeys := []
Critical "Off"  ; OnKey (normally its own hotkey thread) left this thread Critical

; --- Tray Suspend / Resume (previously crashed: Menu has no .Tip) -------------
AssertNoThrow(ToggleSuspend, "Suspend via tray menu")
AssertEq(A_IsSuspended, 1, "script is suspended")
AssertEq(A_IconTip, "PowerToys Command Palette - Start Search (Suspended)", "tray tip shows suspended")
AssertNoThrow(ToggleSuspend, "Resume via tray menu")
AssertEq(A_IsSuspended, 0, "script is resumed")

; --- Full handoff when Command Palette does not open -------------------------------
; Command Palette isn't installed in CI, so this runs the fallback path end to
; end: wait for Command Palette, reopen Windows Search, replay the queued keys.
HandoffActive := true
PendingKeys := ["+{vk43}", "{vk41}"]
start := A_TickCount
AssertNoThrow(Handoff, "handoff runs without errors when Command Palette does not open")
elapsed := A_TickCount - start
AssertEq(HandoffActive, false, "handoff flag cleared afterwards")
AssertEq(PendingKeys.Length, 0, "queued keys were replayed")
AssertEq(elapsed >= 2900 && elapsed < 8000, true, "waited ~3s for Command Palette (took " elapsed "ms)")
try Send "{Escape}"  ; close Windows Search opened by the fallback

; --- Done -------------------------------------------------------------------------
Log("")
Log(TestCount - TestFailures " passed, " TestFailures " failed")
ExitApp TestFailures ? 1 : 0
