#Requires AutoHotkey v2.0
#SingleInstance Force
#MaxThreadsPerHotkey 4
#MaxThreadsBuffer true
Persistent()
; Replayed keys must honor CapsLock like the user's own typing, so don't let
; Send turn CapsLock off while sending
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
; When Command Palette is not running (PowerToys closed), nothing is
; intercepted and Windows Search works exactly as usual.
;
; How keys get to Command Palette: typing keys are caught by their virtual-key
; code (not by character), and every key typed until Command Palette is ready
; goes into one queue that is replayed, in order, as the same keystrokes. Windows
; then produces the characters for the user's own keyboard layout, including
; AltGr symbols and dead keys, and nothing typed during the switch is lost.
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

; While a handoff runs, every key the user types is caught by the hotkeys below
; and queued here (in Send syntax) to be replayed into Command Palette.
global HandoffActive := false
global PendingKeys := []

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
    Suspend -1
    if A_IsSuspended {
        Tray.Check("Suspend / Resume")
        A_IconTip := "PowerToys Command Palette - Start Search (Suspended)"
    } else {
        Tray.Uncheck("Suspend / Resume")
        A_IconTip := "PowerToys Command Palette - Start Search"
    }
}

; --- Command Palette state -----------------------------------------------------

; Runs every 2 seconds: is Command Palette running, and what is its hotkey?
UpdateCmdPalState() {
    global CmdPalRunning, CmdPalHotkey, CmdPalSettingsStamp
    CmdPalRunning := ProcessExist(CmdPalExe) != 0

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
    Debug("state: running=" CmdPalRunning " hotkey=" CmdPalHotkey " settings=" file)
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

; --- Hotkey conditions -----------------------------------------------------------

; SearchHost.exe is Windows 11's search, SearchApp.exe is Windows 10's
IsStartActive() {
    return WinActive("ahk_exe StartMenuExperienceHost.exe")
        || WinActive("ahk_exe SearchHost.exe")
        || WinActive("ahk_exe SearchApp.exe")
}

; Typing keys start a handoff while Start/Search has the focus and Command
; Palette is running, and are queued while a handoff is under way.
TypingKeysActive(thisHotkey := "") {
    result := HandoffActive || (CmdPalRunning && IsStartActive())
    if (DebugLogFile != "")
        Debug("check " thisHotkey " -> " (result ? 1 : 0) " (handoff=" HandoffActive " running=" CmdPalRunning " active=" ActiveProcessName() ")")
    return result
}

; Editing keys (Backspace, Enter, arrows, ...) are only caught during a handoff
HandoffKeysActive(*) {
    return HandoffActive
}

CmdPalAvailable(*) {
    return CmdPalRunning
}

; --- Handoff ---------------------------------------------------------------------

SummonCmdPal(*) {
    SendInput CmdPalHotkey
}

; Turn a hotkey name into the keystroke that replays it:
; "+^!vk41" -> "+^!{vk41}", "^Backspace" -> "^{Backspace}"
KeystrokeFor(hotkeyName) {
    if !RegExMatch(hotkeyName, "^([#!^+<>]*)(.+)$", &m)
        return ""
    return m[1] "{" m[2] "}"
}

OnKey(thisHotkey) {
    global HandoffActive, PendingKeys
    Critical "On"
    keys := KeystrokeFor(thisHotkey)
    if HandoffActive {
        PendingKeys.Push(keys)      ; typed during the switch: replay in order
        Debug("key " thisHotkey ": queued (" PendingKeys.Length ")")
        return
    }
    if !IsStartActive() {
        SendInput keys              ; arrived just after a handoff ended
        Debug("key " thisHotkey ": sent straight to " ActiveProcessName())
        return
    }
    HandoffActive := true
    PendingKeys := [keys]
    Debug("key " thisHotkey ": handoff starts")
    ; Run the handoff in its own thread so this hotkey is free again at once:
    ; a hotkey whose thread is still running drops further presses of its key,
    ; so the second c of "calc" would be lost if the handoff ran here.
    SetTimer Handoff, -1
}

; Close Start, open Command Palette, and replay the queued keys into it.
Handoff() {
    global HandoffActive
    try {
        ; 1. Close Start / Windows Search
        SendInput "{Escape}"
        Debug("handoff: Escape sent")
        Sleep 50

        ; 2. Open Command Palette and wait for its search box
        SummonCmdPal()
        Debug("handoff: sent " CmdPalHotkey)
        ready := WaitForCmdPalReady()
        Debug("handoff: Command Palette " (ready ? "ready" : "did not open") ", active=" ActiveProcessName())
        if !ready {
            ; Command Palette did not open (for example, its hotkey changed in
            ; the last two seconds). Give the keys to Windows Search instead.
            TrayTip "Command Palette did not open, so your search went to Windows Search.", "PowerToys Start Search", "Iconi"
            SendInput "{LWin}"
            WaitForStart(2)
            Sleep 150
        }

        ; 3. Replay everything typed so far (more keys can arrive meanwhile)
        ReplayPendingKeys()
    } finally {
        ; Hand over: from here on keys go straight to Command Palette. Critical,
        ; so no key can slip in between the last replay and clearing the flag.
        Critical "On"
        ReplayPendingKeys()
        HandoffActive := false
        Debug("handoff: done")
        Critical "Off"
    }
}

ReplayPendingKeys() {
    while PendingKeys.Length {
        keys := PendingKeys.RemoveAt(1)
        SendInput keys
        Debug("replay " keys " -> " ActiveProcessName())
    }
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
        if IsStartActive()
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

UpdateCmdPalState()
SetTimer UpdateCmdPalState, 2000

; Win + S and Win + Q open Command Palette (when it is running)
HotIf CmdPalAvailable
Hotkey "#s", SummonCmdPal
Hotkey "#q", SummonCmdPal

; Typing keys: plain, Shift, AltGr and Shift+AltGr. AltGr is caught as Ctrl+Alt
; (either side), which is what AltGr sends and what Windows treats as AltGr.
HotIf TypingKeysActive
for vk in TypingKeyCodes() {
    for mods in ["", "+", "^!", "+^!"]
        try Hotkey mods Format("vk{:02X}", vk), OnKey
}
for vk in NumpadKeyCodes()
    try Hotkey Format("vk{:02X}", vk), OnKey
Hotkey "^vk56", OnKey   ; Ctrl+V pastes into Command Palette

; Editing keys pressed during the switch are replayed too
HotIf HandoffKeysActive
for key in ["Backspace", "Delete", "Enter", "NumpadEnter", "Escape", "Tab", "Left", "Right", "Up", "Down", "Home", "End"] {
    for mods in ["", "+", "^", "^+"]
        try Hotkey mods key, OnKey
}

HotIf
