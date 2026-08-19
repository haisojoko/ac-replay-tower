# update_tower.ps1 — build ReplayTower timelines for new race replays.
#
# Weekly workflow:
#   1. Copy the race RACE.json (+ QUALIFY.json) into the inbox season folder,
#      e.g.  cup-racing-race-processor\inbox\S24a\
#   2. Run this script.
#   3. Reload the ReplayTower app in-game (or restart AC).
#
# By default it builds every properly-named league replay (Season<n>Round<n>Race<n>)
# that doesn't have a tower yet, and skips everything already built — so re-running is
# cheap and you never have to remember a round number.
#
# Usage:
#   .\update_tower.ps1                          # build all new league races
#   .\update_tower.ps1 -DryRun                  # preview what would build, no writes
#   .\update_tower.ps1 -Force                   # rebuild even already-built ones
#   .\update_tower.ps1 -Match "Season24aRound3*"  # only one round/season

param(
    [string]$Match = "Season*Round*Race*",
    [switch]$Force,
    [switch]$DryRun
)

$ErrorActionPreference = "Stop"
Set-Location -Path $PSScriptRoot

# python must be on PATH
if (-not (Get-Command python -ErrorAction SilentlyContinue)) {
    Write-Host "error: 'python' was not found on PATH." -ForegroundColor Red
    exit 2
}

$cmdArgs = @("tools/generate_timelines.py", "--match", $Match)
if ($Force)  { $cmdArgs += "--force" }
if ($DryRun) { $cmdArgs += "--dry-run" }

Write-Host "Building tower timelines  (match: $Match)..." -ForegroundColor Cyan
python @cmdArgs
$code = $LASTEXITCODE

Write-Host ""
if ($code -eq 0) {
    Write-Host "Done. Reload the ReplayTower app in-game (or restart AC) to see the new towers." -ForegroundColor Green
} else {
    Write-Host "Some replays FAILED to build (see the FAIL lines above)." -ForegroundColor Yellow
}
exit $code
