@echo off
rem Startet den Datensammler (minimiert) und oeffnet die Statusseite.
rem Ist remote.json eingerichtet, schickt der Sammler den Stand auch an die Online-Seite.
start "Status-Sammler" /min powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0collector.ps1"
start "" "%~dp0public\index.html"
