# ---- config ----
$procName  = 'RobloxPlayerBeta'
$offsetsUrl = 'https://offsets.imtheo.lol/offsets.hpp'

# ---- 1. local version from exe folder ----
$proc = Get-Process $procName -ErrorAction SilentlyContinue
if (-not $proc) { Write-Host "Roblox not running"; exit }
$localVersion = $proc[0].Path.Split([char]92)[-2]
Write-Host "Local version:  $localVersion"

# ---- 2. fetch offsets ----
try {
    $raw = Invoke-RestMethod -Uri $offsetsUrl -UseBasicParsing -TimeoutSec 15
} catch {
    Write-Host "Fetch failed: $($_.Exception.Message)"
    exit
}

# ---- 3. remote version ----
if     ($raw -match 'ClientVersion\s*=\s*"([^"]+)"') { $remoteVersion = $Matches[1] }
elseif ($raw -match '//\s*Roblox Version\s*:\s*(\S+)') { $remoteVersion = $Matches[1] }
else   { Write-Host "Could not parse remote version"; exit }
Write-Host "Remote version: $remoteVersion"

# ---- 4. compare ----
if ($remoteVersion -ne $localVersion) {
    Write-Host "MISMATCH - offsets skipped."
    exit
}
Write-Host "MATCH - dumping offsets:`n"
Write-Host $raw

# ---- 5. delay, then CPU loop ----
Start-Sleep -Seconds 2
$last = $null
while ($true) {
    $p = Get-Process $procName -ErrorAction SilentlyContinue
    if ($p) {
        $c = ($p | Measure-Object CPU -Sum).Sum
        $t = Get-Date
        if ($last) {
            $pct = ($c - $last[0]) / ($t - $last[1]).TotalSeconds * 100 / [Environment]::ProcessorCount
            Write-Host ("{0:N1}%" -f $pct)
        }
        $last = $c, $t
    } else {
        $last = $null
    }
    Start-Sleep -Milliseconds 500
}
