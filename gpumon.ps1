# Opens the GPU monitor window. Starts the WSL server first unless it is already running.
# The server stops by itself a few seconds after the window closes (the page says goodbye),
# so there is nothing to stop here. The "GPU Monitor" shortcut runs this hidden and
# carries the icon; it holds absolute paths, so run make_shortcut.ps1 again if this folder moves.
param([int]$Port = 28950)  # another port runs a second, separate monitor (for testing)
$ErrorActionPreference = 'Stop'
$port = $Port
$url = "http://127.0.0.1:$port/"

function Test-Monitor {
    try {
        (Invoke-WebRequest -Uri "${url}api/ping" -UseBasicParsing -TimeoutSec 1).Content -eq 'gpumon'
    } catch { $false }
}

if (-not (Test-Monitor)) {
    # C:\tools\gpumon -> /mnt/c/tools/gpumon
    $dir = $PSScriptRoot -replace '\\', '/'
    $wslDir = '/mnt/' + $dir.Substring(0, 1).ToLower() + $dir.Substring(2)
    Start-Process -FilePath 'wsl.exe' -WindowStyle Hidden `
        -ArgumentList @('-e', 'python3', "`"$wslDir/gpumon.py`"", '--port', "$port")
    $deadline = (Get-Date).AddSeconds(30)
    while (-not (Test-Monitor)) {
        if ((Get-Date) -gt $deadline) {
            Add-Type -AssemblyName PresentationFramework
            [System.Windows.MessageBox]::Show("The GPU monitor did not start within 30 s.`nRun it in WSL to see the error:`n  python3 $wslDir/gpumon.py", 'GPU Monitor') | Out-Null
            exit 1
        }
        Start-Sleep -Milliseconds 300
    }
}

# Reopen where the window last was: the page reports its bounds and the server keeps them.
# The window is placed from here, once it exists: Edge ignores --window-size/--window-position
# when it is already running, and a page cannot move its own window to another screen. The
# position is dropped if no connected screen shows a usable part of the window (monitor
# unplugged); the size is kept.
$place = @{ Move = $false; X = 0; Y = 0; W = 1100; H = 950 }  # first run
$b = Invoke-RestMethod -Uri "${url}api/window" -TimeoutSec 5
if ($b.w) {
    Add-Type -AssemblyName System.Windows.Forms
    $rect = New-Object System.Drawing.Rectangle($b.x, $b.y, $b.w, $b.h)
    $onScreen = [System.Windows.Forms.Screen]::AllScreens | Where-Object {
        $i = [System.Drawing.Rectangle]::Intersect($_.WorkingArea, $rect); $i.Width -ge 100 -and $i.Height -ge 100 }
    $place = @{ Move = [bool]$onScreen; X = $b.x; Y = $b.y; W = $b.w; H = $b.h }
}

# --app opens a plain window without tabs or an address bar.
. "$PSScriptRoot\taskbar.ps1"
$title = 'GPU Monitor'  # the page's <title>
$before = [GpuMon.Taskbar]::Windows($title)
Start-Process -FilePath 'msedge' -ArgumentList @("--app=${url}?app")  # ?app: the window that saves its bounds

# Place the new window and give it the monitor's taskbar ID and icon (see taskbar.ps1). It
# carries the title once the page has loaded.
$deadline = (Get-Date).AddSeconds(20)
while ((Get-Date) -lt $deadline) {
    $new = [GpuMon.Taskbar]::Windows($title) | Where-Object { $before -notcontains $_ }
    if ($new) {
        $relaunch = "`"$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe`" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`""
        foreach ($h in $new) {
            [GpuMon.Taskbar]::Place($h, $place.Move, $place.X, $place.Y, $place.W, $place.H)
            [GpuMon.Taskbar]::SetWindow($h, $GpuMonAppId, "$PSScriptRoot\gpumon.ico,0", $title, $relaunch)
        }
        break
    }
    Start-Sleep -Milliseconds 250
}
