@echo off
rem Emergency switch: stops Windows from loading the RAMDisk driver, so that Windows starts without the RAMDisk.
rem Works in Windows, in Safe Mode and at the recovery command prompt. It changes nothing else; the image stays as it is.
rem Afterwards, in Windows: Migrate-RamDisk.cmd -Undo
setlocal
set DONE=
reg query HKLM\SYSTEM\CurrentControlSet\Services\RAMDiskVE /v Start >nul 2>&1
if not errorlevel 1 (
  reg add HKLM\SYSTEM\CurrentControlSet\Services\RAMDiskVE /v Start /t REG_DWORD /d 4 /f && set DONE=1
  goto end
)
for %%D in (C D E F G H I J K L M N O P Q R S T U V W Y Z) do if exist "%%D:\Windows\System32\config\SYSTEM" call :offline %%D
:end
if defined DONE (echo RAMDisk driver is OFF. Restart Windows.) else (echo RAMDisk driver not found, or no administrator rights. Nothing was changed.)
if defined DONE (exit /b 0) else (exit /b 1)

:offline
reg load HKLM\RDOFF "%1:\Windows\System32\config\SYSTEM" >nul 2>&1 || goto :eof
for %%S in (ControlSet001 ControlSet002 ControlSet003) do (
  reg query HKLM\RDOFF\%%S\Services\RAMDiskVE /v Start >nul 2>&1 && reg add HKLM\RDOFF\%%S\Services\RAMDiskVE /v Start /t REG_DWORD /d 4 /f >nul && set DONE=1
)
reg unload HKLM\RDOFF >nul
echo Checked Windows on %1:
goto :eof
