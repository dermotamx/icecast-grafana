$root = $PSScriptRoot
$a = Read-Host "Remove everything in $root (data included)? [y/N]"
if ($a -notmatch '^(y|o)') { exit }
& "$root\stop.ps1"
cmd /c 'schtasks /delete /tn IcecastGrafana /f >nul 2>&1'
Start-Process cmd -ArgumentList "/c timeout /t 3 >nul & rd /s /q `"$root`"" -WindowStyle Hidden
Write-Host 'Removed.'
