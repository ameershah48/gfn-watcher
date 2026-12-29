# Watches GeForce NOW for "Session Ended Due to Inactivity", closes the dialog
# and relaunches the game. Requires Windows PowerShell 5.1 (built into Windows 10).
param(
    [string]$Shortcut = '',            # default: the F1 2021 GeForce NOW desktop/Start Menu shortcut
    [int]$IntervalSeconds = 60,        # how often to look
    [int]$IdleSeconds = 60,            # pause until mouse/keyboard are untouched this long; 0 = never pause
    [int]$CooldownSeconds = 90,        # wait after a relaunch before looking again
    [int]$MaxRelaunches = 0,           # 0 = no limit; otherwise stop after this many
    [string[]]$ProcessName = @('GeForceNOW', 'GeForceNOWStreamer'),
    [switch]$ShowWindow,               # keep the watcher window open instead of minimizing it
    [switch]$DryRun,                   # report the dialog but do not click or launch
    [string]$TestImage = ''            # check one image file, then exit
)
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Drawing, System.Runtime.WindowsRuntime
Add-Type @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class Win {
    public struct RECT { public int Left, Top, Right, Bottom; }
    public struct POINT { public int X, Y; }
    delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc p, IntPtr l);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("kernel32.dll")] static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);
    public static void MinimizeConsole() { var h = GetConsoleWindow(); if (h != IntPtr.Zero) ShowWindow(h, 6); }
    [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr dc, uint flags);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT p);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] static extern void mouse_event(uint f, int x, int y, uint d, UIntPtr e);
    [DllImport("user32.dll")] static extern void keybd_event(byte k, byte s, uint f, UIntPtr e);
    struct LASTINPUTINFO { public uint cbSize, dwTime; }
    [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LASTINPUTINFO i);
    public static double IdleSeconds() {
        var i = new LASTINPUTINFO(); i.cbSize = (uint)Marshal.SizeOf(i);
        if (!GetLastInputInfo(ref i)) return 0;
        return unchecked((uint)Environment.TickCount - i.dwTime) / 1000.0;
    }
    public static void Click() { mouse_event(2,0,0,0,UIntPtr.Zero); System.Threading.Thread.Sleep(60); mouse_event(4,0,0,0,UIntPtr.Zero); }
    // Windows only lets a background program take focus after some input; an Alt tap provides it.
    public static bool Focus(IntPtr h) {
        if (GetForegroundWindow() == h) return true;
        keybd_event(0x12,0,0,UIntPtr.Zero); SetForegroundWindow(h); keybd_event(0x12,0,2,UIntPtr.Zero);
        System.Threading.Thread.Sleep(400);
        return GetForegroundWindow() == h;
    }
    public static IntPtr[] WindowsOf(int[] pids) {
        var set = new HashSet<int>(pids); var found = new List<IntPtr>();
        EnumWindows((h, l) => {
            uint pid; GetWindowThreadProcessId(h, out pid); RECT r;
            if (set.Contains((int)pid) && IsWindowVisible(h) && !IsIconic(h) && GetWindowRect(h, out r)
                && r.Right - r.Left > 300 && r.Bottom - r.Top > 200) found.Add(h);
            return true;
        }, IntPtr.Zero);
        return found.ToArray();
    }
}
'@
[void][Win]::SetProcessDPIAware()

[void][Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType = WindowsRuntime]
[void][Windows.Graphics.Imaging.BitmapDecoder, Windows.Foundation, ContentType = WindowsRuntime]
[void][Windows.Graphics.Imaging.BitmapTransform, Windows.Foundation, ContentType = WindowsRuntime]
[void][Windows.Graphics.Imaging.BitmapBounds, Windows.Foundation, ContentType = WindowsRuntime]
[void][Windows.Graphics.Imaging.BitmapInterpolationMode, Windows.Foundation, ContentType = WindowsRuntime]
[void][Windows.Graphics.Imaging.SoftwareBitmap, Windows.Foundation, ContentType = WindowsRuntime]
$script:AsTask = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and
    $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' } | Select-Object -First 1
$script:Ocr = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
if (-not $script:Ocr) { throw 'Windows text recognition (OCR) is not available for your languages.' }

function Write-Log([string]$Text) {
    $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Text
    Write-Host $line
    Add-Content -Path (Join-Path $PSScriptRoot 'watcher.log') -Value $line -Encoding UTF8
}

function Test-UserActive { $IdleSeconds -gt 0 -and [Win]::IdleSeconds() -lt $IdleSeconds }

function Wait-WinRt($Operation, [type]$ResultType) {
    $task = $script:AsTask.MakeGenericMethod($ResultType).Invoke($null, @($Operation))
    $task.GetAwaiter().GetResult()
}

# Returns $null, or the dialog's CLOSE button centre in image pixels (X/Y are -1 if not located).
# Small text is often missed, so the middle of the image (where the dialog sits) is enlarged first.
function Find-Dialog([System.IO.Stream]$Image) {
    $ras = [System.IO.WindowsRuntimeStreamExtensions]::AsRandomAccessStream($Image)
    $decoder = Wait-WinRt ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($ras)) ([Windows.Graphics.Imaging.BitmapDecoder])
    $w = [double]$decoder.PixelWidth; $h = [double]$decoder.PixelHeight
    $limit = [double][Windows.Media.Ocr.OcrEngine]::MaxImageDimension
    $found = $null
    foreach ($pass in @(@(2.0, 0.6), @(3.0, 0.6), @(1.5, 0.6), @(1.0, 1.0))) {
        $part = $pass[1]
        $scale = [Math]::Min($pass[0], ($limit - 2) / ([Math]::Max($w, $h) * $part))
        $sw = [Math]::Floor($w * $scale); $sh = [Math]::Floor($h * $scale)
        $box = New-Object Windows.Graphics.Imaging.BitmapBounds
        $box.X = [uint32][Math]::Floor($sw * (1 - $part) / 2); $box.Y = [uint32][Math]::Floor($sh * (1 - $part) / 2)
        $box.Width = [uint32][Math]::Floor($sw * $part); $box.Height = [uint32][Math]::Floor($sh * $part)
        $tf = New-Object Windows.Graphics.Imaging.BitmapTransform
        $tf.ScaledWidth = [uint32]$sw; $tf.ScaledHeight = [uint32]$sh; $tf.Bounds = $box
        $tf.InterpolationMode = [Windows.Graphics.Imaging.BitmapInterpolationMode]::Cubic
        $bitmap = Wait-WinRt ($decoder.GetSoftwareBitmapAsync('Bgra8', 'Premultiplied', $tf, 'IgnoreExifOrientation', 'DoNotColorManage')) ([Windows.Graphics.Imaging.SoftwareBitmap])
        try { $result = Wait-WinRt ($script:Ocr.RecognizeAsync($bitmap)) ([Windows.Media.Ocr.OcrResult]) }
        finally { $bitmap.Dispose() }
        $text = $result.Text -replace '\s+', ' '
        if ($text -notmatch 'ended due to inactivity' -and $text -notmatch '80030007') { continue }
        if (-not $found) { $found = [pscustomobject]@{ X = -1; Y = -1 } }
        $button = $result.Lines | ForEach-Object { $_.Words } | Where-Object { $_.Text -ceq 'CLOSE' } | Select-Object -Last 1
        if ($button) {
            $b = $button.BoundingRect
            $found.X = [int](($box.X + $b.X + $b.Width / 2) / $scale)
            $found.Y = [int](($box.Y + $b.Y + $b.Height / 2) / $scale)
            break
        }
    }
    $found
}

# Captures one window (works even when it is behind others) and looks for the dialog.
function Test-Window([IntPtr]$Handle) {
    $r = New-Object Win+RECT
    if (-not [Win]::GetWindowRect($Handle, [ref]$r)) { return $null }
    $w = $r.Right - $r.Left; $h = $r.Bottom - $r.Top
    if ($w -le 0 -or $h -le 0) { return $null }
    $shot = New-Object System.Drawing.Bitmap $w, $h
    $g = [System.Drawing.Graphics]::FromImage($shot)
    $stream = New-Object System.IO.MemoryStream
    try {
        if ([Win]::GetForegroundWindow() -eq $Handle) {
            $g.CopyFromScreen($r.Left, $r.Top, 0, 0, $shot.Size)
        } else {
            $dc = $g.GetHdc()
            try { [void][Win]::PrintWindow($Handle, $dc, 2) } finally { $g.ReleaseHdc($dc) }
        }
        $shot.Save($stream, [System.Drawing.Imaging.ImageFormat]::Png)
        $stream.Position = 0
        $hit = Find-Dialog $stream
        if ($hit -and $hit.X -ge 0) {
            $hit.X = $r.Left + $hit.X
            $hit.Y = $r.Top + $hit.Y
            $hit | Add-Member Located $true
        } elseif ($hit) { $hit | Add-Member Located $false }
        $hit
    } finally { $g.Dispose(); $shot.Dispose(); $stream.Dispose() }
}

function Close-Dialog([IntPtr]$Handle, $Hit) {
    if ($Hit.Located -and [Win]::Focus($Handle)) {
        $old = New-Object Win+POINT
        [void][Win]::GetCursorPos([ref]$old)
        [void][Win]::SetCursorPos($Hit.X, $Hit.Y); Start-Sleep -Milliseconds 200
        [Win]::Click(); Start-Sleep -Milliseconds 200
        [void][Win]::SetCursorPos($old.X, $old.Y)
        Start-Sleep -Seconds 3
        if (-not [Win]::IsWindow($Handle) -or -not (Test-Window $Handle)) { Write-Log 'Dialog closed.'; return }
    }
    # The session is already over, so asking the window itself to close loses nothing.
    Write-Log 'Could not click CLOSE; closing the GeForce NOW window instead.'
    [void][Win]::PostMessage($Handle, 0x10, [IntPtr]::Zero, [IntPtr]::Zero)
    Start-Sleep -Seconds 5
}

if ($TestImage) {
    $file = [System.IO.File]::OpenRead((Resolve-Path $TestImage).Path)
    try { $hit = Find-Dialog $file } finally { $file.Dispose() }
    if ($hit) { "DETECTED - CLOSE button at $($hit.X),$($hit.Y)"; exit 0 }
    'Not detected'; exit 1
}

if (-not $Shortcut) {
    $places = [Environment]::GetFolderPath('Desktop'), (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\NVIDIA Corporation\Games')
    $Shortcut = Get-ChildItem $places -Filter 'F1*2021*GeForce NOW.lnk' -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName
}
if (-not $Shortcut -or -not (Test-Path -LiteralPath $Shortcut)) { throw 'Game shortcut not found. Pass one with -Shortcut "C:\path\to\game.lnk".' }

$created = $false
$mutex = New-Object System.Threading.Mutex $true, 'Local\GfnInactivityWatcher', ([ref]$created)
if (-not $created) { Write-Host 'The watcher is already running.'; exit 1 }

try {
    Write-Log "Watching every $IntervalSeconds s. Will relaunch: $(Split-Path $Shortcut -Leaf). Press Ctrl+C to stop."
    if ($IdleSeconds -gt 0) { Write-Log "Pauses while the mouse or keyboard is in use, until idle for $IdleSeconds s." }
    if (-not $ShowWindow) { [Win]::MinimizeConsole() }
    $count = 0
    $paused = $false
    while ($true) {
        try {
            if (Test-UserActive) {
                if (-not $paused) { Write-Log 'Paused: mouse or keyboard in use.'; $paused = $true }
                Start-Sleep -Seconds $IntervalSeconds
                continue
            }
            if ($paused) { Write-Log 'Resumed.'; $paused = $false }
            $ids = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
            if ($ids.Count) {
                foreach ($handle in [Win]::WindowsOf([int[]]$ids)) {
                    $hit = Test-Window $handle
                    if (-not $hit) { continue }
                    Write-Log 'Found "Session Ended Due to Inactivity".'
                    if ($DryRun) { Write-Log 'Dry run: nothing clicked or launched.'; break }
                    if (Test-UserActive) { Write-Log 'Input detected, leaving the dialog for now.'; break }
                    Close-Dialog $handle $hit
                    Start-Process -FilePath $Shortcut
                    $count++
                    Write-Log "Relaunched the game (#$count)."
                    if ($MaxRelaunches -gt 0 -and $count -ge $MaxRelaunches) { Write-Log "Reached the limit of $MaxRelaunches relaunches. Stopping."; return }
                    Start-Sleep -Seconds $CooldownSeconds
                    break
                }
            }
        } catch { Write-Log "Check failed, will retry: $($_.Exception.Message)" }
        Start-Sleep -Seconds $IntervalSeconds
    }
} finally { $mutex.ReleaseMutex(); $mutex.Dispose() }
