param(
    [string]$Mode,
    [string]$IcecastUrl,
    [string]$AdminUser,
    [string]$AdminPassword,
    [string]$InstallDir,
    [int]$GrafanaPort = 0,
    [int]$PrometheusPort = 0,
    [int]$ExporterPort = 0,
    [string]$GrafanaUrl,
    [string]$GrafanaToken,
    [string]$GrafanaUser,
    [string]$GrafanaPassword,
    [string]$GrafanaHost,
    [string]$Autostart,
    [string]$Lan,
    [switch]$Unattended
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$PromFallback = '3.17.0'
$GrafFallback = '13.4.1'
$DsUid = 'icecast-prometheus'

function Say($t, $c = 'Gray') { Write-Host $t -ForegroundColor $c }
function Title($t) { Write-Host ''; Write-Host ('== ' + $t + ' ==') -ForegroundColor Cyan }
function Fail($m) {
    Say "ERROR: $m" Red
    if (-not $Unattended) { Read-Host 'Press Enter to close' | Out-Null }
    exit 1
}
function Ask($q, $d, $given) {
    if ($given) { return $given }
    if ($Unattended) { return $d }
    $r = Read-Host ($q + ' [' + $d + ']')
    if ([string]::IsNullOrWhiteSpace($r)) { return $d }
    return $r.Trim()
}
function AskYes($q, $d, $given) {
    if ($given) { return ($given -match '^(y|o|1|true)') }
    if ($Unattended) { return $d }
    $s = if ($d) { 'Y/n' } else { 'y/N' }
    $r = Read-Host "$q [$s]"
    if ([string]::IsNullOrWhiteSpace($r)) { return $d }
    return ($r -match '^(y|o)')
}
function AskSecret($q) {
    $s = Read-Host $q -AsSecureString
    $b = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b) }
}
function Auth-Headers($user, $pass, $token) {
    $h = @{}
    if ($token) { $h['Authorization'] = 'Bearer ' + $token }
    elseif ($user) { $h['Authorization'] = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($user + ':' + $pass)) }
    return $h
}
function Get-Http($url, $user, $pass, $token, $timeout = 8) {
    try { return Invoke-WebRequest $url -Headers (Auth-Headers $user $pass $token) -UseBasicParsing -TimeoutSec $timeout } catch { return $null }
}
function Port-Free($p) {
    try { $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Any, $p); $l.Start(); $l.Stop(); return $true } catch { return $false }
}
function Pick-Port($wanted, $start, $name) {
    if ($wanted -gt 0) {
        if (-not (Port-Free $wanted)) { Fail "Port $wanted ($name) is already in use." }
        return $wanted
    }
    $p = $start
    while (-not (Port-Free $p)) { $p++ }
    if ($p -ne $start) { Say "  Port $start busy, using $p for $name." Yellow }
    return $p
}
function Download($url, $out) {
    Say "  $url"
    & "$env:SystemRoot\System32\curl.exe" -L --fail -# -o $out $url
    if ($LASTEXITCODE -ne 0) { Fail "Download failed: $url" }
}
function Unpack($zip, $dest) {
    $tmp = Join-Path $env:TEMP ('icg_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory $tmp | Out-Null
    & "$env:SystemRoot\System32\tar.exe" -xf $zip -C $tmp
    if ($LASTEXITCODE -ne 0) { Fail "Could not unzip $zip" }
    $top = Get-ChildItem $tmp | Select-Object -First 1
    if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
    Move-Item $top.FullName $dest
    Remove-Item $tmp -Recurse -Force
}
function Latest($repo, $fallback) {
    try {
        $r = Invoke-RestMethod "https://api.github.com/repos/$repo/releases/latest" -Headers @{ 'User-Agent' = 'icecast-grafana' } -TimeoutSec 10
        return $r.tag_name.TrimStart('v')
    } catch { return $fallback }
}
function Check($ok, $label, $detail) {
    if ($ok) { Write-Host ('  [ OK ] ' + $label) -ForegroundColor Green } else { Write-Host ('  [FAIL] ' + $label + '  ' + $detail) -ForegroundColor Red }
    return $ok
}
function Wait-Until($seconds, [scriptblock]$test) {
    $end = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $end) {
        try { if (& $test) { return $true } } catch {}
        Start-Sleep -Seconds 2
    }
    return $false
}
function Random-Password { -join ((48..57) + (65..90) + (97..122) | Get-Random -Count 20 | ForEach-Object { [char]$_ }) }

Clear-Host
Write-Host ''
Write-Host '  ==========================================' -ForegroundColor Cyan
Write-Host '   ICECAST  ->  GRAFANA   dashboard installer' -ForegroundColor Cyan
Write-Host '  ==========================================' -ForegroundColor Cyan
Write-Host ''

if (-not (Test-Path "$here\icecast-exporter.exe") -or -not (Test-Path "$here\icecast.json")) { Fail 'icecast-exporter.exe / icecast.json missing next to this installer.' }

Title '1/5  What do you want to do?'
if (-not $Mode) {
    Write-Host '  1) Install Grafana on this PC (recommended, everything included)'
    Write-Host '  2) I already have a Grafana: just connect it'
    $c = Ask 'Choice' '1' ''
    $Mode = if ($c -eq '2') { 'connect' } else { 'local' }
}
if ($Mode -notin 'local', 'connect') { Fail "Unknown mode '$Mode' (local or connect)." }

Title '2/5  Your Icecast server'
$ok = $false
while (-not $ok) {
    $IcecastUrl = (Ask 'Icecast address' 'http://localhost:8000' $IcecastUrl).TrimEnd('/')
    if ($IcecastUrl -notmatch '^https?://') { $IcecastUrl = 'http://' + $IcecastUrl }
    $r = Get-Http "$IcecastUrl/status-json.xsl" $null $null $null
    if ($r) {
        $ok = $true
        $j = $null
        try { $j = $r.Content | ConvertFrom-Json } catch {}
        $n = if ($j -and $j.icestats.source) { @($j.icestats.source).Count } else { 0 }
        $sid = if ($j) { $j.icestats.server_id } else { 'Icecast' }
        Say "  Reachable: $sid, $n mount(s) online right now." Green
    } else {
        Say "  Cannot reach $IcecastUrl/status-json.xsl" Red
        if ($Unattended) { Fail 'Icecast unreachable.' }
        $IcecastUrl = ''
    }
}
Say '  The admin login unlocks departures, listening time, players, bytes sent.'
$AdminUser = Ask 'Icecast admin user (blank = skip)' 'admin' $AdminUser
if ($AdminUser -and -not $AdminPassword -and -not $Unattended) { $AdminPassword = AskSecret '  Icecast admin password' }
if ($AdminUser -and $AdminPassword) {
    $a = Get-Http "$IcecastUrl/admin/stats" $AdminUser $AdminPassword $null
    if ($a) { Say '  Admin login OK.' Green }
    else { Say '  Admin login refused: continuing with public stats only.' Yellow; $AdminUser = ''; $AdminPassword = '' }
} else { $AdminUser = ''; $AdminPassword = '' }

Title '3/5  Options'
if (-not $InstallDir) { $InstallDir = Ask 'Install folder' 'C:\IcecastGrafana' '' }
$InstallDir = $InstallDir.TrimEnd('\')
$gPort = 3000; $gBind = '127.0.0.1'; $pBind = '127.0.0.1'; $promUrlForGrafana = ''
$ePort = Pick-Port $ExporterPort 9146 'exporter'
$pPort = Pick-Port $PrometheusPort 9090 'prometheus'
if ($Mode -eq 'local') {
    $gPort = Pick-Port $GrafanaPort 3000 'grafana'
    if (AskYes 'Allow other PCs on your network to open the dashboard?' $false $Lan) { $gBind = '0.0.0.0'; Say '  Open on the network. Put a firewall or HTTPS proxy in front.' Yellow }
    $promUrlForGrafana = "http://127.0.0.1:$pPort"
} else {
    $GrafanaUrl = (Ask 'Your Grafana address' 'http://localhost:3000' $GrafanaUrl).TrimEnd('/')
    $h = Get-Http "$GrafanaUrl/api/health" $null $null $null
    if (-not $h) { Fail "Cannot reach Grafana at $GrafanaUrl" }
    Say '  Grafana reachable.' Green
    if (-not $GrafanaToken -and -not $GrafanaUser) {
        $GrafanaToken = Ask 'Service account token with Admin role (blank = use a login)' '' ''
        if (-not $GrafanaToken) {
            $GrafanaUser = Ask 'Grafana admin user' 'admin' ''
            $GrafanaPassword = AskSecret '  Grafana admin password'
        }
    }
    $test = Get-Http "$GrafanaUrl/api/org" $GrafanaUser $GrafanaPassword $GrafanaToken
    if (-not $test) { Fail 'Grafana refused these credentials.' }
    $local = AskYes 'Is that Grafana running on THIS PC?' $true $(if ($GrafanaHost -eq 'local') { 'y' } elseif ($GrafanaHost) { 'n' } else { '' })
    if ($local) { $promUrlForGrafana = "http://127.0.0.1:$pPort" }
    else {
        $def = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notmatch '^(127|169)' } | Select-Object -First 1).IPAddress
        $GrafanaHost = Ask 'Address of THIS PC as seen by your Grafana' $def $(if ($GrafanaHost -ne 'local') { $GrafanaHost } else { '' })
        $pBind = '0.0.0.0'
        $promUrlForGrafana = "http://${GrafanaHost}:$pPort"
        Say "  Prometheus will listen on the network ($promUrlForGrafana). It has no login: restrict it with the firewall." Yellow
    }
}
$auto = AskYes 'Start automatically when you log in to Windows?' $true $Autostart

Title '4/5  Installing'
New-Item -ItemType Directory -Force $InstallDir | Out-Null
$InstallDir = (Resolve-Path $InstallDir).Path
foreach ($f in 'icecast-exporter.exe', 'start.ps1', 'stop.ps1', 'uninstall.ps1', 'start.bat', 'stop.bat', 'uninstall.bat', 'open.bat') {
    if (Test-Path "$InstallDir\$f") { Remove-Item "$InstallDir\$f" -Force -ErrorAction SilentlyContinue }
    Copy-Item "$here\$f" "$InstallDir\$f" -Force
}
Unblock-File "$InstallDir\icecast-exporter.exe" -ErrorAction SilentlyContinue
& "$InstallDir\stop.ps1" -Quiet
New-Item -ItemType Directory -Force "$InstallDir\dashboards", "$InstallDir\downloads" | Out-Null
Copy-Item "$here\icecast.json" "$InstallDir\dashboards\icecast.json" -Force

if (-not (Test-Path "$InstallDir\prometheus\prometheus.exe")) {
    $pv = Latest 'prometheus/prometheus' $PromFallback
    Say "Downloading Prometheus $pv ..."
    Download "https://github.com/prometheus/prometheus/releases/download/v$pv/prometheus-$pv.windows-amd64.zip" "$InstallDir\downloads\prometheus.zip"
    Say 'Unpacking ...'
    Unpack "$InstallDir\downloads\prometheus.zip" "$InstallDir\prometheus"
} else { Say 'Prometheus already installed.' }

if ($Mode -eq 'local' -and -not (Test-Path "$InstallDir\grafana\bin\grafana.exe")) {
    $gv = Latest 'grafana/grafana' $GrafFallback
    Say "Downloading Grafana $gv (about 500 MB, please wait) ..."
    Download "https://dl.grafana.com/oss/release/grafana-$gv.windows-amd64.zip" "$InstallDir\downloads\grafana.zip"
    Say 'Unpacking (a minute or two) ...'
    Unpack "$InstallDir\downloads\grafana.zip" "$InstallDir\grafana"
} elseif ($Mode -eq 'local') { Say 'Grafana already installed.' }
Remove-Item "$InstallDir\downloads" -Recurse -Force -ErrorAction SilentlyContinue

@"
global:
  scrape_interval: 5s
scrape_configs:
  - job_name: icecast
    static_configs:
      - targets: ["127.0.0.1:$ePort"]
"@ | Set-Content "$InstallDir\prometheus.yml" -Encoding ASCII

$gPass = ''
$openUrl = ''
if ($Mode -eq 'local') {
    New-Item -ItemType Directory -Force "$InstallDir\grafana-provisioning\datasources", "$InstallDir\grafana-provisioning\dashboards" | Out-Null
    @"
apiVersion: 1
datasources:
  - name: Icecast Prometheus
    uid: $DsUid
    type: prometheus
    access: proxy
    url: $promUrlForGrafana
    isDefault: true
"@ | Set-Content "$InstallDir\grafana-provisioning\datasources\icecast.yml" -Encoding ASCII
    @"
apiVersion: 1
providers:
  - name: icecast
    type: file
    allowUiUpdates: true
    options:
      path: '$InstallDir\dashboards'
"@ | Set-Content "$InstallDir\grafana-provisioning\dashboards\icecast.yml" -Encoding ASCII
    $existing = Join-Path $InstallDir 'credentials.txt'
    if (Test-Path "$InstallDir\data\grafana\grafana.db") {
        Say 'Existing Grafana data found: keeping the current admin password.' Yellow
        $gPass = if (Test-Path $existing) { ((Get-Content $existing | Select-String '^password=').Line -replace '^password=', '') } else { '' }
    } else { $gPass = Random-Password }
    $openUrl = "http://127.0.0.1:$gPort"
}

$settings = @(
    "MODE=$Mode", "ICECAST_URL=$IcecastUrl", "ICECAST_ADMIN_USER=$AdminUser", "ICECAST_ADMIN_PASSWORD=$AdminPassword",
    "EXPORTER_PORT=$ePort", "PROMETHEUS_PORT=$pPort", "PROMETHEUS_BIND=$pBind", "GRAFANA_PORT=$gPort", "GRAFANA_BIND=$gBind",
    "GRAFANA_ADMIN_PASSWORD=$gPass", "PROBE=false", "PROBE_MOUNTS=.*", "OPEN_URL=$openUrl"
)
Set-Content "$InstallDir\settings.env" $settings -Encoding ASCII
if ($Mode -eq 'local' -and $gPass) { Set-Content "$InstallDir\credentials.txt" @("url=$openUrl", 'user=admin', "password=$gPass") -Encoding ASCII }
foreach ($secret in 'settings.env', 'credentials.txt') {
    if (Test-Path "$InstallDir\$secret") { & icacls "$InstallDir\$secret" /inheritance:r /grant:r "$($env:USERNAME):(R,W)" | Out-Null }
}

if ($auto) {
    $cmd = "powershell -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$InstallDir\start.ps1`""
    & cmd /c "schtasks /create /tn IcecastGrafana /tr `"$cmd`" /sc onlogon /f >nul 2>&1"
    if ($LASTEXITCODE -eq 0) { Say 'Autostart enabled.' } else { Say 'Could not enable autostart (use start.bat manually).' Yellow }
} else { & cmd /c 'schtasks /delete /tn IcecastGrafana /f >nul 2>&1' }

Say 'Starting ...'
& "$InstallDir\start.ps1"

if ($Mode -eq 'connect') {
    $body = @{ name = 'Icecast Prometheus'; uid = $DsUid; type = 'prometheus'; access = 'proxy'; url = $promUrlForGrafana; isDefault = $false } | ConvertTo-Json
    $hdr = Auth-Headers $GrafanaUser $GrafanaPassword $GrafanaToken
    $have = Get-Http "$GrafanaUrl/api/datasources/uid/$DsUid" $GrafanaUser $GrafanaPassword $GrafanaToken
    try {
        if ($have) { Invoke-RestMethod "$GrafanaUrl/api/datasources/uid/$DsUid" -Method Put -Headers $hdr -Body $body -ContentType 'application/json' | Out-Null }
        else { Invoke-RestMethod "$GrafanaUrl/api/datasources" -Method Post -Headers $hdr -Body $body -ContentType 'application/json' | Out-Null }
        $raw = [IO.File]::ReadAllText("$here\icecast.json", [Text.Encoding]::UTF8)
        $payload = '{"dashboard":' + $raw + ',"overwrite":true,"message":"icecast-grafana installer"}'
        $res = Invoke-RestMethod "$GrafanaUrl/api/dashboards/db" -Method Post -Headers $hdr -Body ([Text.Encoding]::UTF8.GetBytes($payload)) -ContentType 'application/json; charset=utf-8'
        $openUrl = $GrafanaUrl + $res.url
        Add-Content "$InstallDir\settings.env" "" -Encoding ASCII
        (Get-Content "$InstallDir\settings.env") -replace '^OPEN_URL=.*', "OPEN_URL=$openUrl" | Set-Content "$InstallDir\settings.env" -Encoding ASCII
    } catch { Fail ('Grafana setup failed: ' + $_.Exception.Message) }
}

Title '5/5  Checking everything'
$all = $true
$metrics = ''
$all = (Check (Wait-Until 40 { $script:metrics = (Invoke-WebRequest "http://127.0.0.1:$ePort/metrics" -UseBasicParsing -TimeoutSec 5).Content; $script:metrics -match 'icecast_up 1' }) 'Exporter reads your Icecast' "see $InstallDir\logs\exporter.err.log") -and $all
if ($AdminUser) { $all = (Check ($metrics -match 'icecast_admin_up 1') 'Icecast admin API (departures, durations, players)' 'admin login rejected by the exporter') -and $all }
$mc = ([regex]::Matches($metrics, '(?m)^icecast_listeners\{')).Count
Say "         $mc mount(s) detected."
$all = (Check (Wait-Until 60 { ((Invoke-RestMethod "http://127.0.0.1:$pPort/api/v1/query?query=icecast_up" -TimeoutSec 5).data.result | Select-Object -First 1).value[1] -eq '1' }) 'Prometheus stores the data' "see $InstallDir\logs\prometheus.err.log") -and $all
if ($Mode -eq 'local') {
    $gUrl = "http://127.0.0.1:$gPort"
    $gh = Wait-Until 120 { (Invoke-RestMethod "$gUrl/api/health" -TimeoutSec 5).database -eq 'ok' }
    $all = (Check $gh 'Grafana is running' "see $InstallDir\logs\grafana.log") -and $all
    if ($gh) {
        $dsok = Wait-Until 60 { (Invoke-RestMethod "$gUrl/api/datasources/uid/$DsUid/health" -Headers (Auth-Headers 'admin' $gPass $null) -TimeoutSec 8).status -eq 'OK' }
        $all = (Check $dsok 'Grafana can query Prometheus' '') -and $all
        $dash = Wait-Until 60 { @(Invoke-RestMethod "$gUrl/api/search?query=Icecast" -Headers (Auth-Headers 'admin' $gPass $null) -TimeoutSec 8).Count -ge 1 }
        $all = (Check $dash 'Icecast dashboard is installed' '') -and $all
    }
} else {
    $dsok = Wait-Until 60 { (Invoke-RestMethod "$GrafanaUrl/api/datasources/uid/$DsUid/health" -Headers (Auth-Headers $GrafanaUser $GrafanaPassword $GrafanaToken) -TimeoutSec 8).status -eq 'OK' }
    $all = (Check $dsok 'Your Grafana can query Prometheus' "check that $promUrlForGrafana is reachable from Grafana") -and $all
    $all = (Check ([bool]$openUrl) 'Icecast dashboard imported in your Grafana' '') -and $all
}

Write-Host ''
if ($all) { Say '  ALL GOOD.' Green } else { Say '  Some checks failed (see above). Logs: ' Yellow; Say "  $InstallDir\logs" Yellow }
Write-Host ''
Say "  Dashboard : $openUrl" White
if ($Mode -eq 'local') {
    Say '  Login     : admin' White
    Say "  Password  : $gPass   (also saved in $InstallDir\credentials.txt)" White
}
Say "  Start/stop: $InstallDir\start.bat  /  stop.bat   (open.bat opens the dashboard)" Gray
Say "  Remove    : $InstallDir\uninstall.bat" Gray
Write-Host ''
if (-not $Unattended -and $openUrl) {
    if (AskYes 'Open the dashboard now?' $true '') { Start-Process $openUrl }
    Read-Host 'Press Enter to close' | Out-Null
}
if (-not $all) { exit 2 }
