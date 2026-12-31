param([switch]$Quiet)
$root = $PSScriptRoot
$n = 0
Get-Process | Where-Object { $_.Path -and $_.Path.StartsWith($root, [StringComparison]::OrdinalIgnoreCase) -and $_.Id -ne $PID } | ForEach-Object {
    Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
    $n++
}
if (-not $Quiet) { Write-Host "Stopped $n process(es)." }
Start-Sleep -Milliseconds 800
