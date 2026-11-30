#Requires -Version 7.2
<#
.SYNOPSIS
Checks the start-failure detection of Wait-SlsServer (webserver-stuck, guest-unresponsive), its classification
(Get-SlsStartFailure) and Save-SlsLogs on an unresponsive guest, against a fake container (debian:bookworm-slim with
hand-written agent files and stub sls-exec / sls-logs / healthcheck). Needs Docker; about 1 minute. Run by ci.yml.
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'src/testkit/SlsTestKit.psm1') -Force
$name = "sls-fake-$([guid]::NewGuid().ToString('N').Substring(0, 6))"
$fail = [Collections.Generic.List[string]]::new()
function Check([bool]$Ok, [string]$What) { if ($Ok) { Write-Host "ok   $What" } else { Write-Host "FAIL $What"; $fail.Add($What) } }

function Set-FakeFile([string]$Path, [string]$Text, [switch]$Executable) {
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($Text -replace "`r", '')))
    & docker exec $name sh -c 'mkdir -p "$(dirname "$1")" && printf %s "$2" | base64 -d > "$1" && if [ "$3" = x ]; then chmod +x "$1"; fi' _ $Path $b64 $(if ($Executable) { 'x' } else { '-' })
    if ($LASTEXITCODE) { throw "could not write $Path in $name" }
}
function Set-AgentStatus([string]$WebServer, [int]$Restarts = 0) {
    $utc = [DateTime]::UtcNow.ToString('o')
    Set-FakeFile /shared/agent/status.json (@{ bootId = 'b'; utc = $utc; phase = 'wait-http'; http = 0; webServerRestarts = $Restarts
            services = [ordered]@{ 'NI Skyline Service Manager' = 'Running'; NIWebServer = $WebServer } } | ConvertTo-Json)
}
function Set-AgentExit([int]$Code) { Set-FakeFile /usr/local/bin/sls-exec "#!/bin/sh`nexit $Code`n" -Executable }
# Stub curl for Test-SlsGuestHttp: prints the HTTP code like -w '%{http_code}', the error on stderr, exits with $Exit.
function Set-GuestHttp([string]$Code, [int]$Exit = 0, [string]$Err = '') {
    Set-FakeFile /usr/local/bin/curl "#!/bin/sh`nprintf %s '$Code'`n$(if ($Err) { "echo '$Err' >&2" })`nexit $Exit`n" -Executable
}
function Get-WaitError([hashtable]$Wait) {
    try { Wait-SlsServer ([pscustomobject]@{ Name = $name }) @Wait | Out-Null; return '' } catch { return $_.Exception.Message }
}

& docker run -d --name $name --health-cmd /run/sls-healthcheck.sh --health-interval 2s --health-start-period 10m debian:bookworm-slim sleep 900 | Out-Null
if ($LASTEXITCODE) { throw 'docker run failed' }
try {
    Set-FakeFile /run/sls-healthcheck.sh "#!/bin/sh`n[ -s /shared/agent/ready.json ] || { echo 'no ready.json'; exit 1; }`necho 'GET niauth/v1/user: 000'; exit 1`n" -Executable
    Set-FakeFile /usr/local/bin/sls-logs "#!/bin/sh`necho 'sls-logs: container-side files only' >&2; mkdir -p /tmp/x; tar -czf /tmp/sls-logs.tgz -C /tmp x`n" -Executable
    Set-FakeFile /run/shm/qemu.ip '10.0.2.99'
    Set-FakeFile /shared/agent/boot.json '{"bootId":"b"}'
    Set-AgentExit 0

    # A web server that stays StartPending fails after -StuckWebServerSec; Running does not.
    Set-AgentStatus StartPending
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $e = Get-WaitError @{ TimeoutSec = 60; StuckWebServerSec = 5 }
    Check ((Get-SlsStartFailure $e) -eq 'webserver-stuck' -and $sw.Elapsed.TotalSeconds -lt 30) "stuck web server -> webserver-stuck in $([math]::Round($sw.Elapsed.TotalSeconds)) s ($(($e -split "`n")[0]))"
    Check ($e -match 'NIWebServer=StartPending' -and $e -match 'phase wait-http') 'webserver-stuck error has the agent status'
    Check ($e -match 'healthcheck: exit 1.*no ready\.json') 'webserver-stuck error has the last healthcheck output'

    # An agent restart of the web server (webServerRestarts) starts the count again.
    $job = Start-ThreadJob -ArgumentList $name, (Join-Path $root 'src/testkit/SlsTestKit.psm1') {
        param($n, $m)
        Start-Sleep -Seconds 4
        $s = (@{ bootId = 'b'; utc = [DateTime]::UtcNow.ToString('o'); phase = 'wait-http'; http = 0; webServerRestarts = 1
                services = @{ NIWebServer = 'StartPending' } } | ConvertTo-Json)
        $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($s))
        & docker exec $n sh -c 'printf %s "$1" | base64 -d > /shared/agent/status.json' _ $b64
    }
    $sw.Restart()
    $e = Get-WaitError @{ TimeoutSec = 60; StuckWebServerSec = 6 }
    $job | Wait-Job | Remove-Job
    Check ((Get-SlsStartFailure $e) -eq 'webserver-stuck' -and $sw.Elapsed.TotalSeconds -ge 9) "a web server restart resets the count ($([math]::Round($sw.Elapsed.TotalSeconds)) s)"

    Set-AgentStatus Running
    $e = Get-WaitError @{ TimeoutSec = 8; StuckWebServerSec = 3 }
    Check ((Get-SlsStartFailure $e) -eq 'healthy-timeout') "running web server -> healthy-timeout ($(($e -split "`n")[0]))"

    # Ready but not healthy, no HTTP answer and the agent picks up no command: guest-unresponsive. An answering agent or
    # guest HTTP keeps waiting (an old agent can take minutes to pick up a command while the module services start).
    Set-FakeFile /shared/agent/ready.json '{"bootId":"b","readySinceBootSec":52.1}'
    Set-GuestHttp '000' 28 'curl: (28) Connection timed out after 10002 milliseconds'
    $e = Get-WaitError @{ TimeoutSec = 10; UnresponsiveSec = 3 }
    Check ((Get-SlsStartFailure $e) -eq 'healthy-timeout') "ready, agent answering -> healthy-timeout ($(($e -split "`n")[0]))"
    Set-AgentExit 124
    Set-GuestHttp '401'
    Check ((Test-SlsGuestHttp $name) -eq 'answering 401') "Test-SlsGuestHttp answering ($(Test-SlsGuestHttp $name))"
    $e = Get-WaitError @{ TimeoutSec = 12; UnresponsiveSec = 3 }
    Check ((Get-SlsStartFailure $e) -eq 'healthy-timeout') "ready, agent silent, HTTP answering -> healthy-timeout ($(($e -split "`n")[0]))"
    Set-GuestHttp '000' 7 'curl: (7) Failed to connect to 10.0.2.99 port 80 after 1 ms: Connection refused'
    Check ((Test-SlsGuestHttp $name) -eq 'refused') "Test-SlsGuestHttp refused ($(Test-SlsGuestHttp $name))"
    Set-GuestHttp '000' 28 'curl: (28) Connection timed out after 10002 milliseconds'
    Check ((Test-SlsGuestHttp $name) -like 'silent: curl exit 28*') "Test-SlsGuestHttp silent ($(Test-SlsGuestHttp $name))"
    $sw.Restart()
    $e = Get-WaitError @{ TimeoutSec = 60; UnresponsiveSec = 4 }
    Check ((Get-SlsStartFailure $e) -eq 'guest-unresponsive' -and $sw.Elapsed.TotalSeconds -lt 30) "ready, agent and HTTP silent -> guest-unresponsive in $([math]::Round($sw.Elapsed.TotalSeconds)) s ($(($e -split "`n")[0]))"
    Check ($e -match 'agent: ready 52\.1 s after boot') 'guest-unresponsive error has the ready time'
    Check ((Test-SlsGuestAgent $name -TimeoutSec 2) -eq 'unresponsive') 'Test-SlsGuestAgent unresponsive'

    # Log collection on an unresponsive guest: host diagnostics plus container-side logs, without waiting it out.
    $dir = Join-Path ([IO.Path]::GetTempPath()) $name
    $sw.Restart()
    $files = @(Save-SlsLogs $name -Path $dir -TimeoutSec 300 3>$null)
    $hostTxt = $files | Where-Object { $_ -like '*-host.txt' } | Select-Object -First 1
    Check ($sw.Elapsed.TotalSeconds -lt 90) "Save-SlsLogs on an unresponsive guest took $([math]::Round($sw.Elapsed.TotalSeconds)) s"
    Check ([bool]($files | Where-Object { $_ -like '*-logs.tgz' })) 'Save-SlsLogs archived the container-side logs'
    $text = if ($hostTxt) { Get-Content $hostTxt -Raw } else { '' }
    Check ($text -match 'guest agent: unresponsive' -and $text -match 'guest ip: 10\.0\.2\.99' -and $text -match '== ready\.json') 'host.txt has the agent probe, guest IP and agent files'
    Check ($text -match '(?m)^exit 1\r?$') 'host.txt has the healthcheck exit code'
    Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue

    foreach ($m in @(
            @('Windows bugcheck in sls (x)', 'bugcheck'), @('container sls is exited:', 'exited'),
            @('runtime settings failed in sls: x', 'runtime-settings'), @('container sls is unhealthy:', 'unhealthy'),
            @('container sls not healthy after 900 s:', 'healthy-timeout'), @('docker run failed', 'start'))) {
        Check ((Get-SlsStartFailure $m[0]) -eq $m[1]) "'$($m[0])' -> $($m[1])"
    }
} finally {
    & docker rm -f $name *> $null
}
if ($fail.Count) { throw "$($fail.Count) check(s) failed" }
Write-Host 'all checks passed'
