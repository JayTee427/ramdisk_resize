@echo off
rem Starts the guided RAMDisk migration as administrator. Options are passed on, e.g.  Migrate-RamDisk.cmd -Undo
powershell.exe -NoProfile -Command "Start-Process powershell.exe -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File \"%~dp0Migrate-RamDisk.ps1\" %*'"
