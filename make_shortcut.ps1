# (Re)creates the "GPU Monitor" shortcut next to this script: hidden PowerShell running
# gpumon.ps1, with gpumon.ico and the monitor's taskbar ID, so a pinned copy and the open
# window share one taskbar button. Run again if this folder moves (the shortcut holds paths).
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\taskbar.ps1"
$lnk = Join-Path $PSScriptRoot 'GPU Monitor.lnk'
$s = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk)
$s.TargetPath = "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe"
$s.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSScriptRoot\gpumon.ps1`""
$s.WorkingDirectory = $PSScriptRoot
$s.IconLocation = "$PSScriptRoot\gpumon.ico,0"
$s.WindowStyle = 7  # minimized: no console flash
$s.Description = 'GPU use and the programs on each card'
$s.Save()
[GpuMon.Taskbar]::SetShortcut($lnk, $GpuMonAppId)
"created $lnk"
