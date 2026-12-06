@echo off
cd /d "%~dp0"
py -m pip install --quiet mss pillow zeroconf
py mirror.py
pause
