# ForeverPlan wheel test: sends mouse-wheel ticks at random 25-85 ms gaps for a fixed time, for supervised
# snipe tests only. Stops at once on Esc, when the time is up, or when WoW is not the active window.
# Usage: wheel_test.bat [seconds]   (default 180, max 900)
param([int]$Seconds = 180, [int]$MinMs = 25, [int]$MaxMs = 85, [int]$StartDelay = 5)

if ($Seconds -gt 900) { $Seconds = 900 }
if ($MinMs -lt 10) { $MinMs = 10 }
if ($MaxMs -le $MinMs) { $MaxMs = $MinMs + 1 }

Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class FPW {
  [DllImport("user32.dll")] public static extern void mouse_event(uint flags, int dx, int dy, int data, UIntPtr extra);
  [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vk);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
  [DllImport("winmm.dll")] public static extern uint timeBeginPeriod(uint ms);
  [DllImport("winmm.dll")] public static extern uint timeEndPeriod(uint ms);
}
"@

function Test-WowActive {
  $h = [FPW]::GetForegroundWindow()
  $procId = [uint32]0
  [void][FPW]::GetWindowThreadProcessId($h, [ref]$procId)
  try { return ((Get-Process -Id $procId -ErrorAction Stop).ProcessName -like 'Wow*') } catch { return $false }
}
function Test-Esc { return (([FPW]::GetAsyncKeyState(0x1B) -band 0x8000) -ne 0) }

$logFile = Join-Path $PSScriptRoot "wheel_test_log.txt"
Write-Host "ForeverPlan wheel test: $Seconds s, random $MinMs-$MaxMs ms between ticks."
Write-Host "Click into WoW, put the cursor over the game world (not over a window). Esc stops it."
for ($i = $StartDelay; $i -gt 0; $i--) {
  Write-Host "starting in $i..."
  Start-Sleep -Seconds 1
  if (Test-Esc) { Write-Host "cancelled"; exit }
}
if (-not (Test-WowActive)) { Write-Host "WoW is not the active window: not starting."; exit }
$wowWin = [FPW]::GetForegroundWindow()   # cheap per-tick check: the active window must stay this one

[void][FPW]::timeBeginPeriod(1)
$rng = New-Object System.Random
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$start = Get-Date
$ticks = 0
$gaps = New-Object System.Collections.Generic.List[double]
$lastMs = 0.0
$why = "time up"
$next = 0.0
try {
  while ($sw.Elapsed.TotalSeconds -lt $Seconds) {
    if (Test-Esc) { $why = "Esc"; break }
    if ([FPW]::GetForegroundWindow() -ne $wowWin) { $why = "WoW not active"; break }
    $now = $sw.Elapsed.TotalMilliseconds
    if ($now -ge $next) {
      [FPW]::mouse_event(0x0800, 0, 0, -120, [UIntPtr]::Zero)   # one wheel notch down
      if ($ticks -gt 0) { $gaps.Add($now - $lastMs) }
      $lastMs = $now
      $ticks++
      $next = $now + $rng.Next($MinMs, $MaxMs + 1)
    } else {
      Start-Sleep -Milliseconds 1
    }
  }
} finally {
  [void][FPW]::timeEndPeriod(1)
}
$end = Get-Date
$secs = [math]::Round($sw.Elapsed.TotalSeconds, 1)
$sorted = $gaps | Sort-Object
$p = { param($q) if ($sorted.Count -gt 0) { [math]::Round($sorted[[int][math]::Floor(($sorted.Count - 1) * $q)], 1) } else { 0 } }
$line = "{0} -> {1}  stopped: {2}  ticks {3} in {4} s  gap p10/p50/p90 {5}/{6}/{7} ms" -f `
  $start.ToString("yyyy-MM-dd HH:mm:ss"), $end.ToString("HH:mm:ss"), $why, $ticks, $secs, (& $p 0.1), (& $p 0.5), (& $p 0.9)
Write-Host $line
Add-Content -Path $logFile -Value $line
