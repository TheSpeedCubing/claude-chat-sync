# Keeps Claude Desktop Code-chat lists in step across accounts on this PC.
# - A chat missing from another account's list is copied there.
# - An older copy is replaced only in an account that is NOT signed in, and only when the newer
#   copy continues from it. The replaced copy is saved first. Otherwise it is logged and left alone.
# - A chat deleted in one account leaves the lists of the others too: its list entry is moved to
#   <State>\deleted, in accounts that are NOT signed in. An entry used after the deletion is kept.
#
#   -Once           one pass, then exit      -DryRun   report only, write nothing
#   -Install        start at logon           -Uninstall   remove the logon task
#   -Accounts       "account" or "account/org" id prefixes, comma separated; empty = all on this PC
#   -TitlePrefix    put this in front of every chat title, e.g. "[local] " (not in the signed-in account)
param(
  [string]$Accounts = '',
  [string]$TitlePrefix = '',
  [switch]$Once, [switch]$DryRun, [switch]$Install, [switch]$Uninstall,
  [int]$Seconds = 5,
  [string]$Data = (Join-Path $env:LOCALAPPDATA 'Claude-Data\claude_pzs8sxrjxfjjc'),
  [string]$State = (Join-Path $env:USERPROFILE 'ClaudeChatSync')
)
$ErrorActionPreference = 'Stop'
$task = 'ClaudeChatSync'

if ($Uninstall) {
  Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
  Unregister-ScheduledTask -TaskName $task -Confirm:$false
  Write-Host 'Removed.'; return
}
if ($Install) {
  if ($Accounts -and $Accounts -notmatch '^[0-9a-f,/-]+$') { throw 'Bad -Accounts value.' }
  if ($TitlePrefix -match '["\\]') { throw 'Bad -TitlePrefix value.' }
  # The task starts elsewhere, so save full paths; no trailing \ (it would escape the closing quote)
  $State = [IO.Path]::GetFullPath($State).TrimEnd('\'); $Data = [IO.Path]::GetFullPath($Data).TrimEnd('\')
  New-Item -ItemType Directory -Force $State | Out-Null
  $dest =Join-Path $State 'Watch-ClaudeChats.ps1'
  if ($PSCommandPath -ne $dest) { Copy-Item $PSCommandPath $dest -Force }
  $argLine = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$dest`""
  if ($Accounts) { $argLine += " -Accounts $Accounts" }
  if ($TitlePrefix) { $argLine += " -TitlePrefix `"$TitlePrefix`"" }
  $argLine += " -Data `"$Data`" -State `"$State`""
  $user = "$env:USERDOMAIN\$env:USERNAME"
  $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argLine
  $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
  $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
  $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
  Register-ScheduledTask -TaskName $task -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
  Start-ScheduledTask -TaskName $task
  Write-Host "Installed. Log: $(Join-Path $State 'sync.log')"; return
}

$root = Join-Path $Data 'claude-code-sessions'
$prefixes = @($Accounts -split ',' | Where-Object { $_ })
$cache = @{}; $said = @{}; $marks = @{}

function Write-Log([string]$text) {
  if ($said.ContainsKey($text)) { return }
  $said[$text] = $true
  Write-Host $text
  if ($DryRun) { return }
  # Another program reading the log can lock it for a moment; a lost line must not stop the sync
  for ($try = 0; $try -lt 5; $try++) {
    try { Add-Content -Path (Join-Path $State 'sync.log') -Value ("{0:s} {1}" -f (Get-Date), $text) -Encoding UTF8; return }
    catch { Start-Sleep -Milliseconds 200 }
  }
}
function Read-Shared([string]$path) {
  # Share everything, so Claude can still replace the file while it is being read
  $fs = New-Object IO.FileStream($path, 'Open', 'Read', ([IO.FileShare]'ReadWrite,Delete'))
  try { $ms = New-Object IO.MemoryStream; $fs.CopyTo($ms); return , $ms.ToArray() } finally { $fs.Dispose() }
}
function Get-Record($file) {
  $stamp = "$($file.LastWriteTimeUtc.Ticks)/$($file.Length)"
  $hit = $cache[$file.FullName]
  if ($hit -and $hit.Stamp -eq $stamp) { return $hit }
  try {
    $bytes = Read-Shared $file.FullName
    $j = [Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json
  } catch { return $null }   # being written; next pass
  if (-not $j.sessionId -or -not $j.cliSessionId) { return $null }
  $ids = @($j.cliSessionId)
  foreach ($list in @($j.priorCliSessionIds), @($j.priorRemoteCliSessionIds)) {
    foreach ($x in $list) { if ($x -is [string]) { $ids += $x } }
  }
  $rec = [pscustomobject]@{ Stamp = $stamp; Path = $file.FullName; Name = $file.Name; Bytes = $bytes; Cli = $j.cliSessionId; Lineage = $ids; Active = [double]$j.lastActivityAt; Title = $j.title }
  $cache[$file.FullName] = $rec
  return $rec
}
function Get-DeletedAt($file) {
  # The marker holds the deletion time in milliseconds
  if (-not $marks.ContainsKey($file.FullName)) {
    $ms = 0.0
    try { $txt = [Text.Encoding]::UTF8.GetString((Read-Shared $file.FullName)).Trim() } catch { return 0.0 }
    if (-not [double]::TryParse($txt, [ref]$ms)) { return 0.0 }   # unreadable: copies are left alone
    $marks[$file.FullName] = $ms
  }
  return $marks[$file.FullName]
}
function Test-NeedsPrefix($rec) {
  return $TitlePrefix -and $rec.Title -is [string] -and $rec.Title -and -not $rec.Title.StartsWith($TitlePrefix.TrimEnd())
}
function Get-Out($rec) {
  # The bytes to write for this entry: its own, with the title prefix added when it lacks one
  if (-not (Test-NeedsPrefix $rec)) { return , $rec.Bytes }
  $t = [Text.Encoding]::UTF8.GetString($rec.Bytes)
  # Find the top-level "title" value: nested objects have "title" keys too
  $i = 0; $depth = 0; $stops = [char[]]'"{}[]'
  while (($i = $t.IndexOfAny($stops, $i)) -ge 0) {
    $c = $t[$i]
    if ($c -eq '{' -or $c -eq '[') { $depth++; $i++; continue }
    if ($c -eq '}' -or $c -eq ']') { $depth--; $i++; continue }
    $start = $i + 1; $end = $start
    while ($true) {   # closing quote: one not escaped by an odd run of backslashes
      $end = $t.IndexOf('"', $end); if ($end -lt 0) { return , $rec.Bytes }
      $k = $end - 1; while ($t[$k] -eq '\') { $k-- }
      if ((($end - 1 - $k) % 2) -eq 0) { break }; $end++
    }
    $i = $end + 1
    if ($depth -ne 1 -or $t.Substring($start, $end - $start) -ne 'title') { continue }
    $j = $i; while ([char]::IsWhiteSpace($t[$j])) { $j++ }
    if ($t[$j] -ne ':') { continue }   # a value, not a key
    $j++; while ([char]::IsWhiteSpace($t[$j])) { $j++ }
    if ($t[$j] -ne '"') { break }
    return , [Text.Encoding]::UTF8.GetBytes($t.Insert($j + 1, $TitlePrefix))
  }
  return , $rec.Bytes
}
function Invoke-Pass {
  $current = (([Text.Encoding]::UTF8.GetString((Read-Shared (Join-Path $Data 'config.json')))) | ConvertFrom-Json).lastKnownAccountUuid
  $folders = @()
  foreach ($a in Get-ChildItem $root -Directory) {
    foreach ($o in Get-ChildItem $a.FullName -Directory) {
      if ($prefixes.Count -and -not ($prefixes | Where-Object { $p = $_ -split "/"; $a.Name.StartsWith($p[0]) -and ($p.Count -lt 2 -or $o.Name.StartsWith($p[1])) })) { continue }
      $folders += [pscustomobject]@{ Account = $a.Name; Path = $o.FullName }
    }
  }
  $deleted = @{}; $records = @{}
  foreach ($f in $folders) {
    foreach ($x in Get-ChildItem $f.Path -File -Filter 'deleted_*') { $n = 'local_' + $x.Name.Substring(8) + '.json'
      $when = Get-DeletedAt $x
      if (-not $deleted.ContainsKey($n) -or $deleted[$n] -lt $when) { $deleted[$n] = $when }
    }
    foreach ($x in Get-ChildItem $f.Path -File -Filter 'local_*.json') {
      $rec = Get-Record $x
      if ($rec) { if (-not $records[$x.Name]) { $records[$x.Name] = @() }; $records[$x.Name] += $rec }
    }
  }
  foreach ($name in @($records.Keys)) {
    if ($deleted.ContainsKey($name)) {
      foreach ($rec in $records[$name]) {
        $f = $folders | Where-Object { $_.Path -eq (Split-Path $rec.Path) }
        if ($f.Account -eq $current) { continue }   # Claude owns this folder right now
        $short = $f.Account.Substring(0, 8) + '/' + (Split-Path $f.Path -Leaf).Substring(0, 8)
        if ($rec.Active -gt $deleted[$name]) { Write-Log "kept     $short  $($rec.Title) (used after it was deleted elsewhere)"; continue }
        Write-Log "delete   $short  $($rec.Title)"
        if (-not $DryRun) {
          $trash = Join-Path $State 'deleted'; New-Item -ItemType Directory -Force $trash | Out-Null
          $bin = Join-Path $trash ($name -replace '\.json$', "--$($rec.Cli).json")
          [IO.File]::WriteAllBytes($bin, $rec.Bytes)   # one saved copy per conversation is enough
          [IO.File]::Delete($rec.Path); $cache.Remove($rec.Path)
        }
      }
      continue
    }
    $best = $records[$name] | Sort-Object Active -Descending | Select-Object -First 1
    foreach ($f in $folders) {
      $to = Join-Path $f.Path $name
      $short = $f.Account.Substring(0, 8) + '/' + (Split-Path $f.Path -Leaf).Substring(0, 8)
      $have = $records[$name] | Where-Object { $_.Path -eq $to }
      if ($have -and ($to -eq $best.Path -or $have.Active -ge $best.Active)) {
        # Up to date: only add the title prefix, if it is missing
        if ($f.Account -eq $current -or -not (Test-NeedsPrefix $have)) { continue }   # Claude owns the signed-in account's folders
        $out = Get-Out $have
        if ($out.Length -eq $have.Bytes.Length) { Write-Log "error    no title found in $short/$name"; continue }
        Write-Log "title    $short  $TitlePrefix$($have.Title)"
        if (-not $DryRun) {
          $tmp = "$to.sync-tmp"; [IO.File]::WriteAllBytes($tmp, $out)
          [IO.File]::Replace($tmp, $to, [NullString]::Value)
        }
      } elseif (-not $have) {
        if (Test-Path $to) { continue }   # exists but unreadable right now
        Write-Log "add      $short  $($best.Title)"
        if (-not $DryRun) {
          $tmp = "$to.sync-tmp"; [IO.File]::WriteAllBytes($tmp, (Get-Out $best))
          try { [IO.File]::Move($tmp, $to) } catch { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
        }
      } else {   # older than the best copy
        if ($f.Account -eq $current) { continue }   # Claude owns this folder right now
        if ($best.Lineage -notcontains $have.Cli) { Write-Log "conflict $short  $($best.Title) ($($have.Cli) vs $($best.Cli)); left alone"; continue }
        $moved = $have.Cli -ne $best.Cli   # same conversation file: only details changed, no need to keep the old copy
        if ($moved -or $DryRun) { Write-Log "update   $short  $($best.Title) [$($best.Cli)]" }
        if (-not $DryRun) {
          $keep = Join-Path $State 'replaced'; New-Item -ItemType Directory -Force $keep | Out-Null
          $tmp = "$to.sync-tmp"; [IO.File]::WriteAllBytes($tmp, (Get-Out $best))
          $bak = Join-Path $keep ("{0:yyyyMMdd-HHmmssfff}-{1}-{2}" -f (Get-Date), $f.Account.Substring(0, 8), $name)
          if ($moved) { [IO.File]::WriteAllBytes($bak, $have.Bytes) }
          [IO.File]::Replace($tmp, $to, [NullString]::Value)
        }
      }
    }
  }
}

$mutex = New-Object Threading.Mutex($false, "ClaudeChatSync-$([Math]::Abs($Data.ToLower().GetHashCode()))")
if (-not $DryRun) {
  New-Item -ItemType Directory -Force $State | Out-Null
  if (-not $mutex.WaitOne(0)) { Write-Host 'Already running.'; return }
}
while ($true) {
  try { Invoke-Pass } catch { Write-Log "error    $($_.Exception.Message)" }
  if ($Once -or $DryRun) { break }
  Start-Sleep -Seconds $Seconds
}
