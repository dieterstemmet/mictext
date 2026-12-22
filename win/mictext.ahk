#Requires AutoHotkey v2.0
#SingleInstance Force
;@Ahk2Exe-SetName MicText
;@Ahk2Exe-SetDescription MicText offline dictation
;@Ahk2Exe-SetCompanyName MicText contributors
;@Ahk2Exe-SetVersion 0.2.0.0
; MicText: hold hotkey, speak, release -> text typed at the cursor.
; Fully on-device: ffmpeg records, whisper.cpp transcribes, nothing leaves the PC.
; whisper-server keeps the model loaded and listens on 127.0.0.1 only.
; Config: %USERPROFILE%\.mictext\config.ini  (tray icon -> Settings...)
; Tray: brand icons (idle / recording). Waveform: iOS-style rounded pill (GDI+).

; -- paths -------------------------------------------------------------------
BASE      := EnvGet("USERPROFILE") "\.mictext"
CFG_FILE  := BASE "\config.ini"
MIC_FILE  := BASE "\mic.txt"             ; legacy one-liner; migrated into config.ini
; Compiled apps carry their tools/model beside the EXE; personal data stays in BASE.
APP_DIR   := A_IsCompiled ? A_ScriptDir : BASE
BIN_DIR   := APP_DIR "\bin"
MODEL_DIR := APP_DIR "\models"
ICON_DIR  := APP_DIR "\icons"
FFMPEG    := A_IsCompiled ? BIN_DIR "\ffmpeg.exe" : "ffmpeg"
WHISPER   := BIN_DIR "\whisper-cli.exe"
WHISPER_SERVER := BIN_DIR "\whisper-server.exe"
ICON_IDLE := ICON_DIR "\mictext.ico"
ICON_REC  := ICON_DIR "\mictext-rec.ico"

RAW := A_Temp "\mictext.pcm"
WAV := A_Temp "\mictext.wav"
OUT := A_Temp "\mictext-out.txt"
RMS := A_Temp "\mictext-rms.txt"

; -- runtime config (filled by LoadConfig) -----------------------------------
cfgMic    := ""
cfgHotkey := "RCtrl"
cfgModel  := "ggml-base.en.bin"
cfgMinMs  := 300

; Silence gate (keep in sync with mac/mictext.lua and web/src/silence.js):
; dB above the rolling-window floor that counts as speech, and how many such
; frames a real utterance needs (~100ms at astats' ~100 lines/s). Relative,
; never absolute. astats is fixed-rate, so we pass SPEECH_FRAMES directly (the
; web reference rate-derives it; see the framesForRate note in silence.js).
SPEECH_DB     := 12
SPEECH_FRAMES := 10

; Resident transcriber. serverProc is an open process handle: while it is held
; Windows cannot give the server's PID to another process.
serverProc := 0
serverPid := 0
serverPort := 0
serverPath := ""
serverModel := ""
serverStarted := 0
serverReady := false
AUDIO_CTX_MIN := 512

recPid := 0
processing := false ; owns the audio files until stop/transcription has finished
cancelledHold := false ; suppress repeating talk-key downs until release
lastAudioAt := 0
downAt := 0
settingsGui := 0
boundHotkey := ""
recordingUi := false
speechFrames := 0  ; frames this recording that cleared the window floor by SPEECH_DB
capturing := false ; true once ffmpeg has actually opened the device (warming ends)
testingMic := false
testLevel := 0
testStatus := 0
testButton := 0
testSeen := 0
testStarted := 0

; --- learned vocabulary state (hand-port of web/src/terms.js; keep in sync) ---
TERMS_FILE := BASE "\terms.json"  ; not TERMS — AHK names are case-insensitive, clashes with SaveTerms(terms)
PROMPT_MAX_CHARS := 200   ; whisper truncates its prompt from the FRONT
MAX_PAIR_WORDS   := 6     ; longer corrections bias only, never replace
SENTINEL := Chr(0x1F)     ; \x1F Unit Separator; NEVER Chr(0) — AHK strings are
                          ; null-terminated, an embedded NUL would truncate them
lastText := "", lastWin := 0, sinceHook := 0

; -- live waveform meter (tuning: keep in sync with mac/mictext.lua) ---------
; GDI+ layered pill — rounded ends, white bars, dark translucent capsule.
; Matches mac canvas HUD proportions (14 bars × 11px pitch, 26px tall).
BARS := 14
METER_H := 26
METER_W := 17 + BARS * 11   ; 171
gdipToken := 0
meterGui := 0
meterHwnd := 0
meterLevels := []
latest := 0.0
env := 0.0
recent := []
rmsSeen := 0
seen := 0
hiSeen := ""

; -- startup -----------------------------------------------------------------
ResolveIcons()
Gdip_Startup()
LoadConfig()
CheckBundle()
BuildTray()
SetTrayRecording(false)
ApplyHotkey()
UpdateIconTip()
Hotkey("!+f", (*) => FixLast())
BindCancelHotkey()
OnExit(MicTextExit)
if A_IsCompiled && cfgMic = ""
    SetTimer(OpenSettings, -100)

; =============================================================================
; Icons / tray chrome
; =============================================================================

ResolveIcons() {
    ; Prefer this app's icons; source runs also fall back to the repo's icons.
    global ICON_IDLE, ICON_REC, ICON_DIR
    candidates := [
        ICON_DIR,
        A_ScriptDir "\icons",
        A_ScriptDir
    ]
    for dir in candidates {
        idle := dir "\mictext.ico"
        rec  := dir "\mictext-rec.ico"
        if FileExist(idle) {
            ICON_DIR := dir
            ICON_IDLE := idle
            ICON_REC := FileExist(rec) ? rec : idle
            return
        }
    }
}

SetTrayRecording(on) {
    global recordingUi, ICON_IDLE, ICON_REC
    recordingUi := !!on
    path := recordingUi ? ICON_REC : ICON_IDLE
    if FileExist(path)
        TraySetIcon(path)
}

; =============================================================================
; Config
; =============================================================================

LoadConfig() {
    global cfgMic, cfgHotkey, cfgModel, cfgMinMs, CFG_FILE, MIC_FILE
    EnsureConfigFile()
    cfgMic    := IniRead(CFG_FILE, "MicText", "mic", "")
    cfgHotkey := IniRead(CFG_FILE, "MicText", "hotkey", "RCtrl")
    cfgModel  := IniRead(CFG_FILE, "MicText", "model", "ggml-base.en.bin")
    cfgMinMs  := Integer(IniRead(CFG_FILE, "MicText", "min_ms", "300"))
    if (cfgHotkey = "")
        cfgHotkey := "RCtrl"
    if (cfgMinMs < 50)
        cfgMinMs := 50
    if (cfgMic = "" && FileExist(MIC_FILE)) {
        try cfgMic := Trim(FileRead(MIC_FILE), " `t`r`n")
        if (cfgMic != "")
            SaveConfig()
    }
    if !FileExist(ModelPath()) {
        for f in ListModels() {
            cfgModel := f
            break
        }
    }
}

EnsureConfigFile() {
    global CFG_FILE, BASE, cfgMic, cfgHotkey, cfgModel, cfgMinMs
    if FileExist(CFG_FILE)
        return
    DirCreate(BASE)
    cfgMic := ""
    if FileExist(BASE "\mic.txt")
        try cfgMic := Trim(FileRead(BASE "\mic.txt"), " `t`r`n")
    cfgHotkey := "RCtrl"
    cfgModel := "ggml-base.en.bin"
    cfgMinMs := 300
    SaveConfig()
}

SaveConfig() {
    global cfgMic, cfgHotkey, cfgModel, cfgMinMs, CFG_FILE, MIC_FILE
    body := "[MicText]`r`n"
        . "mic=" cfgMic "`r`n"
        . "hotkey=" cfgHotkey "`r`n"
        . "model=" cfgModel "`r`n"
        . "min_ms=" cfgMinMs "`r`n"
    try FileDelete(CFG_FILE)
    ; Windows INI APIs require UTF-16 for Unicode (a UTF-8 BOM hides the section).
    FileAppend(body, CFG_FILE, "UTF-16")
    try FileDelete(MIC_FILE)
    try FileAppend(cfgMic, MIC_FILE, "UTF-8-RAW")
}

ListModels() {
    global MODEL_DIR, BASE
    out := [], seen := Map()
    for dir in [MODEL_DIR, BASE "\models"] {
        loop files dir "\*.bin" {
            key := StrLower(A_LoopFileName)
            if !seen.Has(key) {
                out.Push(A_LoopFileName)
                seen[key] := true
            }
        }
    }
    return out
}

ListMics() {
    global FFMPEG
    out := []
    tmp := A_Temp "\mictext-devices.txt"
    try FileDelete(tmp)
    RunWait(A_ComSpec ' /c ""' FFMPEG '" -hide_banner -list_devices true -f dshow -i dummy 2> "' tmp '""', , "Hide")
    text := ""
    try text := FileRead(tmp)
    try FileDelete(tmp)
    for line in StrSplit(text, "`n", "`r") {
        if RegExMatch(line, '"([^"]+)"\s+\(audio\)', &m)
            out.Push(m[1])
    }
    return out
}

ModelPath() {
    global MODEL_DIR, BASE, cfgModel
    personal := BASE "\models\" cfgModel
    if FileExist(personal)
        return personal
    return MODEL_DIR "\" cfgModel
}

CheckBundle() {
    global FFMPEG, WHISPER, WHISPER_SERVER
    if !A_IsCompiled
        return
    for path in [FFMPEG, WHISPER, WHISPER_SERVER, ModelPath()] {
        if !FileExist(path) {
            MsgBox("Extract the entire MicText ZIP before running MicText.exe.`n"
                . "Keep the bin, models and icons folders beside the EXE.", "MicText", "Icon!")
            ExitApp(1)
        }
    }
}

UpdateIconTip() {
    global cfgHotkey, cfgMic, cfgModel
    micShort := cfgMic != "" ? cfgMic : "(no mic)"
    if (StrLen(micShort) > 40)
        micShort := SubStr(micShort, 1, 37) "..."
    A_IconTip := "MicText — hold " cfgHotkey "`nMic: " micShort "`nModel: " cfgModel
}

; =============================================================================
; Tray
; =============================================================================

BuildTray() {
    global BASE
    A_TrayMenu.Delete()
    A_TrayMenu.Add("Settings...", (*) => OpenSettings())
    A_TrayMenu.Add("Cancel recording", (*) => CancelCapture())
    A_TrayMenu.Add("Reload config", (*) => ReloadAll())
    A_TrayMenu.Add("Open config folder", (*) => Run('explorer.exe "' BASE '"'))
    A_TrayMenu.Add()
    A_TrayMenu.Add("Exit", (*) => ExitApp())
    A_TrayMenu.Default := "Settings..."
}

ReloadAll() {
    CancelCapture()
    LoadConfig()
    ApplyHotkey()
    UpdateIconTip()
    SetTrayRecording(false)
    TrayTip("Config reloaded", "MicText")
}

ApplyHotkey() {
    global cfgHotkey, boundHotkey
    if (boundHotkey != "") {
        try Hotkey("~*" boundHotkey, "Off")
        try Hotkey("~*" boundHotkey " up", "Off")
    }
    boundHotkey := cfgHotkey
    try {
        Hotkey("~*" boundHotkey, (*) => StartRecording(), "On")
        Hotkey("~*" boundHotkey " up", (*) => StopRecording(), "On")
    } catch as e {
        TrayTip("Invalid hotkey: " cfgHotkey "`n" e.Message, "MicText")
        if (cfgHotkey != "RCtrl") {
            cfgHotkey := "RCtrl"
            SaveConfig()
            boundHotkey := "RCtrl"
            Hotkey("~*RCtrl", (*) => StartRecording(), "On")
            Hotkey("~*RCtrl up", (*) => StopRecording(), "On")
        }
    }
}

IsDictating(*) {
    global recPid, testingMic, cfgHotkey
    return recPid && !testingMic && GetKeyVK(cfgHotkey) != 0x1B
}

BindCancelHotkey() {
    HotIf(IsDictating)
    Hotkey("*Esc", (*) => CancelCapture(), "On")
    HotIf()
}

; =============================================================================
; Settings GUI
; =============================================================================

OpenSettings() {
    global settingsGui, cfgMic, cfgHotkey, cfgModel, cfgMinMs, CFG_FILE
    global testLevel, testStatus, testButton
    if settingsGui {
        settingsGui.Show()
        return
    }

    CancelCapture()
    mics := ListMics()
    models := ListModels()
    if (models.Length = 0)
        models.Push(cfgModel != "" ? cfgModel : "ggml-base.en.bin")

    g := Gui("+AlwaysOnTop", "MicText Settings")
    settingsGui := g
    g.SetFont("s10", "Segoe UI")
    g.OnEvent("Close", CloseSettings)
    g.OnEvent("Escape", CloseSettings)

    g.AddText("xm w420", "Microphone (DirectShow)")
    ddMic := g.AddDropDownList("xm w420 r8", mics)
    SelectOrInsert(ddMic, cfgMic, mics)
    ddMic.OnEvent("Change", (*) => StopMicTest())
    testButton := g.AddButton("xm w100", "Test mic")
    testButton.OnEvent("Click", (*) => ToggleMicTest(ddMic))
    testLevel := g.AddProgress("x+10 yp+4 w310 h18 Range0-100", 0)
    testStatus := g.AddText("xm w420 h40", "Test the selected mic, then speak to check its input level.")

    g.AddText("xm w420 Section", "Hold-to-talk hotkey")
    hotkeys := ["RCtrl", "RShift", "RAlt", "F8", "F9", "F10", "F13", "CapsLock", "XButton1", "XButton2"]
    ddHot := g.AddDropDownList("xm w200 r10", hotkeys)
    SelectOrInsert(ddHot, cfgHotkey, hotkeys)
    g.AddText("x+10 yp+4 c666666", "AHK key name (e.g. RCtrl)")

    g.AddText("xm w420", "Whisper model")
    ddModel := g.AddDropDownList("xm w420 r6", models)
    SelectOrInsert(ddModel, cfgModel, models)

    g.AddText("xm", "Ignore holds shorter than (ms)")
    edMin := g.AddEdit("xm w100 Number", String(cfgMinMs))

    g.AddText("xm w420 c666666",
        "RAlt is AltGr on many international layouts — prefer RCtrl or a function key.`n"
        . "Changes apply immediately. Config: " CFG_FILE)

    g.AddButton("xm w100 Default", "Save").OnEvent("Click", (*) => SaveSettingsFromGui(ddMic, ddHot, ddModel, edMin))
    g.AddButton("x+10 w100", "Refresh mics").OnEvent("Click", (*) => RefreshMicList(ddMic))
    g.AddButton("x+10 w100", "Cancel").OnEvent("Click", CloseSettings)

    g.Show()
}

CloseSettings(*) {
    global settingsGui
    StopMicTest()
    if settingsGui {
        try settingsGui.Destroy()
        settingsGui := 0
    }
}

SelectOrInsert(dd, value, list) {
    if (value = "") {
        if list.Length
            dd.Choose(1)
        return
    }
    for i, v in list {
        if (v = value) {
            dd.Choose(i)
            return
        }
    }
    dd.Add([value])
    dd.Choose(list.Length + 1)
}

RefreshMicList(ddMic) {
    StopMicTest()
    selected := ddMic.Text
    mics := ListMics()
    ddMic.Delete()
    if mics.Length
        ddMic.Add(mics)
    SelectOrInsert(ddMic, selected, mics)
    if !mics.Length
        TrayTip("No dshow audio devices found", "MicText")
}

SaveSettingsFromGui(ddMic, ddHot, ddModel, edMin) {
    global cfgMic, cfgHotkey, cfgModel, cfgMinMs
    mic := ddMic.Text
    hot := ddHot.Text
    model := ddModel.Text
    minMs := Integer(edMin.Value)
    if (hot = "") {
        MsgBox("Hotkey cannot be empty.", "MicText", "Icon!")
        return
    }
    if (minMs < 50)
        minMs := 50
    CancelCapture()
    cfgMic := mic
    cfgHotkey := hot
    cfgModel := model
    cfgMinMs := minMs
    SaveConfig()
    ApplyHotkey()
    UpdateIconTip()
    CloseSettings()
    TrayTip("Saved — hold " cfgHotkey " to dictate", "MicText")
}

; =============================================================================
; Capture levels and microphone preview
; =============================================================================

; Preview shares the capture slot with dictation, but writes only level metadata.
; No audio is saved or transcribed while testing.
CaptureInput(mic) {
    ; DirectShow's device default can buffer roughly half a second before delivery.
    return '-f dshow -audio_buffer_size 50 -i audio="' mic '"'
}

CaptureLevelFilter() {
    global RMS
    ; Quote the filename for the filtergraph parser so the escaped drive colon
    ; survives until ametadata parses its options.
    rmsEsc := StrReplace(StrReplace(RMS, "\", "/"), ":", "\:")
    ; DirectShow can deliver half-second packets. Split into 10ms frames so the
    ; meter and the speech gate receive the 100 updates/second they expect.
    return "aresample=16000,asetnsamples=n=160:p=0,astats=metadata=1:reset=1,ametadata=mode=print:key=lavfi.astats.Overall.RMS_level:direct=1:file='" rmsEsc "'"
}

ToggleMicTest(ddMic) {
    global testingMic, recPid, RMS, testSeen, testStarted, testStatus, testButton, FFMPEG
    global processing
    if processing {
        testStatus.Text := "Finishing transcription. Test the mic after the text appears."
        return
    }
    if testingMic {
        StopMicTest()
        return
    }
    if (ddMic.Text = "") {
        testStatus.Text := "Select a microphone first."
        return
    }
    CancelCapture()
    testSeen := 0
    testStarted := A_TickCount
    af := CaptureLevelFilter()
    try Run('"' FFMPEG '" -hide_banner ' CaptureInput(ddMic.Text) ' -ar 16000 -ac 1 -af "' af '" -f null -', , "Hide", &recPid)
    catch as e {
        recPid := 0
        testStatus.Text := "Could not start microphone: " e.Message
        return
    }
    testingMic := true
    testButton.Text := "Stop test"
    testStatus.Text := "Opening microphone..."
    SetTimer(UpdateMicTest, 100)
}

UpdateMicTest() {
    global testingMic, recPid, RMS, testSeen, testStarted, testStatus, testLevel
    if !testingMic
        return
    if !ProcessExist(recPid) {
        StopMicTest()
        testStatus.Text := "Could not read this mic. Check its connection and Windows microphone permissions."
        return
    }
    text := ""
    try text := FileRead(RMS)
    ; Consume complete lines only: ffmpeg may be in the middle of a write.
    end := InStr(text, "`n", , -1)
    pos := testSeen + 1
    if (end > testSeen) {
        chunk := SubStr(text, pos, end - testSeen)
        testSeen := end
        for line in StrSplit(chunk, "`n", "`r") {
            if (p := InStr(line, "RMS_level=")) {
                db := Trim(SubStr(line, p + 10))
                testLevel.Value := IsNumber(db) ? Max(0, Min(100, (db + 60) / 60 * 100)) : 0
                testStatus.Text := IsNumber(db)
                    ? Format("Listening: {:.1f} dBFS - speak and watch the level.", db + 0.0)
                    : "Listening: silence - speak to check the mic."
            }
        }
    }
    if (!testSeen && A_TickCount - testStarted > 10000) {
        StopMicTest()
        testStatus.Text := "No audio received. Check the mic or select another input."
    }
}

StopMicTest() {
    global testingMic, testLevel, testStatus, testButton
    SetTimer(UpdateMicTest, 0)
    if !testingMic
        return
    testingMic := false
    CancelCapture(false)
    testLevel.Value := 0
    testButton.Text := "Test mic"
    testStatus.Text := "Test stopped. Select a mic and click Test mic to listen again."
}

CancelCapture(blockHold := true) {
    global recPid, capturing, RAW, testingMic, processing, cancelledHold
    if processing
        return ; The transcriber still owns RAW/WAV; stopping capture cannot delete them.
    SetTimer(WatchRecording, 0)
    if testingMic {
        StopMicTest()
        return
    }
    processing := true
    try {
        if recPid {
            if blockHold
                cancelledHold := true
            pid := recPid
            recPid := 0
            try {
                ProcessClose(pid)
                ProcessWaitClose(pid, 2)
            }
        }
        capturing := false
        HideMeter()
        SetTrayRecording(false)
        try FileDelete(RAW)
    } finally {
        processing := false
        if cancelledHold
            SetTimer(WatchRecording, 50)
    }
}

; =============================================================================
; GDI+ helpers (minimal subset for layered waveform pill)
; =============================================================================

Gdip_Startup() {
    global gdipToken
    if gdipToken
        return
    if !DllCall("GetModuleHandle", "str", "gdiplus", "ptr")
        DllCall("LoadLibrary", "str", "gdiplus", "ptr")
    si := Buffer(A_PtrSize = 8 ? 24 : 16, 0)
    NumPut("uint", 1, si)  ; GdiplusVersion
    if DllCall("gdiplus\GdiplusStartup", "ptr*", &t := 0, "ptr", si, "ptr", 0)
        return
    gdipToken := t
}

Gdip_Shutdown() {
    global gdipToken
    if gdipToken {
        DllCall("gdiplus\GdiplusShutdown", "ptr", gdipToken)
        gdipToken := 0
    }
}

MicTextExit(*) {
    CancelCapture()
    Cleanup()
    HideMeter()
    Gdip_Shutdown()
}

; Fill a rounded rectangle via GraphicsPath (GdipFillRoundedRectangle is not
; in every GDI+ export set; path arcs are universal).
Gdip_FillRoundRect(pGraphics, pBrush, x, y, w, h, r) {
    if (w <= 0 || h <= 0)
        return
    r := Min(r, w / 2, h / 2)
    if (r < 0.5) {
        DllCall("gdiplus\GdipFillRectangle", "ptr", pGraphics, "ptr", pBrush, "float", x, "float", y, "float", w, "float", h)
        return
    }
    DllCall("gdiplus\GdipCreatePath", "int", 0, "ptr*", &pPath := 0)
    d := r * 2
    ; clockwise: top-left, top-right, bottom-right, bottom-left
    DllCall("gdiplus\GdipAddPathArc", "ptr", pPath, "float", x, "float", y, "float", d, "float", d, "float", 180, "float", 90)
    DllCall("gdiplus\GdipAddPathArc", "ptr", pPath, "float", x + w - d, "float", y, "float", d, "float", d, "float", 270, "float", 90)
    DllCall("gdiplus\GdipAddPathArc", "ptr", pPath, "float", x + w - d, "float", y + h - d, "float", d, "float", d, "float", 0, "float", 90)
    DllCall("gdiplus\GdipAddPathArc", "ptr", pPath, "float", x, "float", y + h - d, "float", d, "float", d, "float", 90, "float", 90)
    DllCall("gdiplus\GdipClosePathFigure", "ptr", pPath)
    DllCall("gdiplus\GdipFillPath", "ptr", pGraphics, "ptr", pBrush, "ptr", pPath)
    DllCall("gdiplus\GdipDeletePath", "ptr", pPath)
}

; =============================================================================
; Waveform meter — iOS-style dark pill, white rounded bars
; =============================================================================

ShowMeter() {
    global meterGui, meterHwnd, meterLevels, latest, env, recent, rmsSeen, seen, speechFrames
    global BARS, METER_W, METER_H, gdipToken
    try {
        if !gdipToken
            Gdip_Startup()
        latest := 0.0, env := 0.0, recent := [], rmsSeen := 0, seen := 0, speechFrames := 0
        meterLevels := []
        loop BARS
            meterLevels.Push(0.0)

        ; WS_EX_LAYERED | WS_EX_TRANSPARENT(click-through) | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW
        meterGui := Gui("+AlwaysOnTop -Caption +ToolWindow +E0x80000 +E0x20 +E0x08000000")
        meterGui.Show("Hide")
        meterHwnd := meterGui.Hwnd

        x := (A_ScreenWidth - METER_W) // 2
        y := A_ScreenHeight - METER_H - 90
        DllCall("SetWindowPos", "ptr", meterHwnd, "ptr", -1, "int", x, "int", y, "int", METER_W, "int", METER_H
            , "uint", 0x0010)  ; SWP_NOACTIVATE

        PaintMeter()
        DllCall("ShowWindow", "ptr", meterHwnd, "int", 8)  ; SW_SHOWNA
        SetTimer(UpdateMeter, 70)
    }
}

PaintMeter() {
    global meterHwnd, meterLevels, BARS, METER_W, METER_H, gdipToken, capturing
    if !meterHwnd || !gdipToken
        return

    ; Create 32bpp ARGB bitmap (GdipCreateBitmapFromScan0 with null scan0 allocates)
    DllCall("gdiplus\GdipCreateBitmapFromScan0", "int", METER_W, "int", METER_H, "int", 0, "int", 0x26200A, "ptr", 0, "ptr*", &pBitmap := 0)
    if !pBitmap
        return
    DllCall("gdiplus\GdipGetImageGraphicsContext", "ptr", pBitmap, "ptr*", &pGraphics := 0)
    DllCall("gdiplus\GdipSetSmoothingMode", "ptr", pGraphics, "int", 4)  ; AntiAlias
    DllCall("gdiplus\GdipSetPixelOffsetMode", "ptr", pGraphics, "int", 2) ; HighQuality
    DllCall("gdiplus\GdipGraphicsClear", "ptr", pGraphics, "uint", 0x00000000)

    ; Pill background — grey while warming, near-black ~95% once audio arrives
    bg := capturing ? 0xF20A0A0A : 0xF23A3A3A
    DllCall("gdiplus\GdipCreateSolidFill", "uint", bg, "ptr*", &pBg := 0)
    Gdip_FillRoundRect(pGraphics, pBg, 0, 0, METER_W, METER_H, METER_H / 2)
    DllCall("gdiplus\GdipDeleteBrush", "ptr", pBg)

    ; Subtle inner edge (iOS material hint)
    DllCall("gdiplus\GdipCreatePen1", "uint", 0x33FFFFFF, "float", 1, "int", 2, "ptr*", &pEdge := 0)
    DllCall("gdiplus\GdipCreatePath", "int", 0, "ptr*", &pEdgePath := 0)
    r := METER_H / 2 - 0.5
    d := r * 2
    x := 0.5, y := 0.5, w := METER_W - 1, h := METER_H - 1
    DllCall("gdiplus\GdipAddPathArc", "ptr", pEdgePath, "float", x, "float", y, "float", d, "float", d, "float", 180, "float", 90)
    DllCall("gdiplus\GdipAddPathArc", "ptr", pEdgePath, "float", x + w - d, "float", y, "float", d, "float", d, "float", 270, "float", 90)
    DllCall("gdiplus\GdipAddPathArc", "ptr", pEdgePath, "float", x + w - d, "float", y + h - d, "float", d, "float", d, "float", 0, "float", 90)
    DllCall("gdiplus\GdipAddPathArc", "ptr", pEdgePath, "float", x, "float", y + h - d, "float", d, "float", d, "float", 90, "float", 90)
    DllCall("gdiplus\GdipClosePathFigure", "ptr", pEdgePath)
    DllCall("gdiplus\GdipDrawPath", "ptr", pGraphics, "ptr", pEdge, "ptr", pEdgePath)
    DllCall("gdiplus\GdipDeletePath", "ptr", pEdgePath)
    DllCall("gdiplus\GdipDeletePen", "ptr", pEdge)

    ; White bars — 3px wide, 11px pitch, rounded, min ~2px so silence is a dot line
    DllCall("gdiplus\GdipCreateSolidFill", "uint", 0xFFFFFFFF, "ptr*", &pBar := 0)
    loop BARS {
        i := A_Index
        c := meterLevels.Has(i) ? meterLevels[i] : 0.0
        l := (i > 1) ? meterLevels[i - 1] : c
        rN := (i < meterLevels.Length) ? meterLevels[i + 1] : c
        v := (l + 2 * c + rN) / 4
        bh := 2 + v * 18
        bx := 10 + (i - 1) * 11
        by := (METER_H - bh) / 2
        Gdip_FillRoundRect(pGraphics, pBar, bx, by, 3, bh, 1.5)
    }
    DllCall("gdiplus\GdipDeleteBrush", "ptr", pBar)
    DllCall("gdiplus\GdipDeleteGraphics", "ptr", pGraphics)

    ; HBITMAP -> memory DC -> UpdateLayeredWindow
    DllCall("gdiplus\GdipCreateHBITMAPFromBitmap", "ptr", pBitmap, "ptr*", &hBitmap := 0, "uint", 0)
    DllCall("gdiplus\GdipDisposeImage", "ptr", pBitmap)
    if !hBitmap
        return

    hdcScreen := DllCall("GetDC", "ptr", 0, "ptr")
    hdcMem := DllCall("CreateCompatibleDC", "ptr", hdcScreen, "ptr")
    old := DllCall("SelectObject", "ptr", hdcMem, "ptr", hBitmap, "ptr")

    size := Buffer(8)
    NumPut("int", METER_W, size, 0)
    NumPut("int", METER_H, size, 4)
    ptSrc := Buffer(8, 0)
    blend := Buffer(4)
    NumPut("uchar", 0, blend, 0)    ; AC_SRC_OVER
    NumPut("uchar", 0, blend, 1)
    NumPut("uchar", 255, blend, 2)  ; alpha
    NumPut("uchar", 1, blend, 3)    ; AC_SRC_ALPHA

    DllCall("UpdateLayeredWindow"
        , "ptr", meterHwnd
        , "ptr", hdcScreen
        , "ptr", 0
        , "ptr", size
        , "ptr", hdcMem
        , "ptr", ptSrc
        , "uint", 0
        , "ptr", blend
        , "uint", 2)  ; ULW_ALPHA

    DllCall("SelectObject", "ptr", hdcMem, "ptr", old)
    DllCall("DeleteObject", "ptr", hBitmap)
    DllCall("DeleteDC", "ptr", hdcMem)
    DllCall("ReleaseDC", "ptr", 0, "ptr", hdcScreen)
}

PushLevel(db) {
    global latest, recent, seen, hiSeen, speechFrames, SPEECH_DB
    seen++
    if (!IsNumber(db) || seen <= 30) { ; skip astats' first ~0.3s of ramp junk
        latest := 0.0
        return
    }
    db := db + 0.0
    recent.Push(db)
    if (recent.Length > 130)
        recent.RemoveAt(1)
    lo := 999.0, hi := -999.0
    for v in recent
        lo := Min(lo, v), hi := Max(hi, v)
    ; Silence gate: count frames well above the clip's own rolling floor.
    ; db is numeric here — astats' -inf digital-silence frames fail IsNumber()
    ; above and return early, so they never reach this count.
    if (db - lo > SPEECH_DB)
        speechFrames++
    if (recent.Length = 130)
        hiSeen := Max(hi, ((hiSeen = "") ? hi : hiSeen) - 0.002)
    hi := Max(hi, (hiSeen = "") ? lo + 40 : hiSeen)
    latest := Max(0, Min(1, (db - lo - 6) / Max(hi - lo - 6, 12))) ** 0.8
}

UpdateMeter() {
    global meterLevels, latest, env, rmsSeen, RMS, capturing, lastAudioAt
    try {
        lines := StrSplit(FileRead(RMS), "`n", "`r")
        while (rmsSeen < lines.Length) {
            rmsSeen++
            if (p := InStr(lines[rmsSeen], "RMS_level=")) {
                lastAudioAt := A_TickCount
                ; ffmpeg writes nothing before the device opens, so the FIRST
                ; RMS line is the first captured sample: warming ends here.
                if (!capturing) {
                    capturing := true
                    A_IconTip := "MicText (recording)"
                }
                PushLevel(Trim(SubStr(lines[rmsSeen], p + 10)))
            }
        }
    }
    env := env + (latest - env) * (latest > env ? 0.7 : 0.4)
    meterLevels.RemoveAt(1)
    meterLevels.Push(env)
    PaintMeter()
}

HideMeter() {
    global meterGui, meterHwnd, RMS
    SetTimer(UpdateMeter, 0)
    if meterGui {
        try meterGui.Destroy()
        meterGui := 0
        meterHwnd := 0
    }
    try FileDelete(RMS)
    UpdateIconTip()
}

; =============================================================================
; Record / transcribe
; =============================================================================

StartRecording() {
    global recPid, downAt, cfgMic, RAW, RMS, capturing, settingsGui, FFMPEG
    global processing, lastAudioAt, cancelledHold
    ; A release may arrive while the process/UI are being created. Queue it until
    ; both exist; only this short setup is critical, never recording or inference.
    wasCritical := A_IsCritical
    Critical("On")
    try {
        if recPid || settingsGui || processing || cancelledHold
            return
        if (cfgMic = "") {
            TrayTip("No mic configured — open Settings from the tray icon", "MicText")
            return
        }
        if !FileExist(ModelPath()) {
            TrayTip("Model missing: " ModelPath(), "MicText")
            return
        }
        downAt := A_TickCount
        lastAudioAt := downAt
        try FileDelete(RAW)
        try FileDelete(RMS)
        af := CaptureLevelFilter()
        ; Flush every packet so release cannot discard buffered short utterances.
        try Run('"' FFMPEG '" -y ' CaptureInput(cfgMic) ' -ar 16000 -ac 1 -af "' af '" -flush_packets 1 -f s16le "' RAW '"', , "Hide", &recPid)
        catch as e {
            recPid := 0
            TrayTip("Could not start microphone: " e.Message, "MicText")
            return
        }
        capturing := false
        A_IconTip := "MicText (warming up...)"
        SetTrayRecording(true)
        ShowMeter()
        SetTimer(WatchRecording, 50)
        ; The model loads while the user speaks. Started from a timer so the
        ; launch runs after this critical section, which is for capture alone.
        SetTimer(StartServer, -1)
    } finally {
        Critical(wasCritical)
    }
}

TalkKeyHeld() {
    global boundHotkey, cfgHotkey
    vk := GetKeyVK(boundHotkey != "" ? boundHotkey : cfgHotkey)
    return !vk || (DllCall("GetAsyncKeyState", "int", vk, "short") & 0x8000)
}

WatchRecording() {
    global recPid, testingMic, lastAudioAt, cancelledHold
    if testingMic
        return
    if !recPid {
        if !cancelledHold || !TalkKeyHeld() {
            cancelledHold := false
            SetTimer(WatchRecording, 0)
        }
        return
    }
    if !ProcessExist(recPid) {
        CancelCapture()
        TrayTip("Microphone stopped. Check the selected mic in Settings.", "MicText")
        return
    }
    ; Check Windows directly: a lost hook callback must not leave the mic open.
    if !TalkKeyHeld() {
        StopRecording()
        return
    }
    if (A_TickCount - lastAudioAt > 10000) {
        CancelCapture()
        TrayTip("No audio received. Check the mic or select another input in Settings.", "MicText")
    }
}

StopRecording() {
    global recPid, downAt, cfgMinMs, RAW, speechFrames, SPEECH_FRAMES, testingMic
    global processing, capturing, cancelledHold
    cancelledHold := false
    if !recPid || testingMic {
        SetTimer(WatchRecording, 0)
        return
    }
    processing := true
    SetTimer(WatchRecording, 0)
    try {
        pid := recPid
        recPid := 0
        cancelled := (A_TickCount - downAt) < cfgMinMs
        failed := !ProcessExist(pid)
        try {
            ProcessClose(pid)
            ProcessWaitClose(pid, 2)
        }
        ; Drain the last level frames before the meter and metadata are removed.
        UpdateMeter()
        quiet := speechFrames < SPEECH_FRAMES
        HideMeter()
        SetTrayRecording(false)
        if failed
            TrayTip("Microphone stopped. Check the selected mic in Settings.", "MicText")
        if (failed || cancelled || quiet) {
            try FileDelete(RAW)
            return
        }
        A_IconTip := "MicText (transcribing...)"
        Transcribe()
    } finally {
        capturing := false
        try HideMeter()
        try SetTrayRecording(false)
        Cleanup()
        processing := false
    }
}

; --- learned vocabulary functions (hand-port of web/src/terms.js) -------------
; AHK v2 ships no JSON parser, so JSON is hand-rolled. RegExReplace is real
; PCRE, so \b and the i) flag work directly (unlike the Lua port's %f frontier
; patterns + manual case-folding), and pass-2 uses StrReplace (literal), so the
; $-escaping the terms.js note warns about is a non-issue here.
NowIso() => FormatTime(A_NowUTC, "yyyy-MM-dd") "T" FormatTime(A_NowUTC, "HH:mm:ss") "Z"
JsonEsc(s) => StrReplace(StrReplace(StrReplace(s, "\", "\\"), '"', '\"'), "`n", " ")
JsonUnesc(s) => StrReplace(StrReplace(s, '\"', '"'), "\\", "\")

Words(s) {
    t := Trim(RegExReplace(s "", "\s+", " "))
    return (t = "") ? [] : StrSplit(t, " ")
}

; Normalization boundary: fields are extracted individually so field ORDER in
; the file doesn't matter (hs.json.write on the Mac doesn't guarantee it), and
; records missing a usable heard/said are dropped.
LoadTerms() {
    global TERMS_FILE
    out := []
    try
        raw := FileRead(TERMS_FILE, "UTF-8")
    catch
        return out
    pos := 1
    while (RegExMatch(raw, "s)\{[^{}]*\}", &rec, pos)) {
        pos := rec.Pos + rec.Len
        block := rec[0]
        if (!RegExMatch(block, '"heard"\s*:\s*"((?:\\.|[^"\\])*)"', &mh)
         || !RegExMatch(block, '"said"\s*:\s*"((?:\\.|[^"\\])*)"', &ms))
            continue
        heard := JsonUnesc(mh[1]), said := JsonUnesc(ms[1])
        if (heard = "" || said = "")
            continue
        n  := RegExMatch(block, '"n"\s*:\s*(\d+)', &mn) ? mn[1] + 0 : 0
        at := RegExMatch(block, '"at"\s*:\s*"([^"]*)"', &ma) ? ma[1] : ""
        out.Push({ heard: heard, said: said, n: n, at: at })
    }
    return out
}

SaveTerms(terms) {
    global TERMS_FILE
    parts := []
    for t in terms {
        at := (t.HasOwnProp("at") && t.at != "") ? t.at : NowIso()
        parts.Push('  {"heard": "' JsonEsc(t.heard) '", "said": "' JsonEsc(t.said) '", "n": ' t.n ', "at": "' at '"}')
    }
    body := "[`n"
    for i, p in parts
        body .= p (i < parts.Length ? ",`n" : "`n")
    body .= "]`n"
    try DirCreate(RegExReplace(TERMS_FILE, "\\[^\\]+$"))
    try FileDelete(TERMS_FILE)
    try FileAppend(body, TERMS_FILE, "UTF-8-RAW")
}

; Newest first, de-duplicated, capped on a word boundary. A word that doesn't
; fit is skipped (not aborted), so one oversized word can't zero the prompt.
PromptFrom(terms) {
    global PROMPT_MAX_CHARS
    seen := Map(), out := [], len := 0
    i := terms.Length
    while (i >= 1) {
        for w in Words(terms[i].said) {
            key := StrLower(w)
            if (seen.Has(key)) {
                continue
            }
            seen[key] := 1
            add := (out.Length ? StrLen(w) + 2 : StrLen(w))
            if (len + add <= PROMPT_MAX_CHARS) {
                out.Push(w)
                len += add
            }
        }
        i--
    }
    result := ""
    for j, w in out
        result .= (j > 1 ? ", " : "") w
    return result
}

Replaceable(t) {
    global MAX_PAIR_WORDS
    w := Words(t.heard)
    return w.Length > 0 && w.Length <= MAX_PAIR_WORDS && (StrLen(Trim(t.heard)) >= 4 || w.Length > 1)
}

EscapeRe(s) => RegExReplace(s, "[\\.\*\+\?\(\)\[\]\{\}\^\$\|]", "\$0")

; Two-pass replacement (mirror of applyTerms): pass 1 swaps each match for a
; numbered sentinel via PCRE (longest-first); pass 2 swaps sentinels for the
; real text with StrReplace, which is LITERAL — so $/% in `said` need no guard.
ApplyTerms(text, terms) {
    global SENTINEL
    out := StrReplace(text "", SENTINEL, "")
    usable := []
    for t in terms
        if (Replaceable(t))
            usable.Push(t)
    loop usable.Length {
        i := A_Index
        while (i > 1 && StrLen(Trim(usable[i-1].heard)) < StrLen(Trim(usable[i].heard))) {
            tmp := usable[i-1], usable[i-1] := usable[i], usable[i] := tmp
            i--
        }
    }
    for i, t in usable {
        heard := Trim(t.heard)
        lead := RegExMatch(heard, "^\w") ? "\b" : ""
        tail := RegExMatch(heard, "\w$") ? "\b" : ""
        out := RegExReplace(out, "i)" lead EscapeRe(heard) tail, SENTINEL i SENTINEL)
    }
    for i, t in usable
        out := StrReplace(out, SENTINEL i SENTINEL, t.said)
    return out
}

Learn(terms, heard, said) {
    h := Trim(heard ""), s := Trim(said "")
    if (h = "" || s = "" || StrLower(h) = StrLower(s))
        return terms
    rest := [], prevN := 0
    for t in terms {
        if (StrLower(t.heard) = StrLower(h))
            prevN := t.n
        else
            rest.Push(t)
    }
    rest.Push({ heard: h, said: s, n: prevN + 1, at: NowIso() })
    return rest
}

; Whisper fed near-silence hallucinates rather than returning "". Matched on
; the WHOLE trimmed transcript, so "thank you for the ride" survives.
; (Keep in sync with mac/mictext.lua and web/src/silence.js.)
IsArtifact(text) {
    static ARTIFACTS := Map(
        ".", 1, "..", 1, "...", 1,
        "[blank_audio]", 1, "(blank_audio)", 1,
        "[silence]", 1, "(silence)", 1, "[ silence ]", 1,
        "you", 1, "thank you", 1, "thank you.", 1,
        "thanks for watching!", 1, "thanks for watching.", 1,
        "bye", 1, "bye.", 1)
    return ARTIFACTS.Has(StrLower(text))
}

; -- resident transcriber ----------------------------------------------------
; A new whisper-cli per utterance reloads the model every time. One
; whisper-server keeps it loaded, so a release pays for inference only. The
; server binds 127.0.0.1 on a port it picks itself, and every route sits under
; a random path made for that run, so a web page or another account that
; finds the port gets a 404.

StartServer() {
    global serverProc, serverPid, serverPort, serverPath, serverModel, serverStarted, serverReady
    global WHISPER_SERVER, BIN_DIR
    model := ModelPath()
    if ServerAlive() && serverModel = model
        return
    StopServer()
    if !FileExist(WHISPER_SERVER) || !(path := SecretPath())
        return
    ; Greedy decoding (-bs 1 -bo 1): beam search took longer and was no more
    ; accurate on the 80 synthetic clips measured.
    ; --port 0: the server binds a free port itself, read back in WaitForServer.
    ; A port chosen here would be free for another process to take first.
    try Run('"' WHISPER_SERVER '" -m "' model '" --host 127.0.0.1 --port 0 --request-path ' path ' -bs 1 -bo 1 -nt', BIN_DIR, "Hide", &pid)
    catch
        return
    ; PROCESS_TERMINATE | PROCESS_SET_QUOTA | SYNCHRONIZE
    if !(proc := DllCall("OpenProcess", "uint", 0x100101, "int", 0, "uint", pid, "ptr")) {
        try ProcessClose(pid)
        return
    }
    serverProc := proc, serverPid := pid, serverPort := 0, serverPath := path, serverModel := model
    serverStarted := A_TickCount, serverReady := false
    ; A server that would outlive MicText is not used.
    if !EndWithApp(proc)
        StopServer()
}

; 128 random bits from Windows' generator (RtlGenRandom), as a URL path.
; Empty when the generator fails: no server starts on a guessable path.
SecretPath() {
    bytes := Buffer(16, 0)
    if !DllCall("advapi32\SystemFunction036", "ptr", bytes, "uint", 16)
        return ""
    path := "/"
    loop 16
        path .= Format("{:02x}", NumGet(bytes, A_Index - 1, "uchar"))
    return path
}

ServerAlive() {
    global serverProc
    return serverProc && DllCall("WaitForSingleObject", "ptr", serverProc, "uint", 0) = 258 ; WAIT_TIMEOUT
}

StopServer() {
    global serverProc, serverPid, serverReady
    if !serverProc
        return
    DllCall("TerminateProcess", "ptr", serverProc, "uint", 0)
    DllCall("CloseHandle", "ptr", serverProc)
    serverProc := 0, serverPid := 0, serverReady := false
}

; Windows closes this job when MicText exits for any reason, a crash included,
; and ends the server with it. False when the process could not be put in it.
EndWithApp(proc) {
    static job := 0
    if !job {
        made := DllCall("CreateJobObject", "ptr", 0, "ptr", 0, "ptr")
        info := Buffer(A_PtrSize = 8 ? 144 : 112, 0) ; JOBOBJECT_EXTENDED_LIMIT_INFORMATION
        NumPut("uint", 0x2000, info, 16)             ; JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        if !made || !DllCall("SetInformationJobObject", "ptr", made, "int", 9, "ptr", info, "uint", info.Size)
            return false
        job := made
    }
    return DllCall("AssignProcessToJobObject", "ptr", job, "ptr", proc) != 0
}

; The loopback port a process listens on, from Windows' table of listeners by
; owner. 0 until it listens.
ListeningPort(pid) {
    table := Buffer(65536)
    ; AF_INET, TCP_TABLE_OWNER_PID_LISTENER
    if DllCall("iphlpapi\GetExtendedTcpTable", "ptr", table, "uint*", table.Size, "int", 0, "uint", 2, "int", 3, "uint", 0)
        return 0
    loop NumGet(table, 0, "uint") {
        row := 4 + (A_Index - 1) * 24 ; MIB_TCPROW_OWNER_PID: state, local address, local port, remote address, remote port, pid
        if (NumGet(table, row + 20, "uint") = pid && NumGet(table, row + 4, "uint") = 0x0100007F) {
            port := NumGet(table, row + 8, "uint") ; network byte order
            return ((port & 0xFF) << 8) | ((port >> 8) & 0xFF)
        }
    }
    return 0
}

ServerRequest(method, path) {
    global serverPort, serverPath
    request := ComObject("WinHttp.WinHttpRequest.5.1")
    request.SetProxy(1)           ; direct: no system proxy may carry this request
    request.Option[6] := false    ; follow no redirect: the audio goes to 127.0.0.1 or nowhere
    ; No receive timeout: inference on a long hold can outlast any fixed limit.
    request.SetTimeouts(0, 2000, 30000, 0)
    request.Open(method, "http://127.0.0.1:" serverPort serverPath path, true)
    return request
}

; Send, then poll, so hotkeys and timers keep running as they did under RunWait.
; Inference gets no time limit: a long hold on a slow PC takes as long as it takes.
ServerResponse(request, body := "", limitMs := 0) {
    began := A_TickCount
    request.Send(body)
    while !request.WaitForResponse(0) {
        if !ServerAlive()
            throw Error("whisper-server stopped")
        if (limitMs && A_TickCount - began > limitMs) {
            request.Abort()
            throw Error("whisper-server did not answer")
        }
        Sleep(10)
    }
    return request
}

; The model is loaded once the health check answers; a short first hold can
; release before that. The wait is counted from the server's start, so a
; server that never reports ready costs 10 s once, then one check per release.
WaitForServer() {
    global serverReady, serverStarted, serverPort, serverPid
    while !serverReady && ServerAlive() {
        if !serverPort
            serverPort := ListeningPort(serverPid)
        if serverPort {
            try {
                health := ServerResponse(ServerRequest("GET", "/health"), , 2000)
                serverReady := health.Status = 200 && InStr(health.ResponseText, '"ok"')
            }
        }
        if serverReady || A_TickCount - serverStarted > 10000
            break
        Sleep(50)
    }
    return serverReady && ServerAlive()
}

ServerTranscribe(audio, prompt, ctx) {
    if !WaitForServer()
        throw Error("whisper-server is not running")
    fields := Map("response_format", "text", "audio_ctx", ctx)
    if (prompt != "")
        fields["prompt"] := prompt
    boundary := "mictext-" A_TickCount "-" Random(100000, 999999)
    request := ServerRequest("POST", "/inference")
    request.SetRequestHeader("Content-Type", "multipart/form-data; boundary=" boundary)
    ServerResponse(request, MultipartBody(boundary, fields, audio))
    if !IsTranscript(request.Status, request.GetResponseHeader("Content-Type"))
        throw Error("whisper-server answered " request.Status ": " request.ResponseText)
    return request.ResponseText
}

; The server reports some failures as JSON under status 200. Typed, that
; would put an error object in the user's document.
IsTranscript(status, contentType) => status = 200 && InStr(contentType, "text/") = 1

; multipart/form-data as the byte array WinHTTP sends unchanged.
MultipartBody(boundary, fields, audio) {
    head := ""
    for name, value in fields
        head .= "--" boundary '`r`nContent-Disposition: form-data; name="' name '"`r`n`r`n' value "`r`n"
    head .= "--" boundary '`r`nContent-Disposition: form-data; name="file"; filename="audio.wav"`r`n'
        . "Content-Type: audio/wav`r`n`r`n"
    tail := "`r`n--" boundary "--`r`n"
    headSize := StrPut(head, "UTF-8") - 1, tailSize := StrPut(tail, "UTF-8") - 1
    body := ComObjArray(0x11, headSize + audio.Size + tailSize) ; VT_UI1
    DllCall("oleaut32\SafeArrayAccessData", "ptr", body, "ptr*", &data := 0)
    StrPut(head, data, headSize, "UTF-8")
    DllCall("RtlMoveMemory", "ptr", data + headSize, "ptr", audio, "ptr", audio.Size)
    StrPut(tail, data + headSize + audio.Size, tailSize, "UTF-8")
    DllCall("oleaut32\SafeArrayUnaccessData", "ptr", body)
    return body
}

; The one-shot path, for an install without whisper-server or a server that failed.
CliTranscribe(audio, prompt, ctx) {
    global WAV, OUT, WHISPER
    file := FileOpen(WAV, "w")
    file.RawWrite(audio)
    file.Close()
    promptArg := (prompt = "") ? "" : ' --prompt "' StrReplace(prompt, '"', "") '"'
    code := RunWait(A_ComSpec ' /c ""' WHISPER '" -m "' ModelPath() '" -f "' WAV '" -nt -np -bs 1 -bo 1 -ac ' ctx promptArg ' > "' OUT '""', , "Hide")
    if (code != 0)
        throw Error("whisper-cli exited with " code)
    return FileRead(OUT, "UTF-8")
}

; 16 kHz mono 16-bit WAV: the capture's raw samples behind a 44-byte header.
WavFrom(pcm) {
    audio := Buffer(44 + pcm.Size)
    NumPut("uint", 0x46464952, "uint", 36 + pcm.Size, "uint", 0x45564157, ; "RIFF" size "WAVE"
        "uint", 0x20746D66, "uint", 16, "ushort", 1, "ushort", 1,         ; "fmt " PCM, 1 channel
        "uint", 16000, "uint", 32000, "ushort", 2, "ushort", 16,          ; rate, bytes/s, align, bits
        "uint", 0x61746164, "uint", pcm.Size, audio)                      ; "data" size
    DllCall("RtlMoveMemory", "ptr", audio.Ptr + 44, "ptr", pcm, "ptr", pcm.Size)
    return audio
}

; Whisper encodes a 30 s window (1500 frames) however short the clip. Encoding
; the clip's length alone is about 9x faster but repeated the sentence on 6 of
; 48 short synthetic clips. None repeated from 384 frames up; the floor here is
; 512 (AUDIO_CTX_MIN) for margin. 50 frames per second of audio, 32000 bytes
; per second of capture; 0 is the full window.
AudioCtx(pcmBytes) {
    global AUDIO_CTX_MIN
    ctx := Max(AUDIO_CTX_MIN, Ceil(pcmBytes / 32000 * 50) + 64)
    return ctx < 1500 ? ctx : 0
}

; Whisper separates segments with newlines. Typed, a newline is Enter.
CleanTranscript(text) => Trim(RegExReplace(text, "\s*[\r\n]+\s*", " "), " `t")

Transcribe() {
    global lastText, lastWin, sinceHook, RAW
    try {
        audio := WavFrom(FileRead(RAW, "RAW"))
        ctx := AudioCtx(audio.Size - 44)
        prompt := PromptFrom(LoadTerms())
        try text := ServerTranscribe(audio, prompt, ctx)
        catch
            text := CliTranscribe(audio, prompt, ctx)
    } catch {
        TrayTip("transcription failed", "MicText")
        return
    } finally
        Cleanup()
    text := CleanTranscript(text)
    if (text = "" || IsArtifact(text))
        return
    fixed := ApplyTerms(text, LoadTerms())
    lastWin := WinExist("A")
    SendText(fixed)
    lastText := fixed
    try sinceHook.Stop()
    sinceHook := InputHook("V")
    sinceHook.Start()
}

Cleanup() {
    global RAW, WAV, OUT
    for f in [RAW, WAV, OUT]
        try FileDelete(f)
}

; "Fix that": correct the last transcript in place and remember the pair.
; Deliberately explicit — nothing reads your screen or diffs your document.
FixLast() {
    global lastText, lastWin, sinceHook
    if (lastText = "") {
        TrayTip("nothing to fix", "MicText")
        return
    }
    heard := lastText
    typedSince := 0
    try typedSince := StrLen(sinceHook.Input)
    ib := InputBox("What did you actually say?", "MicText: fix that", "w420 h130", heard)
    if (ib.Result != "OK")
        return
    corrected := Trim(ib.Value)
    if (corrected = "" || corrected = heard)
        return
    if (WinExist("A") = lastWin && typedSince = 0) {
        Send("{BS " StrLen(heard) "}")
        SendText(corrected)
    } else {
        A_Clipboard := corrected
        TrayTip("correction copied to clipboard", "MicText")
    }
    SaveTerms(Learn(LoadTerms(), heard, corrected))
    lastText := ""
    try sinceHook.Stop()
}
