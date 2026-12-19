# ForeverPlan gear lookup for the Group (Gather) panel.
# Reads the names the addon asks about (ForeverPlanDB.gather.gearReq, written on /reload or logout), looks each
# character's equipped gear up in the Battle.net profile API (namespace profile-forever-eu) and writes the stats to
# Interface\AddOns\ForeverPlan\GatherGear.lua, which the addon reads on the next /reload.
# Windows PowerShell 5.1 compatible. Run modes:
#   fp_gear.ps1                  watch: check the SavedVariables every 3 s for ~285 s, then exit (Task Scheduler restarts it)
#   fp_gear.ps1 -Once            one pass and exit
#   fp_gear.ps1 -Test Evan-Tanner   look one character up, save the raw answer to gear_raw\, print what was parsed
# Extra names can also be put in gear_names.txt next to this script (one "Name Surname" per line; "!Name Surname" =
# look up again now and save the raw answer in gear_raw\ for per-item stats); the watcher looks
# them up within a few seconds of the file changing. Item levels of every item seen are looked up once in the static
# item API and kept in item_levels.json (id -> item level).
# Uses the same client key and token cache as fp_poll.ps1. The secret is never printed or logged.
param(
  [string]$Test = "",
  [switch]$Once,
  [int]$WatchSeconds = 285,
  [string]$Region = "eu",
  [string]$TokenUrl = "https://oauth.battle.net/token",
  [string]$KeyFile = ""
)

$ErrorActionPreference = "Stop"
$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$Root = Split-Path -Parent (Split-Path -Parent $Here)          # ...\_forever_
$ApiBase = "https://$Region.api.blizzard.com"
$Namespace = "profile-forever-$Region"
$AddonDir = Join-Path $Root "Interface\AddOns\ForeverPlan"
$OutLua = Join-Path $AddonDir "GatherGear.lua"
$CacheFile = Join-Path $Here "gear_cache.json"
$LogFile = Join-Path $Here "gear.log"
$LockFile = Join-Path $Here "gear.lock"
$RawDir = Join-Path $Here "gear_raw"
$NamesFile = Join-Path $Here "gear_names.txt"
$ItemFile = Join-Path $Here "item_levels.json"
$script:StaticNs = "static-forever-$Region"
$script:RawFor = @{}
$TokenFile = Join-Path $Here "token.json"
$OkTtl = 24 * 3600         # refresh found characters after 24 h (gear changes slowly; ilvl is read live in game)
$Parallel = 8              # lookups in flight at once (Blizzard allows 100/s)
$ErrTtl = 2 * 3600         # retry not-found / failed lookups after 2 h
$KeepDays = 14             # forget characters not asked about for 14 days
$MaxPerPass = 250
$ParseVer = 4              # bump when stat parsing changes: cached entries from older parsing are looked up again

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
function Now { return [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }

# ---------------------------------------------------------------- credentials (same files as fp_poll.ps1; never printed)
function Get-ClientKey {
  $cands = @()
  if ($KeyFile) { $cands += $KeyFile }
  $cands += (Join-Path $Here "client_key.txt")
  $dl = Join-Path $env:USERPROFILE "Downloads"
  $cands += (Join-Path $dl "ah_client_key.txt")
  $cands += (Join-Path $dl "ah_client_key.txt.txt")
  $cands += (Join-Path $dl "ah_client_key")
  $path = $null
  foreach ($c in $cands) { if ($c -and (Test-Path -LiteralPath $c)) { $path = $c; break } }
  if (-not $path) { throw "client key file not found (looked for client_key.txt here and Downloads\ah_client_key.txt)" }
  $text = [IO.File]::ReadAllText($path) -replace "`0", ""
  $id = $null; $secret = $null
  $m = [regex]::Match($text, '(?im)(?:client[\s_\-]*)?id\W+([A-Za-z0-9]{16,})')
  if ($m.Success) { $id = $m.Groups[1].Value }
  $m = [regex]::Match($text, '(?im)secret\W+([A-Za-z0-9]{16,})')
  if ($m.Success) { $secret = $m.Groups[1].Value }
  if (-not $id -or -not $secret) {
    $toks = @([regex]::Matches($text, '[A-Za-z0-9]{24,}') | ForEach-Object { $_.Value })
    if ($toks.Count -ge 2) { $id = $toks[0]; $secret = $toks[1] }
  }
  if (-not $id -or -not $secret) { throw "key file $path does not hold a client ID and secret" }
  return @{ id = $id; secret = $secret }
}

Add-Type -AssemblyName System.Net.Http
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$handler = New-Object System.Net.Http.HttpClientHandler
$handler.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
$http = New-Object System.Net.Http.HttpClient($handler)
$http.Timeout = [TimeSpan]::FromSeconds(30)

function Get-Token([switch]$Force) {
  $t = Read-Json $TokenFile
  if (-not $Force -and $t -and $t.expires -gt (Now) + 300) { return $t.access_token }
  $key = Get-ClientKey
  $pair = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($key.id + ":" + $key.secret))
  $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, $TokenUrl)
  $req.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue("Basic", $pair)
  $form = New-Object 'System.Collections.Generic.Dictionary[string,string]'
  $form.Add("grant_type", "client_credentials")
  $req.Content = New-Object System.Net.Http.FormUrlEncodedContent($form)
  $resp = $http.SendAsync($req).Result
  $body = $resp.Content.ReadAsStringAsync().Result
  if (-not $resp.IsSuccessStatusCode) { throw ("token request failed: HTTP {0}" -f [int]$resp.StatusCode) }
  $j = $body | ConvertFrom-Json
  Write-Json @{ access_token = $j.access_token; expires = (Now) + [int]$j.expires_in } $TokenFile
  Log "token ok"
  return $j.access_token
}

# GET a profile path. Returns @{ status; text }
function Invoke-Profile([string]$path, [string]$Ns = "") {
  if (-not $Ns) { $Ns = $Namespace }
  $url = "$ApiBase$path" + "?namespace=$Ns&locale=en_GB"
  for ($attempt = 1; $attempt -le 2; $attempt++) {
    $token = Get-Token -Force:($attempt -eq 2)
    $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $url)
    $req.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue("Bearer", $token)
    try { $resp = $http.SendAsync($req).Result } catch { return @{ status = 0; text = $_.Exception.InnerException.Message } }
    $code = [int]$resp.StatusCode
    if ($code -eq 401 -and $attempt -eq 1) { continue }
    return @{ status = $code; text = $resp.Content.ReadAsStringAsync().Result }
  }
}

# "Evan-Tanner" / "Evan Tanner" -> "evan-tanner" (URL-escaped)
function Get-Slug([string]$name) {
  $s = ($name.Trim() -replace '\s+', '-').ToLowerInvariant()
  return [uri]::EscapeDataString($s)
}

# ---------------------------------------------------------------- stats
$StatMap = @{
  STAMINA = "sta"; INTELLECT = "int"; SPIRIT = "spi"; STRENGTH = "str"; AGILITY = "agi"
  ARMOR = "arm"; BONUS_ARMOR = "arm"; DEFENSE_SKILL = "def"; DEFENSE_SKILL_RATING = "def"; DEFENSE = "def"
  SPELL_DAMAGE = "sp"; SPELL_DAMAGE_DONE = "sp"; HEALING = "heal"; BONUS_HEALING = "heal"; SPELL_HEALING_DONE = "heal"
  ATTACK_POWER = "ap"; RANGED_ATTACK_POWER = "ap"; MANA_REGENERATION = "mp5"; MANA_REGEN = "mp5"
  CRIT_RATING = "crit"; CRIT = "crit"; HIT_RATING = "hit"; HIT = "hit"
  SPELL_CRIT_RATING = "scrit"; SPELL_CRIT = "scrit"; SPELL_HIT_RATING = "shit"; SPELL_HIT = "shit"
  EXTRA_ARMOR = "arm"; ATTACK_POWER_RATING = "ap"
  BONUS_STAT_SHADOW_DAMAGE_DONE = "sch_shadow"; BONUS_STAT_FIRE_DAMAGE_DONE = "sch_fire"; BONUS_STAT_FROST_DAMAGE_DONE = "sch_frost"
  BONUS_STAT_ARCANE_DAMAGE_DONE = "sch_arcane"; BONUS_STAT_NATURE_DAMAGE_DONE = "sch_nature"; BONUS_STAT_HOLY_DAMAGE_DONE = "sch_holy"
  DODGE_RATING = "dodge"; DODGE = "dodge"; PARRY_RATING = "parry"; PARRY = "parry"; BLOCK_RATING = "block"; BLOCK = "block"
}
$script:Unknown = @{}

function Add-To($s, [string]$k, [double]$v) { $s[$k] = [double]$s[$k] + $v }

# Equip lines and enchant strings -> stats. Classic wording first; anything unmatched is ignored.
function Parse-Text($s, [string]$t) {
  if (-not $t) { return }
  $o = [Text.RegularExpressions.RegexOptions]::IgnoreCase
  $m = [regex]::Match($t, 'healing done by up to (\d+) and damage done by up to (\d+)', $o)
  if ($m.Success) { Add-To $s "heal" $m.Groups[1].Value; Add-To $s "sp" $m.Groups[2].Value }
  elseif (($m = [regex]::Match($t, 'damage and healing done by magical spells and effects by up to (\d+)', $o)).Success) { Add-To $s "sp" $m.Groups[1].Value; Add-To $s "heal" $m.Groups[1].Value }
  elseif (($m = [regex]::Match($t, 'healing done by (?:spells and effects )?(?:by )?up to (\d+)', $o)).Success) { Add-To $s "heal" $m.Groups[1].Value }
  elseif (($m = [regex]::Match($t, '\+(\d+) (?:Spell Damage and Healing|Healing and Spell Damage|Spell Power)', $o)).Success) { Add-To $s "sp" $m.Groups[1].Value; Add-To $s "heal" $m.Groups[1].Value }
  elseif (($m = [regex]::Match($t, '\+(\d+) (?:Spell )?Healing|Healing (?:Power|Spells) \+(\d+)', $o)).Success) { Add-To $s "heal" ($m.Groups[1].Value + $m.Groups[2].Value) }
  elseif (($m = [regex]::Match($t, '\+(\d+) Spell Damage', $o)).Success) { Add-To $s "sp" $m.Groups[1].Value }
  $m = [regex]::Match($t, 'damage done by (Shadow|Fire|Frost|Arcane|Nature|Holy) spells and effects by up to (\d+)', $o)
  if ($m.Success) { Add-To $s ("sch_" + $m.Groups[1].Value.ToLower()) $m.Groups[2].Value }
  $m = [regex]::Match($t, '\+(\d+) (Shadow|Fire|Frost|Arcane|Nature) (?:Spell )?Damage', $o)
  if ($m.Success) { Add-To $s ("sch_" + $m.Groups[2].Value.ToLower()) $m.Groups[1].Value }
  $m = [regex]::Match($t, '(\d+) mana (?:per|every) 5 sec|Mana Regen(?:eration)? \+?(\d+)|\+(\d+) mana per 5', $o)
  if ($m.Success) { Add-To $s "mp5" ($m.Groups[1].Value + $m.Groups[2].Value + $m.Groups[3].Value) }
  $m = [regex]::Match($t, 'critical strike with spells by (\d+)%', $o)
  if ($m.Success) { Add-To $s "scrit" $m.Groups[1].Value }
  elseif (($m = [regex]::Match($t, 'chance to get a critical strike by (\d+)%', $o)).Success) { Add-To $s "crit" $m.Groups[1].Value }
  $m = [regex]::Match($t, 'chance to hit with spells by (\d+)%', $o)
  if ($m.Success) { Add-To $s "shit" $m.Groups[1].Value }
  elseif (($m = [regex]::Match($t, 'chance to hit by (\d+)%', $o)).Success) { Add-To $s "hit" $m.Groups[1].Value }
  $m = [regex]::Match($t, '\+(\d+) (?:ranged )?Attack Power|Attack Power by (\d+)', $o)
  if ($m.Success) { Add-To $s "ap" ($m.Groups[1].Value + $m.Groups[2].Value) }
  $m = [regex]::Match($t, 'Defense \+(\d+)|\+(\d+) Defense|Defense by (\d+)', $o)
  if ($m.Success) { Add-To $s "def" ($m.Groups[1].Value + $m.Groups[2].Value + $m.Groups[3].Value) }
  $m = [regex]::Match($t, 'dodge an attack by (\d+)%', $o); if ($m.Success) { Add-To $s "dodge" $m.Groups[1].Value }
  $m = [regex]::Match($t, 'parry an attack by (\d+)%', $o); if ($m.Success) { Add-To $s "parry" $m.Groups[1].Value }
  $m = [regex]::Match($t, 'block attacks with a shield by (\d+)%', $o); if ($m.Success) { Add-To $s "block" $m.Groups[1].Value }
  # enchants written as "Damage Spells +4", "Intellect +8", "Armor +70" (Forever) or "+8 Stamina", "+4 All Stats"
  $m = [regex]::Match($t, 'Damage Spells \+(\d+)', $o); if ($m.Success) { Add-To $s "sp" $m.Groups[1].Value }
  foreach ($mm in [regex]::Matches($t, '(Stamina|Intellect|Spirit|Strength|Agility|Armor) \+(\d+)', $o)) {
    $k = @{ stamina = "sta"; intellect = "int"; spirit = "spi"; strength = "str"; agility = "agi"; armor = "arm" }[$mm.Groups[1].Value.ToLower()]
    Add-To $s $k $mm.Groups[2].Value
  }
  foreach ($mm in [regex]::Matches($t, '^\+(\d+) (Stamina|Intellect|Spirit|Strength|Agility|Armor)$', $o)) {
    $k = @{ stamina = "sta"; intellect = "int"; spirit = "spi"; strength = "str"; agility = "agi"; armor = "arm" }[$mm.Groups[2].Value.ToLower()]
    Add-To $s $k $mm.Groups[1].Value
  }
  $m = [regex]::Match($t, '\+(\d+) (?:to )?All Stats', $o)
  if ($m.Success) { foreach ($k in "sta", "int", "spi", "str", "agi") { Add-To $s $k $m.Groups[1].Value } }
}

function Get-GearStats($j) {
  $s = @{ n = 0; ep = 0; ra = 0; un = 0; shield = 0 }
  $epics = @(); $ids = @(); $twoH = $false; $offHand = $false; $mhId = $null
  foreach ($it in @($j.equipped_items)) {
    if (-not $it) { continue }
    $slot = "$($it.slot.type)"
    if ($slot -eq "SHIRT" -or $slot -eq "TABARD") { continue }
    $s.n += 1
    switch ("$($it.quality.type)") {
      "EPIC" { $s.ep += 1; $epics += "$($it.name)" }
      "LEGENDARY" { $s.ep += 1; $epics += "$($it.name)" }
      "RARE" { $s.ra += 1 }
      "UNCOMMON" { $s.un += 1 }
    }
    if ("$($it.inventory_type.type)" -eq "SHIELD") { $s.shield = 1 }
    if ($it.item -and $it.item.id) { $ids += [string]$it.item.id }          # item level: item_levels.json / read in game
    if ($it.item -and $it.item.key -and "$($it.item.key.href)" -match 'namespace=(static[^&]+)') { $script:StaticNs = $Matches[1] }
    if ($slot -eq "MAIN_HAND") { $mhId = [string]$it.item.id; if ("$($it.inventory_type.type)" -eq "TWOHWEAPON") { $twoH = $true } }
    if ($slot -eq "OFF_HAND") { $offHand = $true }
    if ($it.armor -and $it.armor.value) { Add-To $s "arm" $it.armor.value }
    foreach ($st in @($it.stats)) {
      if (-not $st -or $st.is_negated) { continue }
      $ty = "$($st.type.type)"
      if ($ty -eq "SPELL_POWER") { Add-To $s "sp" $st.value; Add-To $s "heal" $st.value }      # Forever: spell power = damage and healing
      elseif ($StatMap.ContainsKey($ty)) { Add-To $s $StatMap[$ty] $st.value }
      elseif ($ty -match 'RESISTANCE|_VS_|_SKILL|BLOCK_VALUE|HEALTH_REGEN|PENETRATION|EXPERTISE|PHYSICAL_DAMAGE') { }   # not used for scoring
      else { $script:Unknown[$ty] = "$($st.display.display_string)"; Parse-Text $s "$($st.display.display_string)" }
    }
    foreach ($sp in @($it.spells)) { if ($sp) { Parse-Text $s "$($sp.description)" } }
    foreach ($en in @($it.enchantments)) { if ($en) { Parse-Text $s "$($en.display_string)" } }
  }
  $s.epics = ($epics | Select-Object -First 8) -join ", "
  if ($twoH -and -not $offHand -and $mhId) { $ids += $mhId }               # a two-hander counts twice in the average
  $s.ids = $ids -join ","
  return $s
}

# ---------------------------------------------------------------- cache and output
function Load-Cache {
  $c = @{}
  $j = Read-Json $CacheFile
  if ($j -and $j.chars) { foreach ($p in $j.chars.PSObject.Properties) { $c[$p.Name] = $p.Value } }
  return $c
}
function Save-Cache($c) { Write-Json @{ chars = $c } $CacheFile }

function Q([string]$v) { return '"' + ($v -replace '\\', '\\' -replace '"', '\"' -replace "`r?`n", ' ') + '"' }

function Write-Lua($c) {
  $sb = New-Object Text.StringBuilder
  [void]$sb.AppendLine("-- written by ForeverPlanData\api\fp_gear.ps1; do not edit")
  [void]$sb.AppendLine(("ForeverPlanGatherGear = {{ t = {0}, chars = {{" -f (Now)))
  foreach ($name in ($c.Keys | Sort-Object)) {
    $e = $c[$name]
    $parts = @()
    foreach ($p in $e.PSObject.Properties) {
      $v = $p.Value
      if ($null -eq $v) { continue }
      if ($v -is [string]) { $parts += ("{0} = {1}" -f $p.Name, (Q $v)) }
      elseif ($v -is [bool]) { $parts += ("{0} = {1}" -f $p.Name, $(if ($v) { "true" } else { "false" })) }
      else { $parts += ("{0} = {1}" -f $p.Name, ([double]$v).ToString([Globalization.CultureInfo]::InvariantCulture)) }
    }
    [void]$sb.AppendLine(("  [{0}] = {{ {1} }}," -f (Q $name), ($parts -join ", ")))
  }
  [void]$sb.AppendLine("} }")
  if (-not (Test-Path $AddonDir)) { throw "addon folder not found: $AddonDir" }
  $tmp = $OutLua + ".tmp"
  [IO.File]::WriteAllText($tmp, $sb.ToString(), (New-Object Text.UTF8Encoding($false)))
  Move-Item -Force -LiteralPath $tmp -Destination $OutLua
}

function Lookup([string]$name, [switch]$SaveRaw) {
  $slug = Get-Slug $name
  $e = [ordered]@{ t = (Now); asked = (Now); v = $ParseVer }
  if ($name -notmatch '[-\s]') { $e.st = 400; $e.err = "no surname in name"; return [pscustomobject]$e }
  $r = Invoke-Profile "/profile/wow/character/$slug/equipment"
  return Parse-Result $name $r.status $r.text -SaveRaw:$SaveRaw
}

function Parse-Result([string]$name, [int]$status, [string]$text, [switch]$SaveRaw) {
  $slug = Get-Slug $name
  $e = [ordered]@{ t = (Now); asked = (Now); v = $ParseVer }
  $r = @{ status = $status; text = $text }
  $e.st = $r.status
  if ($script:RawFor[$name]) { $SaveRaw = $true }
  if ($SaveRaw -or ($r.status -eq 200 -and -not (Test-Path (Join-Path $RawDir "_sample.json")))) {
    if (-not (Test-Path $RawDir)) { New-Item -ItemType Directory -Path $RawDir | Out-Null }
    $fn = if ($SaveRaw) { "$([uri]::UnescapeDataString($slug)).json" } else { "_sample.json" }
    [IO.File]::WriteAllText((Join-Path $RawDir $fn), "$($r.text)", (New-Object Text.UTF8Encoding($false)))
  }
  if ($r.status -ne 200) {
    $e.err = if ($r.status -eq 404) { "not found" } elseif ($r.status -eq 0) { "no connection" } else { "HTTP $($r.status)" }
    return [pscustomobject]$e
  }
  $j = $r.text | ConvertFrom-Json
  $s = Get-GearStats $j
  foreach ($k in ($s.Keys | Sort-Object)) { if ($s[$k] -is [string]) { if ($s[$k]) { $e[$k] = $s[$k] } } elseif ([double]$s[$k] -ne 0) { $e[$k] = [double]$s[$k] } }
  return [pscustomobject]$e
}

# names the addon wants: ForeverPlanDB.gather.gearReq = "Name-Surname;Name-Surname;..."
function Find-SV {
  $acc = Join-Path $Root "WTF\Account"
  if (-not (Test-Path $acc)) { return $null }
  $f = Get-ChildItem -Path $acc -Directory | ForEach-Object { Join-Path $_.FullName "SavedVariables\ForeverPlan.lua" } |
       Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { Get-Item -LiteralPath $_ } |
       Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
  return $f
}
function Read-Request($svFile) {
  $list = @()
  if ($svFile) {
    $txt = [IO.File]::ReadAllText($svFile.FullName, [Text.Encoding]::UTF8)
    $m = [regex]::Match($txt, '\["gearReq"\]\s*=\s*"((?:[^"\\]|\\.)*)"')
    if ($m.Success) { $list += @($m.Groups[1].Value -split ';') }
  }
  if (Test-Path -LiteralPath $NamesFile) { $list += @([IO.File]::ReadAllLines($NamesFile, [Text.Encoding]::UTF8)) }
  return @($list | ForEach-Object { "$_".Trim() } | Where-Object { $_ -and $_ -notmatch '^#' } | Select-Object -Unique)
}

# item levels for every item id in the cache, looked up once each (static item API) and kept in item_levels.json
function Update-ItemLevels($cache) {
  $lv = @{}
  $old = Read-Json $ItemFile
  if ($old) { foreach ($p in $old.PSObject.Properties) { $lv[$p.Name] = $p.Value } }
  $need = @()
  foreach ($k in @($cache.Keys)) { foreach ($id in ("$($cache[$k].ids)" -split ',')) { if ($id -and -not $lv.ContainsKey($id)) { $need += $id } } }
  $need = @($need | Select-Object -Unique | Select-Object -First 1500)
  if ($need.Count -eq 0) { return }
  if ($script:StaticNs -eq "static-forever-$Region" -and (Test-Path $RawDir)) {   # items live in the versioned namespace
    foreach ($f in @(Get-ChildItem -Path $RawDir -Filter *.json | Sort-Object LastWriteTime -Descending | Select-Object -First 3)) {
      $m = [regex]::Match([IO.File]::ReadAllText($f.FullName), 'namespace=(static[^"&]+)')
      if ($m.Success) { $script:StaticNs = $m.Groups[1].Value; break }
    }
  }
  $token = Get-Token; $got = 0; $bad = 0; $retry = @()
  for ($i = 0; $i -lt $need.Count; $i += $Parallel) {
    $chunk = @($need[$i..([Math]::Min($i + $Parallel, $need.Count) - 1)])
    $jobs = @()
    foreach ($id in $chunk) {
      $iurl = "$ApiBase/data/wow/item/$id" + "?namespace=$($script:StaticNs)&locale=en_GB"
      $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $iurl)
      $req.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue("Bearer", $token)
      $jobs += @{ id = $id; task = $http.SendAsync($req) }
    }
    try { [void][System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($jobs | ForEach-Object { $_.task }), 30000) } catch { }
    foreach ($j in $jobs) {
      $code = 0
      if ($j.task.Status -eq "RanToCompletion") { $code = [int]$j.task.Result.StatusCode }
      if ($code -ne 200) { $retry += $j.id; continue }
      try { $d = $j.task.Result.Content.ReadAsStringAsync().Result | ConvertFrom-Json; if ($d.level) { $lv[$j.id] = [int]$d.level; $got++ } else { $bad++ } } catch { $bad++ }
    }
    Start-Sleep -Milliseconds 150                             # stay well under Blizzard's per-second limit
  }
  # failed ones (throttled or dropped): once more, one at a time, slowly
  $codes = @{}
  foreach ($id in $retry) {
    $r = Invoke-Profile ("/data/wow/item/$id") -Ns $script:StaticNs
    $codes["$($r.status)"] = 1 + [int]$codes["$($r.status)"]
    if ($r.status -eq 200) { try { $d = $r.text | ConvertFrom-Json; if ($d.level) { $lv[$id] = [int]$d.level; $got++ } else { $bad++ } } catch { $bad++ } }
    elseif ($r.status -eq 404) { $lv[$id] = 0; $bad++ }          # not in Forever's item data: 0 = unknown, don't ask again
    else { $bad++ }
    Start-Sleep -Milliseconds 60
  }
  Write-Json ([pscustomobject]$lv) $ItemFile
  $cs = ($codes.Keys | ForEach-Object { "HTTP $_ x$($codes[$_])" }) -join ", "
  Log ("item levels: {0} looked up, {1} failed ({2}; retries: {3}); {4} known" -f $got, $bad, $script:StaticNs, $cs, $lv.Count)
}

# many lookups at once: $Parallel requests in flight, then the next batch
function Fetch-Many([string[]]$names) {
  $out = @{}
  $token = Get-Token
  for ($i = 0; $i -lt $names.Count; $i += $Parallel) {
    $chunk = @($names[$i..([Math]::Min($i + $Parallel, $names.Count) - 1)])
    $jobs = @()
    foreach ($n in $chunk) {
      if ($n -notmatch '[-\s]') { $out[$n] = Parse-Result $n 400 ""; continue }
      $url = "$ApiBase/profile/wow/character/$(Get-Slug $n)/equipment?namespace=$Namespace&locale=en_GB"
      $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $url)
      $req.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue("Bearer", $token)
      $jobs += @{ n = $n; task = $http.SendAsync($req) }
    }
    if ($jobs.Count -eq 0) { continue }
    try { [void][System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($jobs | ForEach-Object { $_.task }), 30000) } catch { }
    foreach ($j in $jobs) {
      $st = 0; $text = ""
      if ($j.task.Status -eq "RanToCompletion") { $resp = $j.task.Result; $st = [int]$resp.StatusCode; $text = $resp.Content.ReadAsStringAsync().Result }
      if ($st -eq 401 -or $st -eq 429 -or $st -eq 0) {        # token expired, throttled or dropped: one retry on its own
        if ($st -eq 401) { $token = Get-Token -Force }
        $r = Invoke-Profile "/profile/wow/character/$(Get-Slug $j.n)/equipment"; $st = $r.status; $text = $r.text
      }
      $out[$j.n] = Parse-Result $j.n $st $text
    }
  }
  return $out
}

function Run-Pass($names) {
  $cache = Load-Cache
  $now = Now
  $fetched = 0; $found = 0; $missing = 0
  $want = @()
  foreach ($n0 in $names) {
    # "!Name Surname" in gear_names.txt: look up again now (cache older than 10 min) and keep the raw answer in gear_raw
    $force = $n0.StartsWith("!")
    $n = $n0.TrimStart("!").Trim()
    if ($force) { $script:RawFor[$n] = $true }
    $e = $cache[$n]
    if ($e) { $e | Add-Member -NotePropertyName asked -NotePropertyValue $now -Force }
    $ttl = if ($e -and $e.st -eq 200) { $OkTtl } else { $ErrTtl }
    if ($force) { $ttl = 600 }
    if ($e -and ($now - [long]$e.t) -lt $ttl -and [int]$e.v -eq $ParseVer) { continue }
    if ($want.Count -ge $MaxPerPass) { break }
    $want += $n
  }
  $sw = [Diagnostics.Stopwatch]::StartNew()
  if ($want.Count -gt 0) {
    $res = Fetch-Many $want
    foreach ($n in $want) {
      $e = $res[$n]; if (-not $e) { continue }
      $cache[$n] = $e; $fetched++
      if ($e.st -eq 200) { $found++ } else { $missing++; Log ("{0}: {1}" -f $n, $e.err) }
    }
  }
  foreach ($k in @($cache.Keys)) { if ($now - [long]$cache[$k].asked -gt $KeepDays * 86400) { $cache.Remove($k) } }
  Save-Cache $cache
  try { Update-ItemLevels $cache } catch { Log ("item levels: " + $_.Exception.Message) }
  if ($fetched -gt 0 -or -not (Test-Path $OutLua)) {
    Write-Lua $cache
    Log ("looked up {0} in {5:N1} s: {1} found, {2} not; {3} asked, {4} in GatherGear.lua. /reload to see them." -f $fetched, $found, $missing, $names.Count, $cache.Count, $sw.Elapsed.TotalSeconds)
  }
  if ($script:Unknown.Count -gt 0) {
    Log ("unmapped stat types: " + (($script:Unknown.Keys | ForEach-Object { "$_ ($($script:Unknown[$_]))" }) -join "; "))
    $script:Unknown = @{}
  }
}

# ---------------------------------------------------------------- main
if ($Test) {
  $e = Lookup $Test -SaveRaw
  $e | Format-List | Out-String | Write-Host
  if ($script:Unknown.Count -gt 0) { Write-Host ("unmapped stat types: " + (($script:Unknown.Keys | ForEach-Object { "$_ ($($script:Unknown[$_]))" }) -join "; ")) }
  $cache = Load-Cache; $cache[$Test] = $e; Save-Cache $cache; Write-Lua $cache
  Log ("test {0}: HTTP {1}; raw answer saved in gear_raw. Tell Claude: gear test done." -f $Test, $e.st)
  exit 0
}

if (-not $Once -and (Test-Path $LockFile)) {
  if (((Get-Date) - (Get-Item $LockFile).LastWriteTime).TotalMinutes -lt 10) { exit 0 }
}
if (-not $Once) { Set-Content -Path $LockFile -Value $PID }
try {
  $lastMt = 0
  $stop = (Get-Date).AddSeconds($WatchSeconds)
  do {
    $sv = Find-SV
    $mt = 0
    if ($sv) { $mt = $sv.LastWriteTimeUtc.Ticks }
    if (Test-Path -LiteralPath $NamesFile) { $mt += (Get-Item -LiteralPath $NamesFile).LastWriteTimeUtc.Ticks }
    if ($mt -ne 0 -and $mt -ne $lastMt) {
      Start-Sleep -Milliseconds 800                         # let WoW finish writing
      $lastMt = $mt
      $names = Read-Request $sv
      if ($names.Count -gt 0) { Run-Pass $names }
    }
    if ($Once) { break }
    Set-Content -Path $LockFile -Value $PID
    Start-Sleep -Milliseconds 700
  } while ((Get-Date) -lt $stop)
} catch {
  Log ("ERROR: " + $_.Exception.Message + " (line " + $_.InvocationInfo.ScriptLineNumber + ")")
} finally {
  if (-not $Once) { Remove-Item -Force $LockFile -ErrorAction SilentlyContinue }
}
