@echo off
for /f "tokens=2 delims==" %%a in ('findstr /b "OPEN_URL=" "%~dp0settings.env"') do start "" "%%a"
