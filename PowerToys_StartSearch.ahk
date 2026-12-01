#Requires AutoHotkey v2.0
#SingleInstance Force
#MaxThreadsPerHotkey 4
#MaxThreadsBuffer true
Persistent()
; SendEvent keeps this script's keyboard hook working while it sends, so keys
; typed meanwhile are still captured (Send would let them slip past).
SendMode "Event"
SetKeyDelay -1, -1
; Don't turn CapsLock off while sending: keys typed meanwhile must see the
; user's real CapsLock state
SetStoreCapsLockMode false

; ==============================================================================
; PowerToys Command Palette - Start Menu Search Interceptor
;
; Workflow:
; 1. Pressing Win opens the Windows Start Menu normally for pinned apps & power.
; 2. As soon as you type any character or paste, the Start Menu dismisses,
;    PowerToys Command Palette is summoned, and your typed text is entered
;    into the Command Palette search field.
; 3. Win + S and Win + Q directly invoke Command Palette.
;
; When Command Palette is not running (PowerToys closed), the hotkeys are off
; and Start / Windows Search work exactly as usual.
;
; How typing gets to Command Palette without losing or mixing up keys:
; - The first key is caught by a hotkey that is active only while Start or
;   Windows Search is the foreground window. That check runs inside the
;   keyboard hook itself, so a key never waits on this script.
; - That key is turned into text right away with the user's own keyboard
;   layout (ToUnicodeEx), so any layout, AltGr and CapsLock work.
; - From then on an InputHook, which also runs inside the keyboard hook,
;   collects everything typed, in order, until Command Palette is ready and
;   the typing pauses. Everything is sent as it comes in, so a burst of typing
;   never switches midway from sent text to direct keystrokes (Command
;   Palette may process those two out of order).
;
; NOTE: Keep this file ASCII-only. Windows PowerShell 5.1 and some editors
; mangle non-ASCII characters when the file is read without a BOM.
; ==============================================================================

; --- State ---------------------------------------------------------------------

global CmdPalExe := "Microsoft.CmdPal.UI.exe"
global CmdPalWindow := "ahk_exe " CmdPalExe

; Command Palette's hotkey in AutoHotkey Send syntax. Read from Command
; Palette's own settings and re-read when they change, so changing the hotkey
; in PowerToys needs no extra step. Fallbacks: settings.ini (written by
; Setup.ps1), then the default Win + Alt + Space.
global CmdPalHotkey := "!#{Space}"
global CmdPalSettingsStamp := ""
global CmdPalRunning := false
global UserSuspended := false

; Handoff state
global HandoffActive := false
global PendingItems := []    ; typing not sent yet, in order: "t<text>", "k<keys>", "d<dead key>"
global Capture := ""         ; InputHook collecting the typing during a handoff
global LastActivity := 0     ; A_TickCount of the last key typed during a handoff
global LastWasDeadKey := false

; Optional diagnostics: set the environment variable CMDPAL_STARTSEARCH_DEBUG=1
; to log key events to %TEMP%\CmdPalStartSearch-debug.log
global DebugLogFile := EnvGet("CMDPAL_STARTSEARCH_DEBUG") ? A_Temp "\CmdPalStartSearch-debug.log" : ""

Debug(msg) {
    if (DebugLogFile != "")
        try FileAppend A_TickCount " " msg "`n", DebugLogFile, "UTF-8"
}

ActiveProcessName() {
    try return WinGetProcessName("A")
    return "-"
}

; SearchHost.exe is Windows 11's search, SearchApp.exe is Windows 10's
GroupAdd "StartMenu", "ahk_exe StartMenuExperienceHost.exe"
GroupAdd "StartMenu", "ahk_exe SearchHost.exe"
GroupAdd "StartMenu", "ahk_exe SearchApp.exe"

A_IconTip := "PowerToys Command Palette - Start Search"

; --- System Tray Configuration ------------------------------------------------
Tray := A_TrayMenu
Tray.Delete()
Tray.Add("PowerToys Start Search (Active)", (*) => 0)
Tray.Disable("PowerToys Start Search (Active)")
Tray.Add()
Tray.Add("Suspend / Resume", ToggleSuspend)
Tray.Add("Reload Script", (*) => Reload())
Tray.Add("Exit", (*) => ExitApp())

ToggleSuspend(*) {
    global UserSuspended
    UserSuspended := !UserSuspended
    ApplySuspend()
    if UserSuspended {
        Tray.Check("Suspend / Resume")
        A_IconTip := "PowerToys Command Palette - Start Search (Suspended)"
    } else {
        Tray.Uncheck("Suspend / Resume")
        A_IconTip := "PowerToys Command Palette - Start Search"
    }
}

; Hotkeys are on only while Command Palette is running, no handoff is under way
; (the InputHook takes all keys then), and the user has not suspended the
; script from the tray.
ApplySuspend() {
    shouldSuspend := UserSuspended || !CmdPalRunning || HandoffActive
    if (shouldSuspend != A_IsSuspended)
        Suspend shouldSuspend
}

; --- Command Palette state -----------------------------------------------------

; Runs every 2 seconds: is Command Palette running, and what is its hotkey?
UpdateCmdPalState() {
    global CmdPalRunning, CmdPalHotkey, CmdPalSettingsStamp
    running := ProcessExist(CmdPalExe) != 0
    if (running != CmdPalRunning)
        Debug("state: Command Palette " (running ? "running" : "not running"))
    CmdPalRunning := running
    ApplySuspend()

    file := FindCmdPalSettings()
    stamp := ""
    if (file != "")
        try stamp := file "|" FileGetTime(file, "M") "|" FileGetSize(file)
    if (stamp = CmdPalSettingsStamp)
        return
    CmdPalSettingsStamp := stamp

    sendKeys := ""
    if (stamp != "")
        try sendKeys := ParseCmdPalHotkey(FileRead(file, "UTF-8"))
    if (sendKeys = "")
        sendKeys := IniRead(A_ScriptDir "\settings.ini", "CmdPal", "Hotkey", "!#{Space}")
    CmdPalHotkey := sendKeys
    Debug("state: hotkey=" CmdPalHotkey " settings=" file)
}

FindCmdPalSettings() {
    Loop Files EnvGet("LOCALAPPDATA") "\Packages\Microsoft.CommandPalette*", "D" {
        file := A_LoopFileFullPath "\LocalState\settings.json"
        if FileExist(file)
            return file
    }
    return ""
}

; Build a Send string from the top-level "Hotkey" object of Command Palette's
; settings, e.g. {"win":true,"alt":true,"code":32} -> "#!{vk20}".
; Returns "" when there is no usable hotkey.
ParseCmdPalHotkey(json) {
    body := JsonTopLevelObject(json, "Hotkey")
    if (body = "" || !RegExMatch(body, 'i)"code"\s*:\s*(\d+)', &code) || code[1] = 0)
        return ""
    mods := ""
    for pair in [["win", "#"], ["ctrl", "^"], ["alt", "!"], ["shift", "+"]]
        if RegExMatch(body, 'i)"' pair[1] '"\s*:\s*true')
            mods .= pair[2]
    return mods "{vk" Format("{:02X}", Integer(code[1])) "}"
}

; Contents of the top-level member `name` when it is a flat object ("" if not
; found). Skips strings and tracks nesting, so "Hotkey" objects nested inside
; other settings (e.g. per-command hotkeys) are ignored.
JsonTopLevelObject(json, name) {
    depth := 0
    i := 1
    n := StrLen(json)
    while (i <= n) {
        ch := SubStr(json, i, 1)
        if (ch = '"') {
            j := i + 1
            while (j <= n) {
                c := SubStr(json, j, 1)
                if (c = "\")
                    j += 2
                else if (c = '"')
                    break
                else
                    j += 1
            }
            key := SubStr(json, i + 1, j - i - 1)
            i := j + 1
            if (depth = 1 && key = name && RegExMatch(json, "\G\s*:\s*\{([^{}]*)\}", &m, i))
                return m[1]
            continue
        }
        if (ch = "{" || ch = "[")
            depth += 1
        else if (ch = "}" || ch = "]")
            depth -= 1
        i += 1
    }
    return ""
}

; --- Keys to text ----------------------------------------------------------------

ForegroundLayout() {
    tid := DllCall("GetWindowThreadProcessId", "Ptr", WinExist("A"), "Ptr", 0, "UInt")
    return DllCall("GetKeyboardLayout", "UInt", tid, "Ptr")
}

; Text that key `vk` types with modifiers `mods` ("+" Shift, "^!" AltGr/Ctrl+Alt)
; on keyboard layout `hkl` (default: the foreground window's), honoring CapsLock.
; Returns "" for keys that type nothing; sets isDead for dead keys (accents
; that combine with the next key). Doesn't touch any keyboard state.
KeyText(vk, mods, &isDead, hkl := 0) {
    if !hkl
        hkl := ForegroundLayout()
    state := Buffer(256, 0)
    if InStr(mods, "+")
        NumPut("UChar", 0x80, state, 0x10)              ; VK_SHIFT
    if InStr(mods, "^") {
        NumPut("UChar", 0x80, state, 0x11)              ; VK_CONTROL
        NumPut("UChar", 0x80, state, 0xA2)              ; VK_LCONTROL
    }
    if InStr(mods, "!") {
        NumPut("UChar", 0x80, state, 0x12)              ; VK_MENU
        NumPut("UChar", 0x80, state, 0xA5)              ; VK_RMENU (AltGr)
    }
    if GetKeyState("CapsLock", "T")
        NumPut("UChar", 0x01, state, 0x14)              ; VK_CAPITAL toggled
    out := Buffer(32, 0)
    sc := DllCall("MapVirtualKeyEx", "UInt", vk, "UInt", 0, "Ptr", hkl, "UInt")
    ; flag 4: don't change keyboard state (Windows 10 1607 and later)
    n := DllCall("ToUnicodeEx", "UInt", vk, "UInt", sc, "Ptr", state, "Ptr", out, "Int", 16, "UInt", 4, "Ptr", hkl, "Int")
    isDead := n < 0
    return n > 0 ? StrGet(out, n, "UTF-16") : ""
}

; What to send for a caught hotkey: "t<text>" to type text, "d<keys>" for a
; dead key (replayed as a keystroke so it combines with the next key), or
; "k<keys>" to replay the keystroke itself (Ctrl+V, keys without text).
ItemForHotkey(hotkeyName, hkl := 0) {
    if !RegExMatch(hotkeyName, "^([#!^+<>]*)vk([0-9A-Fa-f]{2})$", &m)
        return ""
    mods := m[1]
    keys := mods "{vk" m[2] "}"
    if (mods = "^")
        return "k" keys
    text := KeyText(Integer("0x" m[2]), mods, &isDead, hkl)
    if isDead
        return "d" keys
    return (text != "") ? "t" text : "k" keys
}

; --- Handoff ---------------------------------------------------------------------

SummonCmdPal(*) {
    Send CmdPalHotkey
}

OnKey(thisHotkey) {
    global PendingItems
    Critical "On"
    item := ItemForHotkey(thisHotkey)
    if HandoffActive {
        ; Caught while Start was still closing: these come before anything the
        ; InputHook collects, so they keep their order.
        QueueItem(item)
        Debug("key " thisHotkey ": " item " (caught during the switch)")
        return
    }
    Debug("key " thisHotkey ": " item ", handoff starts (active=" ActiveProcessName() ")")
    BeginHandoff(item)
    ; Run the handoff in its own thread, so this hotkey is free again at once
    SetTimer Handoff, -1
}

; Start capturing the rest of the typing. Called with the first key's item.
BeginHandoff(item) {
    global HandoffActive, PendingItems, Capture, LastActivity, LastWasDeadKey
    HandoffActive := true
    PendingItems := [item]
    LastActivity := A_TickCount
    LastWasDeadKey := false

    Capture := InputHook("")
    Capture.MinSendLevel := 1          ; ignore this script's own Send
    Capture.VisibleText := false       ; keep typed keys away from Start
    Capture.VisibleNonText := false
    Capture.BackspaceIsUndo := false   ; Backspace is queued in order instead
    ; Modifier and lock keys still reach Windows, so their state stays right
    Capture.KeyOpt("{LShift}{RShift}{LCtrl}{RCtrl}{LAlt}{RAlt}{LWin}{RWin}{CapsLock}{NumLock}", "V")
    Capture.KeyOpt("{Backspace}", "N")
    ; These end the capture and are sent after the text typed before them
    Capture.KeyOpt("{Enter}{NumpadEnter}{Escape}{Tab}{Up}{Down}{Left}{Right}{PgUp}{PgDn}{Home}{End}{Delete}", "E")
    Capture.OnChar := CaptureOnChar
    Capture.OnKeyDown := CaptureOnKeyDown
    Capture.OnEnd := CaptureOnEnd
    Capture.Start()
    ; Turn the typing hotkeys off until the handoff ends, so every further key
    ; goes to the capture. Otherwise a key pressed while Start is still closing
    ; could be taken by a hotkey that then doesn't run once Start is gone.
    ApplySuspend()
}

; InputHook callbacks arrive in the order the keys were typed
CaptureOnChar(ih, chars) {
    Critical "On"
    QueueText(chars)
}

CaptureOnKeyDown(ih, vk, sc) {
    Critical "On"
    if (vk = 8)
        QueueBackspace()
}

CaptureOnEnd(ih) {
    Critical "On"
    if (ih.EndReason = "EndKey")
        QueueItem("k" ih.EndMods "{" ih.EndKey "}")
}

QueueItem(item) {
    global LastActivity
    LastActivity := A_TickCount
    PendingItems.Push(item)
}

QueueText(text) {
    global PendingItems, LastActivity
    LastActivity := A_TickCount
    n := PendingItems.Length
    if (n && SubStr(PendingItems[n], 1, 1) = "t")
        PendingItems[n] .= text
    else
        PendingItems.Push("t" text)
}

QueueBackspace() {
    global PendingItems, LastActivity
    LastActivity := A_TickCount
    n := PendingItems.Length
    if n {
        last := PendingItems[n]
        kind := SubStr(last, 1, 1)
        if (kind = "t") {
            ; Erase the last character of text that wasn't sent yet
            if (StrLen(last) > 2)
                PendingItems[n] := SubStr(last, 1, -1)
            else
                PendingItems.Pop()
            return
        }
        if (kind = "d") {
            PendingItems.Pop()          ; Backspace cancels a dead key
            return
        }
    }
    PendingItems.Push("k{Blind}{Backspace}")   ; the character was sent already
}

; Close Start, open Command Palette, and send everything typed into it.
Handoff() {
    global HandoffActive
    try {
        ; 1. Close Start / Windows Search. If only Shift is held (someone typing a
        ;    capital or symbol right now), leave it alone so their next key keeps it.
        Send ModifiersOtherThanShiftDown() ? "{Escape}" : "{Blind}{Escape}"
        Debug("handoff: Escape sent")
        Sleep 50

        ; 2. Open Command Palette and wait for its search box
        SummonCmdPal()
        ready := WaitForCmdPalReady()
        Debug("handoff: sent " CmdPalHotkey ", Command Palette " (ready ? "ready" : "did not open") " (active=" ActiveProcessName() ")")
        if !ready {
            ; Command Palette did not open (for example, its hotkey changed in
            ; the last two seconds). Give the text to Windows Search instead.
            TrayTip "Command Palette did not open, so your search went to Windows Search.", "PowerToys Start Search", "Iconi"
            Send "{LWin}"
            WaitForStart(2)
            Sleep 150
        }

        ; 3. Send what was typed, and keep collecting and sending until the
        ;    typing pauses (or an end key such as Enter is pressed)
        started := A_TickCount
        Loop {
            SendQueued()
            if !Capture.InProgress
                break
            if (A_TickCount - LastActivity >= 300 || A_TickCount - started >= 10000)
                break
            Sleep 25
        }
    } finally {
        if Capture.InProgress
            Capture.Stop()
        Sleep 20    ; let callbacks for the last keys queue them
        Critical "On"
        SendQueued()
        HandoffActive := false
        ApplySuspend()
        Debug("handoff: done")
        Critical "Off"
    }
}

; Send the queued items in order
SendQueued() {
    while PendingItems.Length
        SendItem(PendingItems.RemoveAt(1))
}

SendItem(item) {
    global LastWasDeadKey
    kind := SubStr(item, 1, 1)
    value := SubStr(item, 2)
    if (kind = "t") {
        if LastWasDeadKey {
            ; Type the first character as a key, so it combines with the dead key
            Send "{Raw}" SubStr(value, 1, 1)
            value := SubStr(value, 2)
        }
        if (value != "")
            Send "{Blind}{Text}" value
    } else if (value != "") {
        Send value
    }
    LastWasDeadKey := (kind = "d")
    Debug("send: " item " (active=" ActiveProcessName() ")")
}

ModifiersOtherThanShiftDown() {
    return GetKeyState("Ctrl") || GetKeyState("Alt") || GetKeyState("LWin") || GetKeyState("RWin")
}

; Wait for the Command Palette window to become active. Returns true if it did.
WaitForCmdPalReady() {
    ; Command Palette can take a moment when it was idle for a long time
    if !WinWaitActive(CmdPalWindow, , 3)
        return false
    ; Give the WinUI3 XAML tree time to render and focus the search box
    Sleep 150
    return true
}

WaitForStart(seconds) {
    deadline := A_TickCount + seconds * 1000
    while (A_TickCount < deadline) {
        if WinActive("ahk_group StartMenu")
            return true
        Sleep 50
    }
    return false
}

; Virtual-key codes of keys that type a character on some keyboard layout:
; Space, 0-9, A-Z, and the punctuation (OEM) keys, including the extra key of
; ISO keyboards and the Brazilian ABNT keys.
TypingKeyCodes() {
    codes := [0x20]
    Loop 10
        codes.Push(0x2F + A_Index)
    Loop 26
        codes.Push(0x40 + A_Index)
    for vk in [0xBA, 0xBB, 0xBC, 0xBD, 0xBE, 0xBF, 0xC0, 0xC1, 0xC2, 0xDB, 0xDC, 0xDD, 0xDE, 0xDF, 0xE2]
        codes.Push(vk)
    return codes
}

; Numpad 0-9, *, +, -, ., /
NumpadKeyCodes() {
    return [0x60, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6A, 0x6B, 0x6D, 0x6E, 0x6F]
}

; ==============================================================================
; Auto-Execute Section
; ==============================================================================

; Win + S and Win + Q open Command Palette
Hotkey "#s", SummonCmdPal
Hotkey "#q", SummonCmdPal

; Typing keys while Start or Windows Search is the foreground window: plain,
; Shift, AltGr and Shift+AltGr. AltGr is caught as Ctrl+Alt (either side),
; which is what AltGr sends and what Windows treats as AltGr.
HotIfWinActive "ahk_group StartMenu"
for vk in TypingKeyCodes() {
    for mods in ["", "+", "^!", "+^!"]
        try Hotkey mods Format("vk{:02X}", vk), OnKey
}
for vk in NumpadKeyCodes()
    try Hotkey Format("vk{:02X}", vk), OnKey
Hotkey "^vk56", OnKey   ; Ctrl+V pastes into Command Palette
HotIfWinActive

UpdateCmdPalState()
SetTimer UpdateCmdPalState, 2000
