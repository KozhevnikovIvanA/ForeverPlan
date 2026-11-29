# ForeverPlan AH poller: pulls WoW Forever auction snapshots from the Battle.net API.
# Polls our Alliance house and, since Nov 26, the neutral (Booty Bay) house of the same realm group.
# Windows PowerShell 5.1 compatible. Run modes:
#   fp_poll.ps1 -Discover   list rulesets + auction houses, save one snapshot of each house (to find ours)
#   fp_poll.ps1             normal poll: download our house only when Blizzard published a new snapshot
# Files live next to this script (ForeverPlanData\api). The client key is read from client_key.txt here,
# or from Downloads\ah_client_key.txt. The secret is never printed or logged.
param(
  [switch]$Discover,
  [string]$Region = "eu",
  [string]$ApiBase = "",
  [string]$TokenUrl = "https://oauth.battle.net/token",
  [string]$KeyFile = ""
)

$ErrorActionPreference = "Stop"
$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ApiBase) { $ApiBase = "https://$Region.api.blizzard.com" }
$Namespace = "dynamic-forever-$Region"
$LogFile = Join-Path $Here "poll.log"
$StateFile = Join-Path $Here "state.json"
$ConfigFile = Join-Path $Here "config.json"
$TokenFile = Join-Path $Here "token.json"
$LockFile = Join-Path $Here "poll.lock"
$RawDir = Join-Path $Here "raw"

function Log([string]$msg) {
  $line = "{0} {1}" -f (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"), $msg
  Add-Content -Path $LogFile -Value $line -Encoding UTF8
  Write-Host $line
}

function Read-Json([string]$path) {
  if (Test-Path $path) { return (Get-Content -Raw -Path $path -Encoding UTF8 | ConvertFrom-Json) }
  return $null
}

function Write-Json($obj, [string]$path) {
  ($obj | ConvertTo-Json -Depth 8) | Set-Content -Path $path -Encoding UTF8
}

# ---------------------------------------------------------------- credentials (never printed)
function Get-ClientKey {
  $cands = @()
  if ($KeyFile) { $cands += $KeyFile }
  $cands += (Join-Path $Here "client_key.txt")
  $dl = Join-Path $env:USERPROFILE "Downloads"
  $cands += (Join-Path $dl "ah_client_key.txt")
  $cands += (Join-Path $dl "ah_client_key.txt.txt")     # Windows hides the extension, Notepad adds .txt
  $cands += (Join-Path $dl "ah_client_key")
  $path = $null
  foreach ($c in $cands) { if ($c -and (Test-Path -LiteralPath $c)) { $path = $c; break } }
  if (-not $path) { throw "client key file not found (looked for client_key.txt here and Downloads\ah_client_key.txt)" }
  $size = (Get-Item -LiteralPath $path).Length
  # ReadAllText detects UTF-8 / UTF-16 (Notepad "Unicode") from the byte-order mark
  $text = [IO.File]::ReadAllText($path)
  if (-not $text -or -not $text.Trim()) { throw ("key file {0} is empty ({1} bytes). Paste the client ID and secret into it, save (Ctrl+S), run again." -f $path, $size) }
  $text = $text -replace "`0", ""
  $id = $null; $secret = $null
  # labelled form: "client id: xxx" / "secret = yyy" (any separator)
  $m = [regex]::Match($text, '(?im)(?:client[\s_\-]*)?id\W+([A-Za-z0-9]{16,})')
  if ($m.Success) { $id = $m.Groups[1].Value }
  $m = [regex]::Match($text, '(?im)secret\W+([A-Za-z0-9]{16,})')
  if ($m.Success) { $secret = $m.Groups[1].Value }
  if (-not $id -or -not $secret) {
    # unlabelled: first two long alphanumeric tokens = id, secret
    $toks = @([regex]::Matches($text, '[A-Za-z0-9]{24,}') | ForEach-Object { $_.Value })
    if ($toks.Count -ge 2) { $id = $toks[0]; $secret = $toks[1] }
  }
  if (-not $id -or -not $secret) {
    $n = @([regex]::Matches($text, '[A-Za-z0-9]{24,}')).Count
    throw ("found {0} key-like value(s) in {1} ({2} bytes); need 2. Put the Client ID on line 1 and the Client Secret on line 2, save, run again." -f $n, $path, $size)
  }
  return @{ id = $id; secret = $secret; file = $path }
}

# ---------------------------------------------------------------- HTTP
Add-Type -AssemblyName System.Net.Http
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$handler = New-Object System.Net.Http.HttpClientHandler
$handler.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
$http = New-Object System.Net.Http.HttpClient($handler)
$http.Timeout = [TimeSpan]::FromSeconds(120)

function Get-Token([switch]$Force) {
  $t = Read-Json $TokenFile
  if (-not $Force -and $t -and $t.expires -gt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 300) { return $t.access_token }
  $key = Get-ClientKey
  $pair = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($key.id + ":" + $key.secret))
  $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, $TokenUrl)
  $req.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue("Basic", $pair)
  $form = New-Object 'System.Collections.Generic.Dictionary[string,string]'
  $form.Add("grant_type", "client_credentials")
  $req.Content = New-Object System.Net.Http.FormUrlEncodedContent($form)
  try { $resp = $http.SendAsync($req).Result } catch { throw ("cannot reach {0}: {1}" -f $TokenUrl, $_.Exception.InnerException.Message) }
  $body = $resp.Content.ReadAsStringAsync().Result
  if (-not $resp.IsSuccessStatusCode) { throw ("token request failed: HTTP {0} {1}" -f [int]$resp.StatusCode, $body.Substring(0, [Math]::Min(200, $body.Length))) }
  $j = $body | ConvertFrom-Json
  $exp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + [int]$j.expires_in
  Write-Json @{ access_token = $j.access_token; expires = $exp } $TokenFile
  Log ("token ok (valid {0} h)" -f [Math]::Round([int]$j.expires_in / 3600, 1))
  return $j.access_token
}

# GET with optional If-Modified-Since. Returns @{ status; bytes; lastModified (UTC string or $null) }
function Invoke-Get([string]$path, [string]$ifModifiedSince) {
  $sep = "?"; if ($path.Contains("?")) { $sep = "&" }
  $url = "$ApiBase$path$($sep)namespace=$Namespace&locale=en_GB"
  for ($attempt = 1; $attempt -le 2; $attempt++) {
    $token = Get-Token -Force:($attempt -eq 2)
    $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $url)
    $req.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue("Bearer", $token)
    if ($ifModifiedSince) { $req.Headers.IfModifiedSince = [DateTimeOffset]::Parse($ifModifiedSince) }
    try { $resp = $http.SendAsync($req).Result } catch { throw ("cannot reach {0}: {1}" -f $ApiBase, $_.Exception.InnerException.Message) }
    $code = [int]$resp.StatusCode
    if ($code -eq 401 -and $attempt -eq 1) { continue }
    $lm = $null
    if ($resp.Content) {
      $lmv = $resp.Content.Headers.LastModified
      if ($lmv) { $lm = ([DateTimeOffset]$lmv).UtcDateTime.ToString("r") }
    }
    $bytes = $null
    if ($code -eq 200) { $bytes = $resp.Content.ReadAsByteArrayAsync().Result }
    elseif ($code -ne 304) {
      $b = $resp.Content.ReadAsStringAsync().Result
      Log ("GET {0} -> HTTP {1} {2}" -f $path, $code, $b.Substring(0, [Math]::Min(150, $b.Length)))
    }
    return @{ status = $code; bytes = $bytes; lastModified = $lm }
  }
}

function Save-Gz([byte[]]$bytes, [string]$path) {
  $dir = Split-Path -Parent $path
  if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
  $fs = [IO.File]::Create($path)
  try {
    $gz = New-Object IO.Compression.GZipStream($fs, [IO.Compression.CompressionMode]::Compress)
    try { $gz.Write($bytes, 0, $bytes.Length) } finally { $gz.Dispose() }
  } finally { $fs.Dispose() }
}

function Count-Auctions([byte[]]$bytes) {
  $s = [Text.Encoding]::UTF8.GetString($bytes)
  return ([regex]::Matches($s, '"id"\s*:\s*\d+,\s*"item"')).Count
}

# ---------------------------------------------------------------- discover
function Run-Discover {
  $idx = Invoke-Get "/data/wow/ruleset/index" $null
  if ($idx.status -ne 200) { throw "ruleset index failed: HTTP $($idx.status)" }
  $ddir = Join-Path $Here "discover"
  if (-not (Test-Path $ddir)) { New-Item -ItemType Directory -Path $ddir | Out-Null }
  [IO.File]::WriteAllBytes((Join-Path $ddir "ruleset_index.json"), $idx.bytes)
  $rs = [Text.Encoding]::UTF8.GetString($idx.bytes) | ConvertFrom-Json
  $ids = @()
  foreach ($r in $rs.rulesets) { $ids += $r.id }
  if ($ids.Count -eq 0) { $ids = @(1, 2, 3, 15) }
  Log ("rulesets: {0}" -f ($ids -join ", "))
  # houses are identical across rulesets (reported), so one ruleset is enough; prefer 2 (Normal)
  $use = $ids[0]; if ($ids -contains 2) { $use = 2 }
  $hi = Invoke-Get "/data/wow/ruleset/$use/auctions/" $null
  if ($hi.status -ne 200) { throw "auction house index failed: HTTP $($hi.status)" }
  [IO.File]::WriteAllBytes((Join-Path $ddir "houses_ruleset$use.json"), $hi.bytes)
  $houses = ([Text.Encoding]::UTF8.GetString($hi.bytes) | ConvertFrom-Json).auctions
  foreach ($h in $houses) {
    $name = "$($h.name)"
    if ($name -notmatch "Alliance") { Log ("house {0} '{1}' (skipped: not Alliance)" -f $h.id, $name); continue }
    $a = Invoke-Get "/data/wow/ruleset/$use/auctions/$($h.id)" $null
    $c = Invoke-Get "/data/wow/ruleset/$use/auctions/$($h.id)/commodities" $null
    $na = 0; $nc = 0
    if ($a.status -eq 200) { Save-Gz $a.bytes (Join-Path $ddir "house_$($h.id).json.gz"); $na = Count-Auctions $a.bytes }
    if ($c.status -eq 200) { Save-Gz $c.bytes (Join-Path $ddir "house_$($h.id)_commodities.json.gz"); $nc = Count-Auctions $c.bytes }
    Log ("house {0} '{1}': items HTTP {2} ({3} auctions), commodities HTTP {4} ({5}), published {6}" -f $h.id, $name, $a.status, $na, $c.status, $nc, $a.lastModified)
  }
  Log "discover done. Tell Claude: discover finished."
}

# ---------------------------------------------------------------- neutral house
# Which Blackwater (neutral) house belongs to our realm group: neutral.json {"house": N} wins; otherwise it is
# worked out from the saved house index: our Alliance house's position among the Alliance houses = the same
# position among the Blackwater houses (110/111/112/119/123 pair with 116/117/118/121/125).
function Get-NeutralHouse($cfg) {
  $nf = Join-Path $Here "neutral.json"
  $n = Read-Json $nf
  if ($n -and $n.house) { return [int]$n.house }
  if ($n -and $n.off) { return $null }
  $idxFile = Join-Path (Join-Path $Here "discover") ("houses_ruleset{0}.json" -f $cfg.ruleset)
  if (-not (Test-Path $idxFile)) { $idxFile = Join-Path (Join-Path $Here "discover") "houses_ruleset2.json" }
  if (-not (Test-Path $idxFile)) { return $null }
  $houses = (Get-Content -Raw -Path $idxFile -Encoding UTF8 | ConvertFrom-Json).auctions
  $ally = @($houses | Where-Object { "$($_.name)" -match "Alliance" } | ForEach-Object { [int]$_.id } | Sort-Object)
  $neut = @($houses | Where-Object { "$($_.name)" -match "Blackwater" } | ForEach-Object { [int]$_.id } | Sort-Object)
  $pos = [array]::IndexOf($ally, [int]$cfg.house)
  if ($pos -lt 0 -or $pos -ge $neut.Count) { return $null }
  $id = $neut[$pos]
  Write-Json @{ house = $id; note = "worked out from house index; edit to change, or set {""off"": true} to stop" } $nf
  Log ("neutral house: using {0} (paired with our house {1})" -f $id, $cfg.house)
  return $id
}

# ---------------------------------------------------------------- poll
function Run-Poll {
  $cfg = Read-Json $ConfigFile
  if (-not $cfg) { Log "no config.json yet (house not chosen). Run with -Discover first."; return }
  $state = Read-Json $StateFile
  if (-not $state) { $state = New-Object PSObject }
  $targets = @(
    @{ key = "items"; path = "/data/wow/ruleset/$($cfg.ruleset)/auctions/$($cfg.house)" },
    @{ key = "commodities"; path = "/data/wow/ruleset/$($cfg.ruleset)/auctions/$($cfg.house)/commodities" }
  )
  # neutral (Booty Bay / Gadgetzan / Everlook) auction house of the same realm group, shared with the Horde
  $nh = Get-NeutralHouse $cfg
  if ($nh) {
    $targets += @{ key = "neutral_items"; path = "/data/wow/ruleset/$($cfg.ruleset)/auctions/$nh" }
    $targets += @{ key = "neutral_commodities"; path = "/data/wow/ruleset/$($cfg.ruleset)/auctions/$nh/commodities" }
  }
  foreach ($t in $targets) {
    $prev = $null
    if ($state.PSObject.Properties[$t.key]) { $prev = $state.($t.key) }
    $r = Invoke-Get $t.path $prev
    if ($r.status -eq 304) { continue }                       # nothing new: quiet
    if ($r.status -ne 200) { continue }                       # already logged
    if ($prev -and $r.lastModified -eq $prev) { continue }    # server ignored If-Modified-Since: same snapshot
    $stamp = if ($r.lastModified) { ([DateTimeOffset]::Parse($r.lastModified)).UtcDateTime.ToString("yyyyMMdd-HHmmss") } else { (Get-Date).ToUniversalTime().ToString("yyyyMMdd-HHmmss") + "-nolm" }
    $day = $stamp.Substring(0, 8)
    $file = Join-Path (Join-Path $RawDir $day) ("{0}_{1}.json.gz" -f $t.key, $stamp)
    Save-Gz $r.bytes $file
    $state | Add-Member -NotePropertyName $t.key -NotePropertyValue $r.lastModified -Force
    Log ("new {0} snapshot published {1} UTC: {2} auctions, {3} MB raw" -f $t.key, $stamp, (Count-Auctions $r.bytes), [Math]::Round($r.bytes.Length / 1MB, 1))
  }
  Write-Json $state $StateFile
  # retention: raw snapshots older than 60 days
  if (Test-Path $RawDir) {
    $cut = (Get-Date).ToUniversalTime().AddDays(-60).ToString("yyyyMMdd")
    Get-ChildItem -Path $RawDir -Directory | Where-Object { $_.Name -lt $cut } | ForEach-Object {
      Remove-Item -Recurse -Force $_.FullName; Log ("removed old raw folder {0}" -f $_.Name)
    }
  }
}

# ---------------------------------------------------------------- main (one run at a time)
if (Test-Path $LockFile) {
  $age = ((Get-Date) - (Get-Item $LockFile).LastWriteTime).TotalMinutes
  if ($age -lt 15) { exit 0 }
}
Set-Content -Path $LockFile -Value $PID
try {
  if ($Discover) { Run-Discover } else { Run-Poll }
} catch {
  Log ("ERROR: " + $_.Exception.Message + " (line " + $_.InvocationInfo.ScriptLineNumber + ")")
} finally {
  Remove-Item -Force $LockFile -ErrorAction SilentlyContinue
}
