@echo off
cd /d "%~dp0"
py -m pip install --quiet dxcam opencv-python
py mirror.py
pause
