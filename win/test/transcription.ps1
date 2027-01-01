# Full local speech -> PCM -> Whisper -> textbox check, using synthesized speech.
param([string]$PackageDirectory)
$ErrorActionPreference = 'Stop'
$ahk = "$env:ProgramFiles\AutoHotkey\v2\AutoHotkey64.exe"
if (-not (Test-Path $ahk)) { $ahk = "$env:LOCALAPPDATA\Programs\AutoHotkey\v2\AutoHotkey64.exe" }
if ($PackageDirectory) { $ahk = Join-Path $PackageDirectory 'MicText.exe' }
$tempDir = Join-Path ([IO.Path]::GetTempPath()) ('mictext-transcription-' + [guid]::NewGuid())
New-Item -ItemType Directory $tempDir | Out-Null
try {
    Add-Type -AssemblyName System.Speech
    $voice = New-Object System.Speech.Synthesis.SpeechSynthesizer
    try {
        $voice.SetOutputToWaveFile((Join-Path $tempDir 'speech.wav'))
        $voice.Speak('The quick brown fox jumps over the lazy dog.')
    } finally { $voice.Dispose() }
    $source = Get-Content -Raw -Encoding UTF8 "$PSScriptRoot\..\mictext.ahk"
    $start = $source.IndexOf('ResolveIcons()')
    $end = $source.IndexOf('; =============================================================================', $start)
    $source = $source.Remove($start, $end - $start).Insert($start, "RunTest()`nExitApp()`n")
    # Exercise the production capture command with a file input instead of hardware.
    if (-not $source.Contains('CaptureInput(mic) {')) {
        throw 'Capture adapter changed; update the synthetic input before running this test.'
    }
    $source = $source.Replace('CaptureInput(mic) {', 'OriginalCaptureInput(mic) {')
    $source = $source.Replace("`nTalkKeyHeld() {", "`nOriginalTalkKeyHeld() {")
    # Inference can take seconds; re-establish the test target immediately before
    # the real SendText call so unrelated foreground activity cannot race the check.
    $source = $source.Replace('    lastWin := WinExist("A")', "    FocusTestTextbox()`n    lastWin := WinExist(`"A`")")
    $tests = @'
CaptureInput(mic) {
    return '-stream_loop -1 -re -i "' A_ScriptDir '\speech.wav"'
}
TalkKeyHeld() {
    global testTalkHeld
    return testTalkHeld
}
TrayTip(text, title := "", options := "") {
    global lastNotice
    lastNotice := text
}
RunTest() {
    global
    if A_Args.Length {
        APP_DIR := A_Args[1]
        BIN_DIR := APP_DIR "\bin"
        MODEL_DIR := APP_DIR "\models"
        WHISPER := BIN_DIR "\whisper-cli.exe"
        WHISPER_SERVER := BIN_DIR "\whisper-server.exe"
        FFMPEG := BIN_DIR "\ffmpeg.exe"
    }
    RAW := A_ScriptDir "\audio.pcm"
    WAV := A_ScriptDir "\audio.wav"
    OUT := A_ScriptDir "\out.txt"
    RMS := A_ScriptDir "\rms.txt"
    TERMS_FILE := A_ScriptDir "\terms.json"
    cfgMic := "Synthetic speech"
    boundHotkey := "F13"
    testTalkHeld := false
    failed := false
    lastNotice := ""
    try {
        Check(AudioCtx(3 * 32000) = 512, "A short clip keeps the 512-frame floor; got " AudioCtx(3 * 32000))
        Check(AudioCtx(20 * 32000) = 1064, "A 20 s clip gets its length plus margin; got " AudioCtx(20 * 32000))
        Check(AudioCtx(29 * 32000) = 0 && AudioCtx(90 * 32000) = 0, "Clips near or past 30 s use Whisper's full window")
        ; A newline would be typed as Enter and could submit the form being dictated into.
        Check(CleanTranscript(" One two.`n Three.`r`n") = "One two. Three.",
            "Segments must join into one line; got: " CleanTranscript(" One two.`n Three.`r`n"))

        Check(IsTranscript(200, "text/html; charset=utf-8"), "A text answer is a transcript")
        Check(!IsTranscript(200, "application/json") && !IsTranscript(400, "text/html; charset=utf-8"),
            "A JSON or failed answer must never be typed")

        g := Gui(, "MicText transcription test")
        textbox := g.AddEdit("w500 h80")
        g.Show()

        cli := WHISPER
        WHISPER := A_ScriptDir "\absent-cli.exe" ; only the resident server can answer
        Dictate("resident server")
        resident := serverPid
        firstPath := serverPath
        Check(resident && ProcessExist(resident), "The server must stay loaded after an utterance")
        Check(Reachable("127.0.0.1", serverPath "/health") = 200, "The server must answer on loopback")
        for address in SysGetIPAddresses()
            Check(!Reachable(address, serverPath "/health"), "The server must not listen on " address)
        ; Without the run's secret path no route answers, to a web page or another account.
        Check(serverPort && ListeningPort(serverPid) = serverPort, "The port in use must be the one Windows lists for the server process; got " serverPort)
        Check(!ListeningPort(ProcessExist()), "A process that listens on nothing has no port")
        Check(StrLen(serverPath) = 33, "Each run needs its own 128-bit path; got " serverPath)
        for route in ["/health", "/inference", "/load", "/"]
            Check(Reachable("127.0.0.1", route) = 404, route " must not answer without the secret path; got " Reachable("127.0.0.1", route))
        ; A server that never reports ready costs its wait once, not on every release.
        realPath := serverPath, serverPath := "/absent", serverReady := false, serverStarted := A_TickCount - 60000
        began := A_TickCount
        Check(!WaitForServer() && A_TickCount - began < 2000,
            "An unready server past its start-up wait must be given up on at once; took " (A_TickCount - began) " ms")
        serverPath := realPath
        Dictate("second utterance")
        Check(serverPid = resident, "A second utterance must reuse the loaded server")

        ; A server that dies during a hold must not lose the utterance.
        WHISPER := cli
        Dictate("one-shot fallback", true)

        WHISPER := A_ScriptDir "\absent-cli.exe"
        Dictate("restarted server")
        Check(serverPid != resident && ProcessExist(serverPid), "The next hold must start a new server")
        Check(serverPath != firstPath, "A new server must get a new secret path")
        FileAppend(serverPid, A_ScriptDir "\server.pid")
        g.Destroy()
        FileAppend("PASS: capture, release, speech gate, resident server, loopback only, one-shot fallback, restart, textbox insertion`n", "*")
    } catch as e {
        CancelCapture()
        FileAppend("FAIL: " e.Message " at " e.Line "`n", "*")
        failed := true
    }
    Gdip_Shutdown()
    if failed
        ExitApp(1)
}
Dictate(label, killServer := false) {
    global
    textbox.Value := ""
    lastText := ""
    testTalkHeld := true
    ; StartRecording uses the real command, with just its input replaced.
    StartRecording()
    Check(recPid, label ": capture must start; settings=" (!!settingsGui) "; processing=" processing "; blocked=" cancelledHold)
    ; Measure the short clip from the first level frame, excluding FFmpeg startup.
    deadline := A_TickCount + 10000
    while recPid && !capturing && A_TickCount < deadline
        Sleep(10)
    Check(recPid && capturing, label ": synthetic speech must reach the capture meter")
    Sleep(2000)
    Check(FileExist(RAW) && FileGetSize(RAW) > 16000,
        label ": short recording must reach disk before ffmpeg is terminated; capture=" recPid
        . "; bytes=" (FileExist(RAW) ? FileGetSize(RAW) : 0) "; notice=" lastNotice)
    ; Finish the phrase, then exercise release, the speech gate and SendText.
    Sleep(1500)
    if killServer {
        ProcessClose(serverPid)
        ProcessWaitClose(serverPid, 2)
    }
    FocusTestTextbox()
    testTalkHeld := false
    StopRecording()
    ; Let this script's own GUI process the input messages from SendText.
    Sleep(100)
    Check(InStr(StrLower(textbox.Value), "quick brown fox"),
        label ": Whisper must transcribe and insert speech into the textbox; speech frames: " speechFrames
        . "; transcript: " lastText "; textbox: " textbox.Value "; notice=" lastNotice)
    Check(!InStr(textbox.Value, "`n"), label ": the transcript must be typed as one line")
    Check(!FileExist(RAW) && !FileExist(WAV) && !FileExist(OUT), label ": no audio or transcript file may remain")
}
; The HTTP status a route answers with, or 0 when nothing answers.
Reachable(host, route) {
    global serverPort
    try {
        request := ComObject("WinHttp.WinHttpRequest.5.1")
        request.SetProxy(1) ; direct: the secret path must not reach a proxy, nor a proxy answer for the server
        request.SetTimeouts(0, 1000, 1000, 1000)
        request.Open(route = "/inference" || route = "/load" ? "POST" : "GET", "http://" host ":" serverPort route, false)
        request.Send()
        return request.Status
    } catch
        return 0
}
FocusTestTextbox() {
    global g, textbox
    WinActivate(g.Hwnd)
    Check(WinWaitActive(g.Hwnd, , 2), "Test textbox must be active at insertion")
    textbox.Focus()
}
Check(ok, message) {
    if !ok
        throw Error(message)
}
'@
    $path = Join-Path $tempDir 'transcription.ahk'
    [IO.File]::WriteAllText($path, $source + "`n" + $tests, [Text.UTF8Encoding]::new($true))
    if ($PackageDirectory) {
        & $ahk /script /ErrorStdOut $path $PackageDirectory | Out-Host
    } else {
        & $ahk /ErrorStdOut $path | Out-Host
    }
    if ($LASTEXITCODE -ne 0) { throw "Transcription checks failed ($LASTEXITCODE)" }
    # Windows ends the server with the app, however the app exits.
    $serverId = [int](Get-Content -LiteralPath (Join-Path $tempDir 'server.pid'))
    $deadline = (Get-Date).AddSeconds(3)
    while ((Get-Process -Id $serverId -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 100 }
    if (Get-Process -Id $serverId -ErrorAction SilentlyContinue) { throw 'whisper-server must stop when MicText exits' }
    Write-Host 'PASS: whisper-server stopped with the app'
} finally {
    if ((Split-Path $tempDir -Parent) -ne [IO.Path]::GetTempPath().TrimEnd('\')) { throw 'Unexpected test directory' }
    Remove-Item -LiteralPath $tempDir -Recurse -Force
}
