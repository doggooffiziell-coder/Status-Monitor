# Sammelt Download-/Installationsstand und Git-Aktivitaet und schreibt status.js fuer index.html.
# Laeuft in einer Schleife, bis das Fenster geschlossen wird. Mit -Once nur ein Durchlauf (zum Testen).
param([switch]$Once)

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$outFile = Join-Path $here 'public\status.js'
# Optional: Stand an die gehostete Seite schicken. remote.json = { "url": "https://...onrender.com", "token": "..." }
$remote = $null
$remoteFile = Join-Path $here 'remote.json'
if (Test-Path $remoteFile) { $remote = Get-Content $remoteFile -Raw | ConvertFrom-Json }
$lastRemoteError = ''
$prev = @{}          # letzte Messung pro Job fuer die Geschwindigkeit
$git = $null
$lastFetch = [datetime]::MinValue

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

function Get-GitInfo([string]$repo) {
    if (-not (Test-Path (Join-Path $repo '.git'))) { return @{ ok = $false; error = 'Kein Repo gefunden' } }
    $me = (git -C $repo config user.name) 2>$null
    $meMail = (git -C $repo config user.email) 2>$null
    git -C $repo fetch --quiet --all --prune 2>$null | Out-Null
    $fetchOk = ($LASTEXITCODE -eq 0)
    $raw = git -C $repo log --remotes=origin --format='%H|%an|%ae|%ct|%s|%D' -n 200 2>$null
    $commits = @()
    foreach ($line in $raw) {
        $p = $line -split '\|', 6
        if ($p.Count -lt 5) { continue }
        $commits += [pscustomobject]@{
            hash = $p[0].Substring(0, 7); author = $p[1]; email = $p[2]
            time = [int64]$p[3]; msg = $p[4]; refs = $(if ($p.Count -gt 5) { $p[5] } else { '' })
        }
    }
    $isMe = { param($c) ($c.author -eq $me) -or ($meMail -and $c.email -eq $meMail) }
    $partner = $commits | Where-Object { -not (& $isMe $_) } | Select-Object -First 1
    $mine = $commits | Where-Object { & $isMe $_ } | Select-Object -First 1
    $recent = $commits | Select-Object -First 6 | ForEach-Object {
        @{ hash = $_.hash; author = $_.author; time = $_.time; msg = $_.msg; me = [bool](& $isMe $_) }
    }
    return @{
        ok = $fetchOk; me = $me; total = $commits.Count
        partner = $(if ($partner) { @{ author = $partner.author; time = $partner.time; msg = $partner.msg; hash = $partner.hash } } else { $null })
        mine = $(if ($mine) { @{ time = $mine.time; msg = $mine.msg; hash = $mine.hash } } else { $null })
        recent = @($recent)
        fetched = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    }
}

while ($true) {
    $cfg = Get-Content (Join-Path $here 'jobs.json') -Raw | ConvertFrom-Json
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $jobs = @()
    $i = 0
    foreach ($j in $cfg.jobs) {
        $i++
        $bytes = if ($j.type -eq 'folder') { Get-FolderBytes $j.path } elseif (Test-Path $j.path) { (Get-Item $j.path).Length } else { [int64]0 }
        $running = $false
        if ($j.process) { $running = [bool](Get-Process -Name $j.process -ErrorAction SilentlyContinue) }
        $expected = [double]$j.expectedBytes
        if ($j.doneFile) { $done = (Test-Path $j.doneFile) -and -not $running }
        else { $done = ($expected -gt 0) -and ($bytes -ge $expected) }

        $state = if ($done) { 'done' } elseif ($running -or ($bytes -gt 0)) { 'active' } else { 'waiting' }
        if ($j.process -and -not $running -and -not $done -and $bytes -gt 0) { $state = 'stopped' }

        $pct = if ($done) { 100 } elseif ($expected -gt 0) { [math]::Min(99, [math]::Round(100 * $bytes / $expected, 1)) } else { 0 }

        $key = "$i"
        $speed = 0
        if ($prev.ContainsKey($key)) {
            $dt = ($now - $prev[$key].t) / 1000.0
            if ($dt -gt 0) { $speed = [math]::Max(0, ($bytes - $prev[$key].b) / $dt) }
            # Geschwindigkeit glaetten
            $speed = 0.6 * $speed + 0.4 * $prev[$key].s
        }
        $prev[$key] = @{ t = $now; b = $bytes; s = $speed }
        $eta = if (-not $done -and $speed -gt 1024 -and $expected -gt $bytes) { [math]::Round(($expected - $bytes) / $speed) } else { $null }

        $jobs += @{ name = $j.name; step = $j.step; bytes = $bytes; expected = $expected; pct = $pct; state = $state; speed = [math]::Round($speed); eta = $eta }
    }

    if (((Get-Date) - $lastFetch).TotalSeconds -ge 60) {
        $git = Get-GitInfo $cfg.repo
        $lastFetch = Get-Date
    }

    $drives = @('C', 'D') | ForEach-Object {
        $d = Get-PSDrive $_ -ErrorAction SilentlyContinue
        if ($d) { @{ name = $_; free = [int64]$d.Free; total = [int64]($d.Free + $d.Used) } }
    }

    $status = @{ updated = $now; jobs = @($jobs); git = $git; drives = @($drives) }
    $json = $status | ConvertTo-Json -Depth 6 -Compress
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
