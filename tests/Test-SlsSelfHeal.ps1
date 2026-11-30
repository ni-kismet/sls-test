#Requires -Version 7.2
<#
.SYNOPSIS
End-to-end check of the guest agent's web server self-heal: with the test hook /shared/debug/stuck-webserver the agent
sees NIWebServer as StartPending, restarts it after 180 s and the container still becomes healthy.

.DESCRIPTION
Restarts the running container SLS_CONTAINER (exported by sls-start-server; about 8 minutes). Skipped with a notice
when the image's agent predates the self-heal (no webServerRestarts in agent/ready.json). SLS_ADMIN_PASSWORD (default
'test') is the admin password of the image.
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'src/testkit/SlsTestKit.psm1') -Force

$name = if ($env:SLS_CONTAINER) { $env:SLS_CONTAINER } else { 'sls' }
$password = if ($env:SLS_ADMIN_PASSWORD) { $env:SLS_ADMIN_PASSWORD } else { 'test' }
$s = Get-SlsServer -Name $name -Credential ([pscredential]::new('admin', (ConvertTo-SecureString $password -AsPlainText -Force)))

$before = Get-SlsAgentFile $s 'agent/ready.json'
if (-not $before) { throw "no agent/ready.json in ${name}: start the server first" }
if ($null -eq $before.PSObject.Properties['webServerRestarts']) {
    Write-Host "::notice::self-heal test skipped: the agent in $($s.Image) predates the NIWebServer self-heal"
    return
}

& docker exec $name sh -c 'mkdir -p /shared/debug && touch /shared/debug/stuck-webserver'
if ($LASTEXITCODE) { throw "could not create /shared/debug/stuck-webserver in $name" }
$sw = [Diagnostics.Stopwatch]::StartNew()
try { Restart-SlsServer $s | Out-Null }
finally { & docker exec $name rm -f /shared/debug/stuck-webserver 2>$null }
$sec = [math]::Round($sw.Elapsed.TotalSeconds)

$ready = Get-SlsAgentFile $s 'agent/ready.json'
$log = @((& docker exec $name cat /shared/agent/agent.log 2>$null) | Where-Object { $_ -match 'NIWebServer|services:' })
$log | ForEach-Object { Write-Host "  $_" }
$fail = @()
if ($ready.webServerRestarts -ne 1) { $fail += "webServerRestarts = $($ready.webServerRestarts) (expected 1)" }
if (-not ($log -match 'NIWebServer StartPending for \d+s: restarting it')) { $fail += 'no restart line in agent.log' }
if ($ready.readySinceBootSec -lt 180) { $fail += "ready $($ready.readySinceBootSec) s after boot, before the 180 s self-heal delay" }
$api = Invoke-SlsApi $s 'niauth/v1/user'
if (-not $api) { $fail += 'niauth/v1/user returned nothing after the restart' }

$md = "### Web server self-heal`n`nRestart with the stuck web server hook: healthy after $sec s, ready $($ready.readySinceBootSec) s after boot, webServerRestarts $($ready.webServerRestarts)."
$md += $(if ($fail) { "`n**FAILED:** $($fail -join '; ')" } else { ' Passed.' })
if ($env:GITHUB_STEP_SUMMARY) { $md | Add-Content $env:GITHUB_STEP_SUMMARY }
if ($fail) { throw "self-heal: $($fail -join '; ')" }
Write-Host "ok   self-heal: NIWebServer restarted once, healthy after $sec s"
