@echo off
rem VODKA DLSS5 + MFG compat v32 launcher - author: Hua / LingQisui
cd /d "%~dp0"
set LARP_NR_MFG_COMPAT=1
set LARP_SL_REFLEX_SLEEP=1
set LARP_NR_TEMPORAL_BLEND=0.8
set LARP_NR_RATIO_CLAMP=0.01
set LARP_NR_DETAIL_STABILIZE=0.02
set LARP_NR_FREEZE=0
set LARP_NR_MOTION_RELEASE=0.5
echo Starting VODKA DLSS5+MFG compat v32 (dual-zone partition)...
if exist "vodka-launcher.exe" (
  start "" "vodka-launcher.exe"
) else if exist "vodka-continued-launcher.exe" (
  start "" "vodka-continued-launcher.exe"
) else (
  start "" "vodka-compat-v32.exe"
)
