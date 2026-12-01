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
global Capture := ""         ; InputHook: waits in Start, then collects during a handoff
global HandoffActive := false
global PendingItems := []    ; typing not sent yet, in order: "t<text>", "k<keys>", "e<Enter/Escape>"
global LastActivity := 0     ; A_TickCount of the last key typed during a handoff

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
; capture typing while Start / Windows Search is in front, stop otherwise.
WatchStart(*) {
    Critical "On"
    if HandoffActive
        return
    watching := Capture != "" && Capture.InProgress
    if (IsEnabled() && WinActive("ahk_group StartMenu")) {
        if !watching
            StartCapture()
    } else if watching {
        Capture.Stop()
        Debug("watch: stopped (active=" ActiveProcessName() ")")
    }
}

; Start an InputHook. While waiting in Start (forHandoff false) it only keeps
; typed characters away from Start; other keys still work there. During a
; handoff (forHandoff true) it holds back every key and queues editing and
; navigation keys too. A capture's settings are never changed while it runs.
StartCapture(forHandoff := false) {
    global Capture
    ih := InputHook("")
    ih.MinSendLevel := 1               ; ignore this script's own Send
    ih.VisibleText := false            ; typed characters don't reach Start
    ih.VisibleNonText := !forHandoff
    ih.BackspaceIsUndo := false
    ; Modifier and lock keys always reach Windows, so their state stays right
    ih.KeyOpt("{LShift}{RShift}{LCtrl}{RCtrl}{LAlt}{RAlt}{LWin}{RWin}{CapsLock}{NumLock}", "V")
    if forHandoff
        ih.KeyOpt("{Backspace}{Enter}{NumpadEnter}{Escape}{Tab}{Up}{Down}{Left}{Right}{PgUp}{PgDn}{Home}{End}{Delete}", "N")
    ih.OnChar := CaptureOnChar
    ih.OnKeyDown := CaptureOnKeyDown
    ih.OnEnd := CaptureOnEnd
    ih.Start()
    Capture := ih
    Debug("capture: started " (forHandoff ? "for the handoff" : "waiting in " ActiveProcessName()))
}

; --- Handoff ---------------------------------------------------------------------

SummonCmdPal(*) {
    Send CmdPalHotkey
}

; InputHook callbacks arrive in the order the keys were typed
CaptureOnChar(ih, chars) {
    Critical "On"
    if !HandoffActive {
        if (ih != Capture || !ih.InProgress) {
            ; Collected just before a handoff ended: it belongs after that text
            Send "{Blind}{Text}" chars
            return
        }
        BeginHandoff("char " chars)
    }
    ; Characters the waiting capture collected before it was replaced still
    ; arrive here, in order, ahead of what the handoff capture collects
    QueueText(chars)
}

; Editing and navigation keys pressed during a handoff, queued in order with
; the characters. Enter and Escape finish the handoff once they're sent.
CaptureOnKeyDown(ih, vk, sc) {
    Critical "On"
    if !HandoffActive
        return
    if (vk = 8) {
        QueueBackspace()
        return
    }
    mods := (GetKeyState("Ctrl") ? "^" : "") (GetKeyState("Alt") ? "!" : "") (GetKeyState("Shift") ? "+" : "")
    QueueItem(((vk = 0x0D || vk = 0x1B) ? "e" : "k") mods "{vk" Format("{:02X}", vk) "}")
    Debug("capture: key vk" Format("{:02X}", vk) " queued")
}

CaptureOnEnd(ih) {
    Debug("capture: ended (" ih.EndReason ", handoff=" HandoffActive ", collected=" ih.Input ")")
}

; Ctrl+V in Start pastes into Command Palette
OnPaste(*) {
    Critical "On"
    if !HandoffActive
        BeginHandoff("paste")
    QueueItem("k^{vk56}")
}

; Replace the waiting capture with one that collects all typing, and run the
; handoff in its own thread.
BeginHandoff(reason) {
    global HandoffActive, PendingItems, LastActivity
    HandoffActive := true
    PendingItems := []
    LastActivity := A_TickCount
    waiting := Capture
    StartCapture(true)
    if (waiting != "" && waiting.InProgress)
        waiting.Stop()
    Debug("handoff starts on " reason " (active=" ActiveProcessName() ")")
    SetTimer Handoff, -1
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
    if (n && SubStr(PendingItems[n], 1, 1) = "t") {
        ; Erase the last character of text that wasn't sent yet
        if (StrLen(PendingItems[n]) > 2)
            PendingItems[n] := SubStr(PendingItems[n], 1, -1)
        else
            PendingItems.Pop()
        return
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
            if SendQueued()     ; Enter or Escape was sent
                break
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
        Debug("handoff: done")
        Critical "Off"
        WatchStart()    ; Start may be in front again (Windows Search fallback)
    }
}

; Send the queued items in order. Returns true if an Enter/Escape was sent.
SendQueued() {
    while PendingItems.Length {
        item := PendingItems.RemoveAt(1)
        kind := SubStr(item, 1, 1)
        if (kind = "t")
            Send "{Blind}{Text}" SubStr(item, 2)
        else
            Send SubStr(item, 2)
        Debug("send: " item " (active=" ActiveProcessName() ")")
        if (kind = "e")
            return true
    }
    return false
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
