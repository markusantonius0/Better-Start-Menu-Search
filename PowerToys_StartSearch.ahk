#Requires AutoHotkey v2.0
#SingleInstance Force
Persistent()
; SendEvent keeps this script's keyboard hook working while it sends, so keys
; typed meanwhile are still captured (SendInput would let them slip past).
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
; When Command Palette is not running (PowerToys closed), nothing is
; intercepted and Start / Windows Search work exactly as usual.
;
; How typing gets to Command Palette without losing or mixing up keys:
; - As soon as Start or Windows Search becomes the foreground window, an
;   InputHook starts. It runs inside the keyboard hook: typed characters are
;   kept away from Start (with your own keyboard layout, AltGr, dead keys and
;   CapsLock applied), while other keys (arrows, Enter, Escape...) still work
;   in Start as usual.
; - The first character typed starts the handoff. The same InputHook keeps
;   collecting everything typed, in order, until Command Palette is ready and
;   the typing pauses. Everything is sent as it comes in, so a burst of typing
;   never switches midway from sent text to direct keystrokes (Command Palette
;   may process those two out of order).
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

; Typing capture
global Waiting := ""         ; InputHook waiting in Start for the first character
global Capture := ""         ; InputHook collecting the rest during a handoff
global HandoffActive := false
global PrefixKeys := ""      ; keys to send before the text (Ctrl+V)
global SentText := ""        ; typed text already sent to Command Palette
global LastActivity := 0     ; A_TickCount of the last change in the typed text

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
    WatchStart()
    if UserSuspended {
        Tray.Check("Suspend / Resume")
        A_IconTip := "PowerToys Command Palette - Start Search (Suspended)"
    } else {
        Tray.Uncheck("Suspend / Resume")
        A_IconTip := "PowerToys Command Palette - Start Search"
    }
}

IsEnabled() {
    return CmdPalRunning && !UserSuspended
}

; The Ctrl+V / Win+S / Win+Q hotkeys are on only while the script is enabled
ApplySuspend() {
    shouldSuspend := !IsEnabled()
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
    WatchStart()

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

; --- Watching Start ----------------------------------------------------------------

; Called when the foreground window changes (and every 250 ms as a safety net):
; wait for typing while Start / Windows Search is in front, stop otherwise.
WatchStart(*) {
    Critical "On"
    if HandoffActive
        return
    watching := Waiting != "" && Waiting.InProgress
    if (IsEnabled() && WinActive("ahk_group StartMenu")) {
        if !watching
            StartWaiting()
    } else if watching {
        Waiting.Stop()
        Debug("watch: stopped (active=" ActiveProcessName() ")")
    }
}

; The InputHook that waits in Start: it keeps typed characters away from Start
; (other keys still work there), and the first one starts the handoff.
StartWaiting() {
    global Waiting
    ih := NewInputHook("waiting")
    ih.VisibleNonText := true
    ih.OnChar := WaitingOnChar
    ih.Start()
    Waiting := ih
    Debug("capture: waiting in " ActiveProcessName())
}

; The InputHook that collects everything typed during a handoff. Its text is
; read directly (no callbacks), so nothing depends on when callbacks run.
; Backspace edits its text; the end keys stop it and are sent after the text.
StartCapture() {
    global Capture
    ih := NewInputHook("capture")
    ih.VisibleNonText := false
    ih.BackspaceIsUndo := true
    ih.KeyOpt("{Enter}{NumpadEnter}{Escape}{Tab}{Up}{Down}{Left}{Right}{PgUp}{PgDn}{Home}{End}{Delete}", "E")
    ih.Start()
    Capture := ih
}

NewInputHook(name := "") {
    ih := InputHook("")
    ih.MinSendLevel := 1               ; ignore this script's own Send
    ih.VisibleText := false            ; typed characters don't reach Start
    ; Modifier and lock keys always reach Windows, so their state stays right
    ih.KeyOpt("{LShift}{RShift}{LCtrl}{RCtrl}{LAlt}{RAlt}{LWin}{RWin}{CapsLock}{NumLock}", "V")
    if (DebugLogFile != "") {
        ; Diagnostics: log every key each InputHook sees
        ih.KeyOpt("{All}", "N")
        ih.OnKeyDown := (h, vk, sc) => Debug(name ": down vk" Format("{:02X}", vk) " input=[" h.Input "]")
        ih.OnKeyUp := (h, vk, sc) => Debug(name ": up vk" Format("{:02X}", vk))
    }
    return ih
}

; --- Handoff ---------------------------------------------------------------------

SummonCmdPal(*) {
    Send CmdPalHotkey
}

WaitingOnChar(ih, chars) {
    Critical "On"
    if (!HandoffActive && ih = Waiting)
        BeginHandoff("char " chars)
}

; Ctrl+V in Start pastes into Command Palette
OnPaste(*) {
    global PrefixKeys
    Critical "On"
    if !HandoffActive {
        BeginHandoff("paste")
        PrefixKeys := "^{vk56}"
    }
}

; Start collecting everything typed, and run the handoff in its own thread.
; The waiting InputHook keeps the characters it already has (the first one
; included); the new one collects the rest.
BeginHandoff(reason) {
    global HandoffActive, PrefixKeys, SentText, LastActivity, Waiting
    HandoffActive := true
    PrefixKeys := ""
    SentText := ""
    LastActivity := A_TickCount
    ; The character was typed with AltGr/Alt held and kept from Start: press a
    ; key that does nothing, so releasing Alt doesn't open Start's menu mode
    ; (Windows treats Alt pressed and released alone as a menu key).
    if GetKeyState("Alt")
        Send "{Blind}{vkE8}"
    StartCapture()
    if (Waiting = "")
        Waiting := NewInputHook()      ; nothing waited (paste from a fresh Start)
    else if Waiting.InProgress
        Waiting.Stop()
    Debug("handoff starts on " reason " (active=" ActiveProcessName() ")")
    SetTimer Handoff, -1
}

; Everything typed since the handoff started, in order
TypedText() {
    return Waiting.Input Capture.Input
}

; Close Start, open Command Palette, and send everything typed into it.
Handoff() {
    global HandoffActive, LastActivity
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
        if (PrefixKeys != "")
            Send PrefixKeys
        started := A_TickCount
        seen := ""
        Loop {
            text := TypedText()
            if (text != seen) {
                seen := text
                LastActivity := A_TickCount
            }
            SyncText(text)
            if !Capture.InProgress
                break
            if (A_TickCount - LastActivity >= 300 || A_TickCount - started >= 10000)
                break
            Sleep 25
        }
    } finally {
        ; Stop collecting and send the rest. Critical, so nothing typed now can
        ; get ahead of the text still to be sent.
        Critical "On"
        if Capture.InProgress
            Capture.Stop()
        SyncText(TypedText())
        if (Capture.EndReason = "EndKey") {
            Send Capture.EndMods "{" Capture.EndKey "}"
            Debug("send: end key " Capture.EndMods "{" Capture.EndKey "}")
        }
        HandoffActive := false
        Debug("handoff: done")
        Critical "Off"
        WatchStart()    ; Start may be in front again (Windows Search fallback)
    }
}

; Bring Command Palette's text up to date with `current`: Backspace for
; characters erased after they were sent, then the new characters.
SyncText(current) {
    global SentText
    change := TextChange(SentText, current)
    if (change.erase > 0)
        Send "{Blind}{Backspace " change.erase "}"
    if (change.add != "")
        Send "{Blind}{Text}" change.add
    if (change.erase > 0 || change.add != "")
        Debug("send: erase " change.erase ", text [" change.add "] (active=" ActiveProcessName() ")")
    SentText := current
}

; How to turn text `old` into `new` by erasing from the end and typing:
; {erase: characters to erase, add: text to type after that}
TextChange(old, new) {
    same := 0
    limit := Min(StrLen(old), StrLen(new))
    while (same < limit && SubStr(old, same + 1, 1) == SubStr(new, same + 1, 1))
        same += 1
    return {erase: StrLen(old) - same, add: SubStr(new, same + 1)}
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

; ==============================================================================
; Auto-Execute Section
; ==============================================================================

; Win + S and Win + Q open Command Palette
Hotkey "#s", SummonCmdPal
Hotkey "#q", SummonCmdPal

; Ctrl+V in Start pastes into Command Palette
HotIfWinActive "ahk_group StartMenu"
Hotkey "^v", OnPaste
HotIfWinActive

UpdateCmdPalState()
SetTimer UpdateCmdPalState, 2000

; Start capturing the moment Start comes to the front
global ForegroundHook := DllCall("SetWinEventHook"
    , "UInt", 0x0003, "UInt", 0x0003            ; EVENT_SYSTEM_FOREGROUND
    , "Ptr", 0, "Ptr", CallbackCreate(WatchStart, , 7)
    , "UInt", 0, "UInt", 0, "UInt", 0, "Ptr")    ; WINEVENT_OUTOFCONTEXT
SetTimer WatchStart, 250
WatchStart()
