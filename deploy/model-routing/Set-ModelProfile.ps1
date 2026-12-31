<#
.SYNOPSIS
  Switch every LLM use case between the 'anthropic' and 'third-party' profiles.

.DESCRIPTION
  Toscanini owns the table of model chains per use case (C1..C19), with both profiles
  and the active one. This script:
    1. sets the active profile in Toscanini (PUT /api/orchestrator/model-routing/profile).
       Toscanini and vox-intelligence follow at once, no restart;
    2. syncs the Claudinho (OpenClaw), which only reads its own openclaw.json, and
       restarts its gateway (model-profile.sh sync --restart in ClaudinhoSandbox);
    3. sends the jaci/agent and jaci/image chains to the Jaci (OpenClaw), which cannot
       reach Toscanini (jaci-model-profile.sh apply), which restarts her gateway when
       something changed.

  -JaciOnly redoes step 3 alone, with the profile already active in Toscanini.

  Use 'anthropic' when there are Anthropic credits (BYOK on OpenRouter), 'third-party'
  otherwise. Without a profile it only shows the current state.
  Table and rationale: Obsidian, Claude/2026-11-16 Roteamento de modelos por caso de uso.md

  Installed copy. Canonical: toscanini repo, deploy/model-routing/ (edit there, then
  run Install-ModelRouting.ps1).

.EXAMPLE
  pwsh -NoProfile -File C:\scripts\Set-ModelProfile.ps1 anthropic
.EXAMPLE
  pwsh -NoProfile -File C:\scripts\Set-ModelProfile.ps1            # status only
.EXAMPLE
  pwsh -NoProfile -File C:\scripts\Set-ModelProfile.ps1 third-party -SkipClaudinho
.EXAMPLE
  pwsh -NoProfile -File C:\scripts\Set-ModelProfile.ps1 -JaciOnly    # after set_model_chain on jaci/*
#>
param(
  [Parameter(Position = 0)]
  [ValidateSet("anthropic", "third-party")]
  [string]$ModelProfile,

  [switch]$SkipClaudinho,
  [switch]$SkipJaci,
  [switch]$JaciOnly
)

$ErrorActionPreference = "Stop"
$api = "http://localhost:8080/api/orchestrator/model-routing"

function Sync-Jaci {
  $r = Invoke-RestMethod -Uri "$api/resolved" -TimeoutSec 10
  $agent = $r.chains."jaci/agent"
  $image = $r.chains."jaci/image"
  if (-not $agent -or -not $image) { Write-Warning "Toscanini has no jaci/agent or jaci/image chain"; return }
  $json = @{ agent = @($agent); image = @($image) } | ConvertTo-Json -Compress
  $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
  wsl -d Jaci -u jaci -- bash -c "~/.openclaw/scripts/jaci-model-profile.sh apply $($r.profile) $b64"
  if ($LASTEXITCODE -ne 0) { Write-Warning "Jaci sync failed (exit $LASTEXITCODE)" }
}

function Show-State {
  $r = Invoke-RestMethod -Uri "$api/resolved" -TimeoutSec 10
  Write-Output "Toscanini profile: $($r.profile)"
  foreach ($p in $r.chains.PSObject.Properties | Sort-Object Name) {
    Write-Output ("  {0,-34} {1}" -f $p.Name, ($p.Value -join " -> "))
  }
  $vi = Invoke-RestMethod -Uri "http://localhost:8080/api/vox-intelligence/routing" -TimeoutSec 10
  Write-Output "vox-intelligence: source=$($vi.source) profile=$($vi.profile)"
  $claudinho = wsl -d ClaudinhoSandbox -u sandbox -- bash -c "~/.openclaw/scripts/model-profile.sh status | tail -1"
  Write-Output "Claudinho: $claudinho"
  $jaci = wsl -d Jaci -u jaci -- bash -c "~/.openclaw/scripts/jaci-model-profile.sh status | tail -1"
  Write-Output "Jaci: $jaci"
}

if ($JaciOnly) { Sync-Jaci; Show-State; exit 0 }

if (-not $ModelProfile) { Show-State; exit 0 }

$body = @{ profile = $ModelProfile } | ConvertTo-Json
$res = Invoke-RestMethod -Method Put -Uri "$api/profile" -Body $body -ContentType "application/json" -TimeoutSec 30
Write-Output "Toscanini: active = $($res.active)"
foreach ($w in $res.warnings) { Write-Warning $w }

if (-not $SkipClaudinho) {
  wsl -d ClaudinhoSandbox -u sandbox -- bash -c "~/.openclaw/scripts/model-profile.sh sync --restart"
  if ($LASTEXITCODE -ne 0) { Write-Warning "Claudinho sync failed (exit $LASTEXITCODE)" }
}

if (-not $SkipJaci) { Sync-Jaci }

Start-Sleep -Seconds 2
Show-State
