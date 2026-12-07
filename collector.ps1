# Sammelt Download-/Installationsstand, PC-Werte, laufende Programme und Git-Verlauf.
# Schreibt public/status.js zur lokalen Anzeige und schickt den Stand (falls remote.json da ist) an die Online-Seite.
# Arbeitet in einer Schleife, bis das Fenster geschlossen wird. Mit -Once nur ein Durchlauf (zum Testen).
param([switch]$Once)

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$outFile = Join-Path $here 'public\status.js'
# remote.json = { "url": "https://...onrender.com", "token": "..." }
$remote = $null
$remoteFile = Join-Path $here 'remote.json'
if (Test-Path $remoteFile) { $remote = Get-Content $remoteFile -Raw | ConvertFrom-Json }
$lastRemoteError = ''
$prev = @{}          # letzte Messung pro Job (Tempo)
$firstActive = @{}   # seit wann ein Job aktiv ist
$git = $null
$lastFetch = [datetime]::MinValue
$startedAt = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

function Get-FolderBytes([string]$path) {
    if (-not (Test-Path $path)) { return [int64]0 }
    $sum = [int64]0
    try {
        foreach ($f in (New-Object System.IO.DirectoryInfo $path).EnumerateFiles('*', [System.IO.SearchOption]::AllDirectories)) {
            try { $sum += $f.Length } catch {}
        }
    } catch {}
    return $sum
}

function Test-Check([string]$expr) {
    if (-not $expr) { return $false }
    try { return [bool](Invoke-Expression $expr) } catch { return $false }
}

function Get-GitInfo([string]$repo) {
    if (-not (Test-Path (Join-Path $repo '.git'))) { return @{ ok = $false; error = 'Kein Repo gefunden' } }
    $me = (git -C $repo config user.name) 2>$null
    $meMail = (git -C $repo config user.email) 2>$null
    git -C $repo fetch --quiet --all --prune 2>$null | Out-Null
    $fetchOk = ($LASTEXITCODE -eq 0)
    $raw = git -C $repo log --remotes=origin --format='%H|%an|%ae|%ct|%s' -n 300 2>$null
    $commits = @()
    foreach ($line in $raw) {
        $p = $line -split '\|', 5
        if ($p.Count -lt 5) { continue }
        $commits += [pscustomobject]@{ full = $p[0]; hash = $p[0].Substring(0, 7); author = $p[1]; email = $p[2]; time = [int64]$p[3]; msg = $p[4] }
    }
    $isMe = { param($c) ($c.author -eq $me) -or ($meMail -and $c.email -eq $meMail) }
    $partner = $commits | Where-Object { -not (& $isMe $_) } | Select-Object -First 1
    $mine = $commits | Where-Object { & $isMe $_ } | Select-Object -First 1
    $recent = $commits | Select-Object -First 8 | ForEach-Object {
        @{ hash = $_.hash; author = $_.author; time = $_.time; msg = $_.msg; me = [bool](& $isMe $_) }
    }
    $midnight = [DateTimeOffset]::new((Get-Date).Date).ToUnixTimeSeconds()
    $today = @($commits | Where-Object { $_.time -ge $midnight })

    # Dateien im letzten Commit des Partners
    $partnerFiles = @()
    if ($partner) {
        $partnerFiles = @(git -C $repo show --name-status --format= $partner.full 2>$null | Where-Object { $_ } | Select-Object -First 12 | ForEach-Object {
            $s = $_ -split "`t"; @{ s = $s[0].Substring(0, 1); f = $s[-1] }
        })
    }

    # lokaler Stand
    $branch = (git -C $repo rev-parse --abbrev-ref HEAD) 2>$null
    if (-not $branch -or $branch -eq 'HEAD') { $branch = (git -C $repo symbolic-ref --short HEAD) 2>$null }
    $hasHead = [bool]((git -C $repo rev-parse --verify -q HEAD) 2>$null)
    $upstream = "origin/$branch"
    $hasUp = [bool]((git -C $repo rev-parse --verify -q $upstream) 2>$null)
    $behind = 0; $ahead = 0
    if ($hasUp) {
        if ($hasHead) {
            $lr = ((git -C $repo rev-list --left-right --count "HEAD...$upstream") 2>$null) -split '\s+'
            if ($lr.Count -ge 2) { $ahead = [int]$lr[0]; $behind = [int]$lr[1] }
        } else { $behind = [int]((git -C $repo rev-list --count $upstream) 2>$null) }
    }
    $changes = @(git -C $repo status --porcelain 2>$null | Where-Object { $_ }).Count
    $branches = @(git -C $repo branch -r --format='%(refname:short)' 2>$null | Where-Object { $_ -and $_ -notmatch 'HEAD' -and $_ -ne 'origin' })

    return @{
        ok = $fetchOk; me = $me; total = $commits.Count; today = $today.Count
        todayPartner = @($today | Where-Object { -not (& $isMe $_) }).Count
        partner = $(if ($partner) { @{ author = $partner.author; time = $partner.time; msg = $partner.msg; hash = $partner.hash; files = $partnerFiles } } else { $null })
        mine = $(if ($mine) { @{ time = $mine.time; msg = $mine.msg; hash = $mine.hash } } else { $null })
        recent = @($recent)
        local = @{ branch = $branch; ahead = $ahead; behind = $behind; changes = $changes; branches = $branches; repo = (Split-Path $repo -Leaf) }
        fetched = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    }
}

function Get-SystemInfo {
    $os = Get-CimInstance Win32_OperatingSystem
    $cpu = (Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'").PercentProcessorTime
    $net = Get-CimInstance Win32_PerfFormattedData_Tcpip_NetworkInterface
    $down = [int64]0; $up = [int64]0
    foreach ($n in $net) { $down += [int64]$n.BytesReceivedPersec; $up += [int64]$n.BytesSentPersec }
    $totalMem = [int64]$os.TotalVisibleMemorySize * 1024
    $freeMem = [int64]$os.FreePhysicalMemory * 1024
    return @{
        cpu = [int]$cpu
        ramUsed = $totalMem - $freeMem; ramTotal = $totalMem
        netDown = $down; netUp = $up
        boot = [DateTimeOffset]::new($os.LastBootUpTime).ToUnixTimeSeconds()
        host = $env:COMPUTERNAME
    }
}

while ($true) {
    $cfg = Get-Content (Join-Path $here 'jobs.json') -Raw | ConvertFrom-Json
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $jobs = @()
    $i = 0
    foreach ($j in $cfg.jobs) {
        $i++
        $key = "$($j.name)|$($j.step)"
        $running = $false
        if ($j.process) { $running = [bool](Get-Process -Name $j.process -ErrorAction SilentlyContinue) }

        if ($j.type -eq 'check') {
            # Job ohne Zahlen: nur Zustand und Dauer
            $done = (Test-Check $j.doneCheck) -and -not $running
            $state = if ($done) { 'done' } elseif ($running) { 'active' } else { 'waiting' }
            if ($state -eq 'active' -and -not $firstActive.ContainsKey($key)) { $firstActive[$key] = $now }
            $since = if ($firstActive.ContainsKey($key)) { $firstActive[$key] } else { $null }
            $jobs += @{ name = $j.name; step = $j.step; kind = 'check'; state = $state; since = $since; note = $j.note }
            continue
        }

        $bytes = if ($j.type -eq 'folder') { Get-FolderBytes $j.path } elseif (Test-Path $j.path) { (Get-Item $j.path).Length } else { [int64]0 }
        $expected = [double]$j.expectedBytes
        if ($j.doneFile) { $done = (Test-Path $j.doneFile) -and -not $running }
        else { $done = ($expected -gt 0) -and ($bytes -ge $expected) }

        $state = if ($done) { 'done' } elseif ($running -or ($bytes -gt 0)) { 'active' } else { 'waiting' }
        if ($j.process -and -not $running -and -not $done -and $bytes -gt 0) { $state = 'stopped' }
        $pct = if ($done) { 100 } elseif ($expected -gt 0) { [math]::Min(99, [math]::Round(100 * $bytes / $expected, 1)) } else { 0 }

        $speed = 0
        if ($prev.ContainsKey($key)) {
            $dt = ($now - $prev[$key].t) / 1000.0
            if ($dt -gt 0) { $speed = [math]::Max(0, ($bytes - $prev[$key].b) / $dt) }
            $speed = 0.6 * $speed + 0.4 * $prev[$key].s
        }
        $prev[$key] = @{ t = $now; b = $bytes; s = $speed }
        $eta = if (-not $done -and $speed -gt 1024 -and $expected -gt $bytes) { [math]::Round(($expected - $bytes) / $speed) } else { $null }

        $jobs += @{ name = $j.name; step = $j.step; kind = 'size'; bytes = $bytes; expected = $expected; pct = $pct; state = $state; speed = [math]::Round($speed); eta = $eta }
    }

    # Ordner beobachten: jeder Unterordner/jede Datei, die gerade mehr wird, wird automatisch ein Job
    foreach ($w in @($cfg.watch)) {
        if (-not $w -or -not (Test-Path $w.path)) { continue }
        foreach ($c in @(Get-ChildItem $w.path -Force -ErrorAction SilentlyContinue)) {
            $key = "watch|$($c.FullName)"
            $bytes = if ($c.PSIsContainer) { Get-FolderBytes $c.FullName } else { [int64]$c.Length }
            $speed = 0
            if ($prev.ContainsKey($key)) {
                $p = $prev[$key]
                $dt = ($now - $p.t) / 1000.0
                if ($dt -gt 0) { $speed = [math]::Max(0, ($bytes - $p.b) / $dt) }
                $speed = 0.6 * $speed + 0.4 * $p.s
                $grewAt = if ($bytes -ne $p.b) { $now } else { $p.g }
            } else { $grewAt = 0 }
            $prev[$key] = @{ t = $now; b = $bytes; s = $speed; g = $grewAt }
            $active = $grewAt -gt 0 -and ($now - $grewAt) -lt 30000
            if ($active -and -not $firstActive.ContainsKey($key)) { $firstActive[$key] = $now }
            if (-not $active) { $firstActive.Remove($key) | Out-Null }
            $jobs += @{
                name = $(if ($w.label) { "$($w.label) $($c.Name)" } else { $c.Name }); step = $w.step; kind = 'grow'
                state = $(if ($active) { 'active' } else { 'done' }); bytes = $bytes; speed = [math]::Round($speed)
                since = $(if ($firstActive.ContainsKey($key)) { $firstActive[$key] } else { $null })
            }
        }
    }

    if (((Get-Date) - $lastFetch).TotalSeconds -ge 60) {
        $git = Get-GitInfo $cfg.repo
        $lastFetch = Get-Date
    }

    $drives = @('C', 'D') | ForEach-Object {
        $d = Get-PSDrive $_ -ErrorAction SilentlyContinue
        if ($d) { @{ name = $_; free = [int64]$d.Free; total = [int64]($d.Free + $d.Used) } }
    }

    $apps = @($cfg.apps | ForEach-Object {
        $p = @(Get-Process -Name $_.process -ErrorAction SilentlyContinue)
        $mem = [int64]0; $start = $null
        foreach ($x in $p) { $mem += $x.WorkingSet64; try { if (-not $start -or $x.StartTime -lt $start) { $start = $x.StartTime } } catch {} }
        @{ name = $_.name; on = ($p.Count -gt 0); mem = $mem; since = $(if ($start) { [DateTimeOffset]::new($start).ToUnixTimeSeconds() } else { $null }) }
    })

    $sys = $null
    try { $sys = Get-SystemInfo } catch {}

    $status = @{ updated = $now; started = $startedAt; jobs = @($jobs); git = $git; drives = @($drives); apps = $apps; sys = $sys }
    $json = $status | ConvertTo-Json -Depth 7 -Compress
    $tmp = "$outFile.tmp"
    [System.IO.File]::WriteAllText($tmp, "window.__STATUS = $json;", (New-Object System.Text.UTF8Encoding $false))
    Move-Item $tmp $outFile -Force

    if ($remote -and $remote.url -and $remote.token) {
        try {
            $body = [System.Text.Encoding]::UTF8.GetBytes($json)
            Invoke-RestMethod -Method Post -Uri ($remote.url.TrimEnd('/') + '/api/status') -Body $body `
                -ContentType 'application/json; charset=utf-8' -Headers @{ Authorization = "Bearer $($remote.token)" } -TimeoutSec 20 | Out-Null
            if ($lastRemoteError) { Write-Host "Online-Seite wieder erreichbar."; $lastRemoteError = '' }
        } catch {
            $msg = $_.Exception.Message
            if ($msg -ne $lastRemoteError) { Write-Host "Senden an Online-Seite fehlgeschlagen: $msg"; $lastRemoteError = $msg }
        }
    }

    if ($Once) { break }
    Start-Sleep -Seconds 4
}
