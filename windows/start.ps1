$root = $PSScriptRoot
$cfg = @{}
Get-Content "$root\settings.env" | ForEach-Object { if ($_ -match '^([^#=]+)=(.*)$') { $cfg[$matches[1].Trim()] = $matches[2] } }
& "$root\stop.ps1" -Quiet
foreach ($d in 'logs', 'data\prometheus', 'data\grafana\plugins') { New-Item -ItemType Directory -Force "$root\$d" | Out-Null }

$env:ICECAST_URL = $cfg['ICECAST_URL']
$env:ICECAST_ADMIN_USER = $cfg['ICECAST_ADMIN_USER']
$env:ICECAST_ADMIN_PASSWORD = $cfg['ICECAST_ADMIN_PASSWORD']
$env:EXPORTER_PORT = $cfg['EXPORTER_PORT']
$env:EXPORTER_BIND = '127.0.0.1'
$env:PROBE = $cfg['PROBE']
$env:PROBE_MOUNTS = $cfg['PROBE_MOUNTS']

function Launch($exe, $arguments, $name, $wd) {
    $p = @{ FilePath = $exe; WorkingDirectory = $wd; WindowStyle = 'Hidden'; RedirectStandardOutput = "$root\logs\$name.out.log"; RedirectStandardError = "$root\logs\$name.err.log" }
    if ($arguments.Count -gt 0) { $p['ArgumentList'] = $arguments }
    Start-Process @p | Out-Null
}

Launch "$root\icecast-exporter.exe" @() 'exporter' $root
Launch "$root\prometheus\prometheus.exe" @(
    "--config.file=`"$root\prometheus.yml`"",
    "--storage.tsdb.path=`"$root\data\prometheus`"",
    '--storage.tsdb.retention.time=180d',
    "--web.listen-address=$($cfg['PROMETHEUS_BIND']):$($cfg['PROMETHEUS_PORT'])") 'prometheus' "$root\prometheus"

if ($cfg['MODE'] -eq 'local') {
    $env:GF_PATHS_PROVISIONING = "$root\grafana-provisioning"
    $env:GF_PATHS_DATA = "$root\data\grafana"
    $env:GF_PATHS_LOGS = "$root\logs"
    $env:GF_PATHS_PLUGINS = "$root\data\grafana\plugins"
    $env:GF_SERVER_HTTP_ADDR = $cfg['GRAFANA_BIND']
    $env:GF_SERVER_HTTP_PORT = $cfg['GRAFANA_PORT']
    $env:GF_SECURITY_ADMIN_PASSWORD = $cfg['GRAFANA_ADMIN_PASSWORD']
    $env:GF_USERS_ALLOW_SIGN_UP = 'false'
    $env:GF_ANALYTICS_REPORTING_ENABLED = 'false'
    $env:GF_ANALYTICS_CHECK_FOR_UPDATES = 'false'
    $env:GF_SECURITY_COOKIE_SAMESITE = 'strict'
    $env:GF_DASHBOARDS_DEFAULT_HOME_DASHBOARD_PATH = "$root\dashboards\icecast.json"
    Launch "$root\grafana\bin\grafana.exe" @('server', "--homepath=`"$root\grafana`"") 'grafana' "$root\grafana"
}
