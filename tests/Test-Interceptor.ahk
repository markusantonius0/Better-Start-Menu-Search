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

; --- Keys to text, on real keyboard layouts ---------------------------------------
us := DllCall("LoadKeyboardLayout", "Str", "00000409", "UInt", 0, "Ptr")
de := DllCall("LoadKeyboardLayout", "Str", "00000407", "UInt", 0, "Ptr")
fr := DllCall("LoadKeyboardLayout", "Str", "0000040C", "UInt", 0, "Ptr")
SetCapsLockState "Off"
KT(vk, mods, hkl) => KeyText(vk, mods, &dead, hkl) (dead ? " (dead)" : "")
for c in [
    [0x41, "",   us, "a",        "US a"],
    [0x41, "+",  us, "A",        "US Shift+a"],
    [0x31, "+",  us, "!",        "US Shift+1"],
    [0xBB, "+",  us, "+",        "US Shift+="],
    [0x20, "",   us, " ",        "US Space"],
    [0x65, "",   us, "5",        "US Numpad5"],
    [0x51, "^!", us, "",         "US Ctrl+Alt+Q types nothing"],
    [0x5A, "",   de, "z",        "German Z key"],
    [0xC0, "",   de, Chr(0xF6),  "German o-umlaut key"],
    [0xDB, "",   de, Chr(0xDF),  "German sharp-s key"],
    [0x37, "+",  de, "/",        "German Shift+7"],
    [0x51, "^!", de, "@",        "German AltGr+Q"],
    [0x45, "^!", de, Chr(0x20AC), "German AltGr+E (euro)"],
    [0xDC, "",   de, " (dead)",  "German ^ is a dead key"],
    [0x32, "",   fr, Chr(0xE9),  "French 2 key (e-acute)"],
    [0x31, "+",  fr, "1",        "French Shift+1"],
    [0x35, "",   fr, "(",        "French 5 key"],
    [0x41, "",   fr, "a",        "French A key"],
    [0xDD, "",   fr, " (dead)",  "French ^ is a dead key"]
]
    AssertEq(KT(c[1], c[2], c[3]), c[4], "KeyText: " c[5])
SetCapsLockState "On"
AssertEq(KT(0x41, "", us), "A", "KeyText: CapsLock makes letters uppercase")
AssertEq(KT(0x41, "+", us), "a", "KeyText: Shift with CapsLock gives lowercase")
AssertEq(KT(0x31, "", us), "1", "KeyText: CapsLock leaves digits alone")
SetCapsLockState "Off"

AssertEq(ItemForHotkey("vk41", us), "ta", "item: letter is sent as text")
AssertEq(ItemForHotkey("+vk37", de), "t/", "item: German Shift+7 is sent as /")
AssertEq(ItemForHotkey("^!vk51", de), "t@", "item: German AltGr+Q is sent as @")
AssertEq(ItemForHotkey("vkDC", de), "d{vkDC}", "item: dead key is replayed as a key")
AssertEq(ItemForHotkey("^vk56", us), "k^{vk56}", "item: Ctrl+V is replayed as a key (paste)")
AssertEq(ItemForHotkey("^!vk51", us), "k^!{vk51}", "item: key without text is replayed as a key")

; --- Hotkey registration ----------------------------------------------------------
AssertEq(TypingKeyCodes().Length, 52, "52 typing keys (space, 0-9, A-Z, 15 punctuation keys)")
typing := []
for vk in TypingKeyCodes()
    for mods in ["", "+", "^!", "+^!"]
        typing.Push(mods Format("vk{:02X}", vk))
numpad := []
for vk in NumpadKeyCodes()
    numpad.Push(Format("vk{:02X}", vk))

HotIfWinActive "ahk_group StartMenu"
AssertEq(MissingHotkeys(typing), "", "typing keys registered for Start: plain, Shift, AltGr, Shift+AltGr (" typing.Length ")")
AssertEq(MissingHotkeys(numpad), "", "numpad keys registered for Start (" numpad.Length ")")
AssertEq(MissingHotkeys(["^vk56"]), "", "Ctrl+V registered for Start")
HotIfWinActive
AssertEq(MissingHotkeys(["#s", "#q"]), "", "Win+S and Win+Q registered")

; --- Hotkeys on only while Command Palette runs -----------------------------------
AssertEq(A_IsSuspended, 1, "hotkeys off: Command Palette is not running")
CmdPalRunning := true
ApplySuspend()
AssertEq(A_IsSuspended, 0, "hotkeys on when Command Palette is running")
AssertNoThrow(ToggleSuspend, "Suspend via tray menu")
AssertEq(A_IsSuspended, 1, "hotkeys off when suspended from the tray")
AssertEq(A_IconTip, "PowerToys Command Palette - Start Search (Suspended)", "tray tip shows suspended")
AssertNoThrow(ToggleSuspend, "Resume via tray menu")
AssertEq(A_IsSuspended, 0, "hotkeys back on after resume")
AssertEq(A_IconTip, "PowerToys Command Palette - Start Search", "tray tip shows active")
CmdPalRunning := false
ApplySuspend()
AssertEq(A_IsSuspended, 1, "hotkeys off again when Command Palette stops")

; --- Keys caught during a handoff keep their order --------------------------------
HandoffActive := true
PendingItems := ["tc"]
OnKey("+vk42")
OnKey("^vk56")
AssertEq(Join(PendingItems), "tc|tB|k^{vk56}", "keys caught during a handoff are queued in order")
AssertEq(HandoffActive, true, "no second handoff starts while one is running")
HandoffActive := false
PendingItems := []
Critical "Off"  ; OnKey (normally its own hotkey thread) left this thread Critical

; --- Typing queued during a handoff (InputHook callbacks, in order) --------------
PendingItems := ["tab"]
QueueText("c")
AssertEq(Join(PendingItems), "tabc", "text typed after text joins it")
QueueBackspace()
AssertEq(Join(PendingItems), "tab", "Backspace erases the last unsent character")
PendingItems := ["tx"]
QueueBackspace()
AssertEq(PendingItems.Length, 0, "Backspace can erase the first key's character")
QueueBackspace()
AssertEq(Join(PendingItems), "k{Blind}{Backspace}", "Backspace with nothing unsent is sent as a key")
PendingItems := ["d{vkDC}"]
QueueBackspace()
AssertEq(PendingItems.Length, 0, "Backspace cancels a pending dead key")
PendingItems := ["k^{vk56}"]
QueueText("x")
QueueItem("k{Enter}")
AssertEq(Join(PendingItems), "k^{vk56}|tx|k{Enter}", "paste, text and end key stay in order")
PendingItems := []

; --- Full handoff when Command Palette does not open -------------------------------
; Command Palette isn't installed in CI, so this runs the fallback path end to
; end: wait for Command Palette, reopen Windows Search, send the text.
BeginHandoff("tC")
PendingItems.Push("ta")
start := A_TickCount
AssertNoThrow(Handoff, "handoff runs without errors when Command Palette does not open")
elapsed := A_TickCount - start
AssertEq(HandoffActive, false, "handoff flag cleared afterwards")
AssertEq(PendingItems.Length, 0, "caught keys were sent")
AssertEq(Capture.InProgress, 0, "keyboard capture stopped")
AssertEq(elapsed >= 2900 && elapsed < 8000, true, "waited ~3s for Command Palette (took " elapsed "ms)")
try Send "{Escape}"  ; close Windows Search opened by the fallback

; --- Done -------------------------------------------------------------------------
Log("")
Log(TestCount - TestFailures " passed, " TestFailures " failed")
ExitApp TestFailures ? 1 : 0
