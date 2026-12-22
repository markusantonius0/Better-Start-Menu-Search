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
; - The first character typed starts the handoff: Command Palette is opened
;   (which closes Start) and the same InputHook holds everything typed, in
;   order, until Command Palette is ready and the typing pauses. The held text
;   is sent as it comes in, so a burst of typing never switches midway from
;   sent text to direct keystrokes (Command Palette may process those two out
;   of order).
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
global CmdPalElevated := false  ; Command Palette runs as administrator and this script doesn't

; Typing capture
global Capture := ""         ; InputHook holding typing while Start is open
global HandoffActive := false
global PrefixKeys := ""      ; keys to send before the text (Ctrl+V)
global SentText := ""        ; typed text already sent to Command Palette
global LastActivity := 0     ; A_TickCount of the last change in the typed text
global HandoffStarted := 0   ; A_TickCount when the current handoff began

; Clicking the Start button while Command Palette is open
global StartClickOn := false     ; whether the click and Windows key hotkeys are on
global WinTap := ""              ; InputHook running while the Windows key is held
global StartButtonRects := []    ; {l, t, r, b} of the Start button on each taskbar
global StartButtonsFor := ""     ; where the taskbars were when they were looked up
global StartButtonError := ""    ; why UI Automation didn't find it (for the debug log)

; Optional diagnostics: set the environment variable CMDPAL_STARTSEARCH_DEBUG=1
; to log key events to %TEMP%\CmdPalStartSearch-debug.log
global DebugLogFile := EnvGet("CMDPAL_STARTSEARCH_DEBUG") ? A_Temp "\CmdPalStartSearch-debug.log" : ""

Debug(msg) {
    ; One handle kept open: opening and closing the file for every line let
    ; something else (an antivirus scan, on a test machine) hold it up, and
    ; the handoff stalled on a log line.
    static file := ""
    if (DebugLogFile = "")
        return
    try {
        if !IsObject(file)
            file := FileOpen(DebugLogFile, "a", "UTF-8")
        file.Write(A_TickCount " " msg "`n")
        file.Read(0)   ; flush
    } catch {
        file := ""
    }
}

; For the debug log
DescribeWindow(hwnd) {
    info := hwnd
    try info .= " " WinGetClass(hwnd) " [" WinGetTitle(hwnd) "]"
    try info .= " " WinGetProcessName(hwnd) " style=" Format("{:#x}/{:#x}", WinGetStyle(hwnd), WinGetExStyle(hwnd))
    return info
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

; Whether process `pid` runs elevated (as administrator)
IsProcessElevated(pid) {
    h := DllCall("OpenProcess", "UInt", 0x1000, "Int", 0, "UInt", pid, "Ptr")  ; PROCESS_QUERY_LIMITED_INFORMATION
    if !h
        return false
    token := 0, elevation := 0, size := 0
    if !DllCall("advapi32\OpenProcessToken", "Ptr", h, "UInt", 0x8, "Ptr*", &token) {  ; TOKEN_QUERY
        denied := (A_LastError = 5)   ; a process at a higher integrity level
        DllCall("CloseHandle", "Ptr", h)
        return denied
    }
    DllCall("advapi32\GetTokenInformation", "Ptr", token, "Int", 20, "UInt*", &elevation, "UInt", 4, "UInt*", &size)  ; TokenElevation
    DllCall("CloseHandle", "Ptr", token)
    DllCall("CloseHandle", "Ptr", h)
    return elevation != 0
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
    global CmdPalRunning, CmdPalHotkey, CmdPalSettingsStamp, CmdPalElevated
    pid := ProcessExist(CmdPalExe)
    ; When PowerToys runs as administrator, so does Command Palette, and
    ; Windows doesn't let this script type into it or bring it to the front.
    ; Stay out of the way then (Start works as usual) and say why, once.
    elevated := pid && !A_IsAdmin && IsProcessElevated(pid)
    if (elevated != CmdPalElevated) {
        CmdPalElevated := elevated
        Debug("state: Command Palette " (elevated ? "runs as administrator; handoff off" : "no longer runs as administrator"))
        if elevated
            TrayTip "PowerToys runs as administrator, so typing in Start can't go to Command Palette. Turn off 'Always run as administrator' in PowerToys settings (General), or run this script as administrator.", "PowerToys Start Search", "Iconi"
    }
    running := pid != 0 && !elevated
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
    global HandoffActive
    Critical "On"
    WatchStartClick()
    if HandoffActive {
        ; Safety net: a handoff takes at most about 20 seconds. If one never
        ; finished, stop holding the keyboard so typing works again.
        if (A_TickCount - HandoffStarted < 30000)
            return
        Debug("watch: handoff did not finish in 30s; releasing the keyboard")
        HandoffActive := false
        if (Capture != "" && Capture.InProgress)
            Capture.Stop()
    }
    watching := Capture != "" && Capture.InProgress
    if (IsEnabled() && WinActive("ahk_group StartMenu")) {
        if !watching
            StartCapture()
    } else if watching {
        Capture.Stop()
        Debug("watch: stopped (active=" ActiveProcessName() ")")
    }
}

; One InputHook per time Start is open. It keeps typed characters away from
; Start (other keys still work there) and holds everything typed. It is never
; replaced mid-typing: a new InputHook can miss the key after a Shift it
; didn't see go down.
StartCapture() {
    global Capture
    ih := InputHook("")
    ih.MinSendLevel := 1               ; ignore this script's own Send
    ih.VisibleText := false            ; typed characters don't reach Start
    ih.VisibleNonText := true          ; other keys still work in Start
    ih.BackspaceIsUndo := true         ; Backspace edits the held text...
    ih.KeyOpt("{Backspace}", "S")      ; ...and is held back (an empty Start search has nothing to erase)
    ; These end the capture and are held back: outside a handoff they are sent
    ; on to Start right away; during one, after the text typed before them.
    ; All settings are made here: changing a running InputHook can drop a key.
    ih.KeyOpt("{Enter}{NumpadEnter}{Escape}{Tab}{Up}{Down}{Left}{Right}{PgUp}{PgDn}{Home}{End}{Delete}", "ES")
    ; Modifier and lock keys always reach Windows, so their state stays right
    ih.KeyOpt("{LShift}{RShift}{LCtrl}{RCtrl}{LAlt}{RAlt}{LWin}{RWin}{CapsLock}{NumLock}", "V")
    ih.OnChar := CaptureOnChar
    ih.OnEnd := CaptureOnEnd
    ih.Start()
    Capture := ih
    Debug("capture: started in " ActiveProcessName())
}

; --- Clicking Start while Command Palette is open ------------------------------------

; With Windows Search open, clicking the Start button closes it. With Command
; Palette open, the click would close it (it loses the focus) and then open
; Start. So while Command Palette is on screen, a click on the Start button is
; kept from the taskbar and closes Command Palette instead. The hotkey is on
; only then; the rest of the time the mouse isn't hooked at all.
WatchStartClick() {
    global StartClickOn
    if HandoffActive     ; don't touch the hooks while typing is being held
        return
    wanted := IsEnabled() && PaletteOnScreen() != 0
    if (wanted != StartClickOn) {
        StartClickOn := wanted
        HotIf IsClickOnStartButton
        Hotkey "*LButton", wanted ? "On" : "Off"
        HotIf
        for key in ["LWin", "RWin"] {
            Hotkey "~" key, wanted ? "On" : "Off"
            Hotkey "~" key " up", wanted ? "On" : "Off"
        }
        Debug("click: watching " (wanted ? "on" : "off"))
        if wanted
            SetTimer FindStartButtons, -1
    } else if (wanted && TaskbarPositions() != StartButtonsFor) {
        ; An auto-hidden taskbar slid in, or a monitor changed. (Only then: a
        ; lookup takes a while, and a click during one may not be caught.)
        SetTimer FindStartButtons, -1
    }
}

TaskbarPositions() {
    positions := ""
    rect := Buffer(16, 0)
    for taskbar in Taskbars() {
        DllCall("GetWindowRect", "Ptr", taskbar, "Ptr", rect)
        Loop 4
            positions .= NumGet(rect, (A_Index - 1) * 4, "Int") ","
    }
    return positions
}

; Command Palette's search window if it is on screen, else 0. (Whether it has
; the focus doesn't matter: right after opening, Windows can take a moment to
; give it the focus. Its settings window doesn't count: that is an ordinary
; window, and clicking Start there should open Start.)
PaletteOnScreen() {
    for hwnd in WinGetList(CmdPalWindow)
        if IsPalette(hwnd)
            return hwnd
    return 0
}

IsPalette(hwnd) {
    try return hwnd && (WinGetExStyle(hwnd) & 0x88) && !IsCloaked(hwnd)   ; WS_EX_TOPMOST | WS_EX_TOOLWINDOW
    return false
}

; Hotkey criterion, so it must be quick: compares with positions found before
IsClickOnStartButton(*) {
    if HandoffActive
        return false
    old := UsePhysicalPixels()
    pt := Buffer(8, 0)
    DllCall("GetCursorPos", "Ptr", pt)
    RestorePixels(old)
    x := NumGet(pt, 0, "Int"), y := NumGet(pt, 4, "Int")
    for r in StartButtonRects
        if (x >= r.l && x < r.r && y >= r.t && y < r.b)
            return PaletteOnScreen() != 0
    return false
}

OnStartClick(*) {
    Debug("click: Start button while Command Palette is open; closing it")
    ClosePalette()
}

; The Windows key pressed and released on its own closes Command Palette too,
; as it closes Windows Search. It still reaches Windows, so Win+E, Win+Alt+Space
; and so on work as always; pressing a key that does nothing during it is what
; keeps Windows from opening Start when it is released.
OnWinDown(*) {
    global WinTap
    if (WinTap != "" || HandoffActive)   ; the key repeats while it is held
        return
    if !IsPalette(WinActive(CmdPalWindow))
        return
    Send "{Blind}{vkE8}"          ; has to arrive before the key is released
    WinTap := InputHook("L0")     ; only to see whether another key is pressed
    WinTap.MinSendLevel := 1
    WinTap.VisibleText := true
    WinTap.VisibleNonText := true
    WinTap.KeyOpt("{All}", "N")
    WinTap.KeyOpt("{LWin}{RWin}", "-N")
    WinTap.OnKeyDown := (ih, vk, sc) => ih.Stop()
    WinTap.Start()
}

OnWinUp(*) {
    global WinTap
    if (WinTap = "")
        return
    alone := WinTap.InProgress
    WinTap.Stop()
    WinTap := ""
    if (alone && PaletteOnScreen()) {
        Debug("click: Windows key while Command Palette is open; closing it")
        ClosePalette()
        ; On a slow machine a very quick tap can be over before the key above
        ; was sent, and Start opens after all: close it again
        deadline := A_TickCount + 300
        while (A_TickCount < deadline) {
            if WinActive("ahk_group StartMenu") {
                Debug("click: Start opened anyway; closing it")
                Send "{Escape}"
                break
            }
            Sleep 10
        }
    }
}

ClosePalette() {
    ; It closes itself when it loses the focus: give that to the window below
    ; it, or to the taskbar if there is none
    try WinActivate WindowBelowPalette()
    deadline := A_TickCount + 700
    while (PaletteOnScreen() && A_TickCount < deadline)
        Sleep 20
    if PaletteOnScreen() {
        Debug("click: still open; closing it with its hotkey")
        SummonCmdPal()
    }
}

; The topmost ordinary window that isn't Command Palette's, else the taskbar
WindowBelowPalette() {
    for hwnd in WinGetList() {   ; visible windows, topmost first
        try {
            if (WinGetProcessName(hwnd) = CmdPalExe || WinGetTitle(hwnd) = "" || WinGetMinMax(hwnd) = -1)
                continue
            if (WinGetExStyle(hwnd) & 0x08000088)   ; NOACTIVATE | TOOLWINDOW | TOPMOST
                continue
            if (WinGetClass(hwnd) ~= "^(Progman|WorkerW|Shell_TrayWnd|Shell_SecondaryTrayWnd)$" || IsCloaked(hwnd))
                continue
            return hwnd
        }
    }
    return DllCall("FindWindow", "Str", "Shell_TrayWnd", "Ptr", 0, "Ptr")
}

; Find the Start button on every taskbar. Windows 11 draws the taskbar itself,
; so ask UI Automation; Windows 10's is a window of its own.
FindStartButtons() {
    global StartButtonRects, StartButtonsFor
    started := A_TickCount
    StartButtonsFor := TaskbarPositions()
    rects := []
    old := UsePhysicalPixels()
    for taskbar in Taskbars() {
        r := StartButtonFromUIA(taskbar)
        if !r
            r := StartButtonFromWindow(taskbar)
        if r
            rects.Push(r)
    }
    RestorePixels(old)
    StartButtonRects := rects
    found := ""
    for r in rects
        found .= " " r.l "," r.t "-" r.r "," r.b " (" r.from ")"
    Debug("click: Start button" (found = "" ? " not found" : " at" found) (StartButtonError = "" ? "" : "; " StartButtonError)
        " (lookup took " (A_TickCount - started) " ms)")
}

; Every monitor's taskbar. (FindWindowEx, because some Windows 11 builds leave
; the taskbar out of the window list that WinGetList and WinExist go through.)
Taskbars() {
    found := []
    for class in ["Shell_TrayWnd", "Shell_SecondaryTrayWnd"] {
        hwnd := 0
        while (hwnd := DllCall("FindWindowEx", "Ptr", 0, "Ptr", hwnd, "Str", class, "Ptr", 0, "Ptr"))
            found.Push(hwnd)
    }
    return found
}

StartButtonFromUIA(taskbar) {
    global StartButtonError
    static uia := "", condition := ""
    StartButtonError := ""
    if (A_PtrSize != 8)
        return 0
    try {
        if !uia
            uia := ComObject("{ff48dba4-60ef-4201-aa87-54103eef594e}", "{30cbe57d-d9d0-452a-ab13-7ac5ac4825ee}")
        if !condition {
            ; AutomationId (30011) = "StartButton", as a VT_BSTR VARIANT
            id := DllCall("oleaut32\SysAllocString", "Str", "StartButton", "Ptr")
            value := Buffer(24, 0)
            NumPut("UShort", 8, value, 0), NumPut("Ptr", id, value, 8)
            ComCall(23, uia, "Int", 30011, "Ptr", value, "Ptr*", &c := 0)    ; CreatePropertyCondition
            DllCall("oleaut32\SysFreeString", "Ptr", id)
            condition := ComValue(13, c)
        }
        ComCall(6, uia, "Ptr", taskbar, "Ptr*", &root := 0)                   ; ElementFromHandle
        root := ComValue(13, root)
        ComCall(5, root, "Int", 4, "Ptr", condition, "Ptr*", &button := 0)    ; FindFirst in descendants
        if !button {
            StartButtonError := "UI Automation: no StartButton in the taskbar"
            return 0
        }
        button := ComValue(13, button)
        rect := Buffer(16, 0)
        ComCall(43, button, "Ptr", rect)                                      ; CurrentBoundingRectangle
        if !(r := RectFrom(rect, "UI Automation"))
            StartButtonError := "UI Automation: StartButton has an empty rectangle"
        return r
    } catch as e {
        StartButtonError := "UI Automation: " e.Message " (line " e.Line ")"
    }
    return 0
}

StartButtonFromWindow(taskbar) {
    hwnd := DllCall("FindWindowEx", "Ptr", taskbar, "Ptr", 0, "Str", "Start", "Ptr", 0, "Ptr")
    if (!hwnd || !DllCall("IsWindowVisible", "Ptr", hwnd))
        return 0
    rect := Buffer(16, 0)
    DllCall("GetWindowRect", "Ptr", hwnd, "Ptr", rect)
    return RectFrom(rect, "window")
}

RectFrom(rect, from) {
    r := {l: NumGet(rect, 0, "Int"), t: NumGet(rect, 4, "Int"), r: NumGet(rect, 8, "Int"), b: NumGet(rect, 12, "Int"), from: from}
    return (r.r > r.l && r.b > r.t) ? r : 0
}

; Work in real screen pixels, so monitors with different scaling line up
UsePhysicalPixels() {
    try return DllCall("SetThreadDpiAwarenessContext", "Ptr", -4, "Ptr")   ; PER_MONITOR_AWARE_V2
    return 0
}

RestorePixels(old) {
    if old
        try DllCall("SetThreadDpiAwarenessContext", "Ptr", old, "Ptr")
}

; --- Handoff ---------------------------------------------------------------------

SummonCmdPal(*) {
    Send CmdPalHotkey
}

; The first character typed in Start starts the handoff
; (Callbacks for later characters can arrive after the handoff has finished;
; the capture has stopped by then, so they are ignored. Its text was read
; directly.)
CaptureOnChar(ih, chars) {
    Critical "On"
    if (!HandoffActive && ih = Capture && ih.InProgress)
        BeginHandoff("char " chars)
}

; An end key pressed in Start with nothing typed: pass it on to Start
CaptureOnEnd(ih) {
    Debug("capture: ended (" ih.EndReason " " ih.EndKey ", collected=[" ih.Input "])")
    if (!HandoffActive && ih = Capture && ih.EndReason = "EndKey") {
        Send ih.EndMods "{" ih.EndKey "}"
        WatchStart()
    }
}

; Ctrl+V in Start pastes into Command Palette
OnPaste(*) {
    global PrefixKeys
    Critical "On"
    if !HandoffActive {
        if !(Capture != "" && Capture.InProgress)
            StartCapture()
        BeginHandoff("paste")
        PrefixKeys := "^{vk56}"
    }
}

; Run the handoff in its own thread. The InputHook keeps running unchanged;
; its text is read straight from it, so nothing depends on when its callbacks
; run, and the end keys stop it and are sent after the text.
BeginHandoff(reason) {
    global HandoffActive, PrefixKeys, SentText, LastActivity, HandoffStarted
    HandoffActive := true
    HandoffStarted := A_TickCount
    PrefixKeys := ""
    SentText := ""
    LastActivity := A_TickCount
    ; Typed with AltGr/Alt held and kept from Start: press a key that does
    ; nothing, so releasing Alt doesn't put Start into menu mode
    if GetKeyState("Alt")
        Send "{Blind}{vkE8}"
    Debug("handoff starts on " reason " (active=" ActiveProcessName() ")")
    SetTimer Handoff, -1
}

; Close Start, open Command Palette, and send everything typed into it.
Handoff() {
    global HandoffActive, SentText
    try {
        ; 1. Close Start / Windows Search; Command Palette can't take the focus
        ;    while Start has it. Wait (up to a second) for modifier keys to be
        ;    let go first: Escape with Ctrl held would be Ctrl+Esc (which opens
        ;    Start), and keys sent while Shift is held can disturb the capture.
        ;    The capture keeps holding everything typed meanwhile.
        ;    Also wait for a pause in the typing (no new text for 150 ms): a key
        ;    typed just after the Escape, while Start is closing, can be lost.
        deadline := A_TickCount + 1000
        lastText := Capture.Input, lastChange := A_TickCount
        while (A_TickCount < deadline) {
            if (Capture.Input != lastText)
                lastText := Capture.Input, lastChange := A_TickCount
            if (!AnyModifierDown() && A_TickCount - lastChange >= 150)
                break
            Sleep 5
        }
        Send ModifiersOtherThanShiftDown() ? "{Escape}" : "{Blind}{Escape}"
        Debug("handoff: Escape sent (text so far [" Capture.Input "])")
        Sleep 50

        ; 2. Open Command Palette and wait for its search box
        ready := OpenCmdPal()
        Debug("handoff: sent " CmdPalHotkey ", Command Palette " (ready ? "ready" : "did not open") " (active=" ActiveProcessName() ")")
        if !ready
            FallBackToSearch()

        ; 3. Send what was typed, and keep holding and sending until the typing
        ;    pauses (or an end key such as Enter is pressed)
        Loop 3 {
            if (PrefixKeys != "")
                Send PrefixKeys
            SendWhileTyping()
            ; Command Palette can still hide itself now, with the text in it.
            ; Open it again and start over, before Enter is sent to it.
            if (!ready || CmdPalShown())
                break
            Debug("handoff: Command Palette hid itself after the text was sent")
            SentText := ""
            if (ready := OpenCmdPal())
                Send "^{vk41}{Backspace}"   ; it may have kept the text: Ctrl+A, Backspace
            else
                FallBackToSearch()
        }
    } finally {
        ; Stop holding keys and send the rest. Critical, so nothing typed now
        ; can get ahead of the text still to be sent.
        Critical "On"
        if Capture.InProgress
            Capture.Stop()
        SyncText(Capture.Input)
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

; Send the held text, and more of it as it is typed, until nothing new came for
; 300 ms or the capture ended
SendWhileTyping() {
    global LastActivity
    started := A_TickCount
    seen := ""
    Loop {
        text := Capture.Input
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
    if !Capture.InProgress
        Sleep 100   ; give Command Palette time to react before the end key
}

; Command Palette can't be used: hide it if it is on screen, and open Windows
; Search so the text can go there.
FallBackToSearch() {
    ; Command Palette did not open (for example, its hotkey changed in
    ; the last two seconds). Give the text to Windows Search instead.
    TrayTip "Command Palette did not open, so your search went to Windows Search.", "PowerToys Start Search", "Iconi"
    Debug("handoff: foreground=" DescribeWindow(DllCall("GetForegroundWindow", "Ptr")) "; Command Palette=" DescribeWindow(CmdPalShown()))
    ; Don't leave a Command Palette that opened without the keyboard
    ; focus floating on screen: it couldn't be typed in, and it only
    ; closes itself when it loses the focus it never had. Its hotkey
    ; hides it.
    if CmdPalShown() {
        Debug("handoff: hiding Command Palette, which is open without the focus")
        SummonCmdPal()
        Sleep 200
    }
    if !WinActive("ahk_group StartMenu") {
        Send "{LWin}"
        WaitForStart(2)
    }
    Sleep 150
}

; Open Command Palette and wait until it is in front. Returns true if it is.
; Its hotkey toggles it, so it is pressed again only when Command Palette was
; on screen before and now isn't: a second press could hide one that is still
; opening on a slow machine. Two things can go wrong right after Start closes:
; - Windows keeps it behind other windows (focus rules): bring it to the front.
; - It gets the focus, loses it for a moment, and hides itself. It can then
;   even still be the foreground window, only invisible: open it again.
OpenCmdPal() {
    seen := CmdPalShown() != 0
    SummonCmdPal()
    if WaitForCmdPalReady(1)
        return true
    Loop 5 {
        if (hwnd := CmdPalShown()) {
            seen := true
            Debug("handoff: Command Palette is open but not in front; activating it")
            try WinActivate hwnd
            if WaitForCmdPalReady(0.5)
                return true
        } else if (seen || WinActive(CmdPalWindow)) {
            seen := true
            Debug("handoff: Command Palette was open and is hidden now; pressing its hotkey again")
            SummonCmdPal()
            if WaitForCmdPalReady(1)
                return true
        } else {
            if (A_Index > 1)
                return false
            if WaitForCmdPalReady(2)     ; still starting up
                return true
        }
    }
    return false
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

AnyModifierDown() {
    return GetKeyState("Shift") || ModifiersOtherThanShiftDown()
}

ModifiersOtherThanShiftDown() {
    return GetKeyState("Ctrl") || GetKeyState("Alt") || GetKeyState("LWin") || GetKeyState("RWin")
}

; The Command Palette window if it is on screen, else 0. Its window can exist
; and count as visible while hidden: Command Palette hides it by cloaking it
; (DWM), which WinExist doesn't see.
CmdPalShown() {
    for hwnd in WinGetList(CmdPalWindow) {
        if IsCloaked(hwnd)
            continue
        try {
            if (WinGetMinMax(hwnd) = -1)
                continue
            WinGetPos , , &w, &h, hwnd
            if (w > 50 && h > 50)
                return hwnd
        }
    }
    return 0
}

IsCloaked(hwnd) {
    cloaked := 0
    try DllCall("dwmapi\DwmGetWindowAttribute", "Ptr", hwnd, "UInt", 14, "UInt*", &cloaked, "UInt", 4)  ; DWMWA_CLOAKED
    return cloaked != 0
}

; Wait for the Command Palette window to become active. Returns true if it did.
WaitForCmdPalReady(seconds) {
    if !WinWaitActive(CmdPalWindow, , seconds)
        return false
    ; Give the WinUI3 XAML tree time to render and focus the search box
    ; (slower machines, e.g. ARM64 running x64 AutoHotkey, need the margin)
    Sleep 250
    ; It can hide itself again meanwhile (see OpenCmdPal). WinActive alone
    ; doesn't tell: it is also true for the hidden (cloaked) window.
    return WinActive(CmdPalWindow) && CmdPalShown()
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

; Clicking Start while Command Palette is open closes it (WatchStartClick
; turns this on while Command Palette is on screen)
HotIf IsClickOnStartButton
Hotkey "*LButton", OnStartClick, "Off"
HotIf
for key in ["LWin", "RWin"] {
    Hotkey "~" key, OnWinDown, "Off"
    Hotkey "~" key " up", OnWinUp, "Off"
}
SetTimer FindStartButtons, -1   ; the first lookup is slow; later ones aren't

UpdateCmdPalState()
SetTimer UpdateCmdPalState, 2000

; Start capturing the moment Start comes to the front
global ForegroundHook := DllCall("SetWinEventHook"
    , "UInt", 0x0003, "UInt", 0x0003            ; EVENT_SYSTEM_FOREGROUND
    , "Ptr", 0, "Ptr", CallbackCreate(WatchStart, , 7)
    , "UInt", 0, "UInt", 0, "UInt", 0, "Ptr")    ; WINEVENT_OUTOFCONTEXT
SetTimer WatchStart, 250
WatchStart()
