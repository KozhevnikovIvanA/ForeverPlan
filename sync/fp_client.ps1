# ForeverPlan sync helper for the Windows PC (Windows PowerShell 5.1). The Mac version is fp_client.py.
#   fp_client.ps1 -Setup -Server http://MINI.local:8765 -Pair CODE [-Adopt]   connect, back up the addon, start at logon
#   fp_client.ps1 -Once | -Status | -Uninstall
#   fp_client.ps1                      watch for ~5 minutes, then exit (Task Scheduler starts the next run)
# After every /reload or logout it sends ForeverPlan's saved data to the Mac mini, and it keeps SyncData.lua (what the
# other machine recorded) and Market.lua fresh in the addon folder; the game reads them at the next /reload or login.
# Addon code is replaced only while WoW is closed, and never over a file that was changed by hand on this machine.
# It also uploads the auction snapshots this PC collected (ForeverPlanData\api\raw) until the Mac mini has them all.
param(
  [switch]$Setup, [switch]$Once, [switch]$Status, [switch]$Uninstall, [switch]$Adopt,
  [string]$Server = "", [string]$Pair = "", [string]$Name = "pc",
  [string]$Game = "C:\Program Files (x86)\World of Warcraft\_forever_",
  [string]$DataDir = "",
  [int]$WatchSeconds = 285
)
$ErrorActionPreference = "Stop"
if (-not $DataDir) { $DataDir = Join-Path $env:LOCALAPPDATA "ForeverPlanSync" }
$ConfFile = Join-Path $DataDir "client.json"
$StateFile = Join-Path $DataDir "state.json"
$LogFile = Join-Path $DataDir "client.log"
$TaskName = "ForeverPlan sync"
$Utf8 = New-Object Text.UTF8Encoding($false)
Add-Type -AssemblyName System.Net.Http

function Log([string]$msg) {
  $line = "{0} {1}" -f (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"), $msg
  Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
  Write-Host $line
}
function Read-Json([string]$path) {
  if (Test-Path -LiteralPath $path) { return ([IO.File]::ReadAllText($path, $Utf8) | ConvertFrom-Json) }
  return $null
}
function Write-Bytes([string]$path, [byte[]]$bytes) {
  $tmp = $path + ".fptmp"
  [IO.File]::WriteAllBytes($tmp, $bytes)
  Move-Item -Force -LiteralPath $tmp -Destination $path
}
function Write-Json($obj, [string]$path) { Write-Bytes $path ($Utf8.GetBytes(($obj | ConvertTo-Json -Depth 6))) }
function Get-Sha([byte[]]$bytes) {
  $h = [Security.Cryptography.SHA256]::Create()
  try { return ([BitConverter]::ToString($h.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant() } finally { $h.Dispose() }
}
function Get-FileSha([string]$path) {
  if (-not (Test-Path -LiteralPath $path)) { return $null }
  return Get-Sha ([IO.File]::ReadAllBytes($path))
}
function To-Table($o) {
  $t = @{}
  if ($o) { foreach ($p in $o.PSObject.Properties) { $t[$p.Name] = $p.Value } }
  return $t
}
function Save-State { Write-Json $script:S $StateFile }

# one request; returns the body as bytes. Throws with a readable message.
function Invoke-Mini([string]$path, [byte[]]$body = $null, [hashtable]$q = @{}) {
  $q["client"] = $script:C.name
  $qs = (@($q.Keys) | ForEach-Object { "{0}={1}" -f $_, [uri]::EscapeDataString("$($q[$_])") }) -join "&"
  $m = [System.Net.Http.HttpMethod]::Get
  if ($null -ne $body) { $m = [System.Net.Http.HttpMethod]::Post }
  $req = New-Object System.Net.Http.HttpRequestMessage($m, ("{0}{1}?{2}" -f $script:C.server.TrimEnd('/'), $path, $qs))
  $req.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue("Bearer", $script:C.token)
  if ($null -ne $body) { $req.Content = New-Object System.Net.Http.ByteArrayContent(, $body) }
  try { $resp = $script:Http.SendAsync($req).GetAwaiter().GetResult() }
  catch { throw ("cannot reach {0}: {1}" -f $script:C.server, $_.Exception.GetBaseException().Message) }
  $data = $resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
  if (-not $resp.IsSuccessStatusCode) { throw ("{0}: HTTP {1} {2}" -f $path, [int]$resp.StatusCode, $Utf8.GetString($data)) }
  $want = $null
  if ($resp.Headers.Contains("X-Sha256")) { $want = @($resp.Headers.GetValues("X-Sha256"))[0] }
  if ($want -and (Get-Sha $data) -ne $want) { throw "download was cut off" }
  return , $data
}
function Get-Text([byte[]]$b) { return $Utf8.GetString($b) }

function Compress([byte[]]$bytes) {
  $ms = New-Object IO.MemoryStream
  $gz = New-Object IO.Compression.GZipStream($ms, [IO.Compression.CompressionMode]::Compress)
  try { $gz.Write($bytes, 0, $bytes.Length) } finally { $gz.Dispose() }
  return , $ms.ToArray()
}

function Send-Saved {
  $acc = Join-Path $script:C.game "WTF\Account"
  if (-not (Test-Path -LiteralPath $acc)) { return }
  $f = Get-ChildItem -LiteralPath $acc -Directory | ForEach-Object { Join-Path $_.FullName "SavedVariables\ForeverPlan.lua" } |
       Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { Get-Item -LiteralPath $_ } |
       Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
  if (-not $f) { return }
  $stamp = "{0}|{1}" -f $f.LastWriteTimeUtc.Ticks, $f.Length
  if ($script:S["pushed"] -eq $stamp) { return }
  if (([DateTime]::UtcNow - $f.LastWriteTimeUtc).TotalSeconds -lt 3) { return }       # the game may still be writing it
  $bytes = [IO.File]::ReadAllBytes($f.FullName)
  $f.Refresh()
  if (("{0}|{1}" -f $f.LastWriteTimeUtc.Ticks, $bytes.Length) -ne $stamp) { return }
  $tz = [int][TimeZoneInfo]::Local.GetUtcOffset([DateTime]::UtcNow).TotalSeconds
  $r = (Get-Text (Invoke-Mini "/v1/push" (Compress $bytes) @{ tz = $tz })) | ConvertFrom-Json
  $script:S["pushed"] = $stamp
  Save-State
  Log ("sent saved data ({0} KB), {1} new records" -f [int]($bytes.Length / 1KB), $r.added)
}

function Test-Wow {
  foreach ($p in @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -like "Wow*" -or $_.ProcessName -like "World of Warcraft*" })) {
    if ($p.ProcessName -notmatch 'Launcher') { return $true }
  }
  return $false
}

function Receive-Files([switch]$Replace) {
  $addon = Join-Path $script:C.game "Interface\AddOns\ForeverPlan"
  $man = (Get-Text (Invoke-Mini "/v1/manifest")) | ConvertFrom-Json
  $data = To-Table $man.data
  foreach ($n in @($data.Keys)) {
    $f = Join-Path $addon $n
    if ((Get-FileSha $f) -ne $data[$n]) { Write-Bytes $f (Invoke-Mini "/v1/file" $null @{ name = $n }); Log "updated $n" }
  }
  $gear = Join-Path $addon "GatherGear.lua"                      # the .toc lists it, but only the gear lookup writes it
  if (-not (Test-Path -LiteralPath $gear)) { [IO.File]::WriteAllText($gear, "-- No gear lookups on this machine yet.`n") }
  $code = To-Table $man.addon
  $mine = $script:S["addon"]
  $todo = @(); $held = @()
  foreach ($n in @($code.Keys | Sort-Object)) {
    $have = Get-FileSha (Join-Path $addon $n)
    if ($have -eq $code[$n]) { $mine[$n] = $have; continue }
    if ($Replace) { $mine[$n] = $have }                          # also when the update has to wait for WoW to close
    $todo += $n
    if ($have -and $mine[$n] -ne $have) { $held += $n }
  }
  $heldText = $held -join ", "
  if ($heldText -ne "$($script:S['held'])") {
    $script:S["held"] = $heldText
    if ($heldText) { Log "changed by hand on this machine, so the addon is not updated: $heldText" }
  }
  if ($todo.Count -and -not $held.Count) {                       # all files or none: they belong together
    if (Test-Wow) {
      if (-not $script:S["waiting"]) { Log "addon update waits until WoW is closed" }
      $script:S["waiting"] = $true
    } else {
      $files = @{}
      foreach ($n in $todo) { $files[$n] = Invoke-Mini "/v1/file" $null @{ name = $n } }
      foreach ($n in @($todo | Sort-Object { $_ -like "*.toc" })) { Write-Bytes (Join-Path $addon $n) $files[$n]; $mine[$n] = $code[$n] }
      $script:S["waiting"] = $false
      Log ("addon updated: " + ($todo -join ", "))
    }
  }
  Save-State
}

# the auction snapshots this PC collected: up to $Max files a pass, newest folder last, until none is missing
function Send-Archive([int]$Max = 40) {
  $raw = Join-Path $script:C.game "ForeverPlanData\api\raw"
  if (-not (Test-Path -LiteralPath $raw)) { return 0 }
  $have = @{}
  foreach ($n in ((Get-Text (Invoke-Mini "/v1/raw")) -split "`n")) { if ($n) { $have[$n] = $true } }
  $miss = @(Get-ChildItem -LiteralPath $raw -Recurse -File -Filter *.json.gz | Where-Object { -not $have.ContainsKey($_.Name) -and -not $script:Bad.ContainsKey($_.Name) } | Sort-Object { $_.Directory.Name }, Name)
  foreach ($f in @($miss | Select-Object -First $Max)) {
    try { [void](Invoke-Mini "/v1/raw" ([IO.File]::ReadAllBytes($f.FullName)) @{ name = $f.Name }) }
    catch { if ("$_" -match 'HTTP 400') { $script:Bad[$f.Name] = $true; Log "skipped a damaged snapshot: $($f.Name)" } else { throw } }
  }
  $left = [Math]::Max(0, $miss.Count - $Max)
  if ($miss.Count) { Log ("sent {0} old auction snapshots, {1} left" -f [Math]::Min($Max, $miss.Count), $left) }
  return $left
}

function Connect {
  $script:C = Read-Json $ConfFile
  if (-not $script:C) { throw "not set up yet: run with -Setup first" }
  $script:S = To-Table (Read-Json $StateFile)
  $script:S["addon"] = To-Table $script:S["addon"]
  $script:Bad = @{}
  $script:Http = New-Object System.Net.Http.HttpClient
  $script:Http.Timeout = [TimeSpan]::FromSeconds(60)
}

if ($Uninstall) {
  Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
  Write-Host "sync stopped"; exit 0
}
if (-not (Test-Path -LiteralPath $DataDir)) { [void](New-Item -ItemType Directory -Path $DataDir) }

if ($Setup) {
  if (-not $Server -or -not $Pair) { throw "-Setup needs -Server and -Pair (printed by the Mac mini setup)" }
  if (-not (Test-Path -LiteralPath (Join-Path $Game "Interface"))) { throw "WoW Forever not found in $Game" }
  $wc = New-Object System.Net.Http.HttpClient
  $r = $wc.PostAsync($Server.TrimEnd('/') + "/v1/pair", (New-Object System.Net.Http.StringContent($Pair))).GetAwaiter().GetResult()
  if (-not $r.IsSuccessStatusCode) { throw ("the Mac mini refused the code (HTTP {0}): wrong, used or expired" -f [int]$r.StatusCode) }
  $tok = ($r.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json).token
  Write-Json @{ server = $Server; token = $tok; name = $Name; game = $Game } $ConfFile
  Connect
  [void](Invoke-Mini "/v1/manifest")                              # stops here if the address or token is wrong
  $addon = Join-Path $Game "Interface\AddOns\ForeverPlan"
  if (Test-Path -LiteralPath $addon) {
    $b = Join-Path $Game ("ForeverPlan-backup-" + (Get-Date).ToString("yyyyMMdd-HHmmss"))
    Copy-Item -LiteralPath $addon -Destination $b -Recurse
    Write-Host "current addon copied to $b"
  } else { [void](New-Item -ItemType Directory -Path $addon) }
  Send-Saved
  Receive-Files -Replace:$Adopt
  $prog = Join-Path $DataDir "fp_client.ps1"                      # the task runs a copy, so moving the checkout can't break it
  if ($PSCommandPath -ne $prog) { Copy-Item -Force -LiteralPath $PSCommandPath -Destination $prog }
  $vbs = Join-Path $DataDir "fp_client.vbs"
  [IO.File]::WriteAllText($vbs, ('CreateObject("WScript.Shell").Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -File ""{0}""", 0, True' -f $prog), [Text.Encoding]::Unicode)
  $action = New-ScheduledTaskAction -Execute "wscript.exe" -Argument ('"{0}"' -f $vbs)
  $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
  $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 2)
  Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $set -Description "Syncs ForeverPlan with the Mac mini" -Force | Out-Null
  Write-Host "Sync is running. Log: $LogFile"
  if ($script:S["held"]) { Write-Host "These addon files differ from GitHub and were kept: $($script:S['held'])`nRun setup again with -Adopt to replace them (a backup is made first)." }
  if ($script:S["waiting"]) { Write-Host "The addon itself is updated once WoW is closed." }
  exit 0
}

Connect
if ($Status) {
  Write-Host (Get-Text (Invoke-Mini "/v1/status"))
  Write-Host ("kept local files: {0}   update waiting for WoW to close: {1}" -f $script:S["held"], [bool]$script:S["waiting"])
  exit 0
}
$end = (Get-Date).AddSeconds($WatchSeconds)
$left = 1; $n = 0
do {
  try {
    Send-Saved
    if ($n % 4 -eq 0) { Receive-Files }
    if ($left -gt 0) { $left = Send-Archive }
  } catch {
    if ("$_" -ne "$($script:S['err'])") { Log "cannot sync now: $_"; $script:S["err"] = "$_"; Save-State }
    if ($Once) { exit 1 }
    exit 0                                                        # the mini is off: the next run tries again
  }
  if ($script:S["err"]) { $script:S["err"] = ""; Save-State; Log "connected again" }
  $n++
  if (-not $Once) { Start-Sleep -Seconds 15 }
} while (-not $Once -and (Get-Date) -lt $end)
