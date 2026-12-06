@echo off
cd /d "%~dp0"
echo Starting the PC screen for EngiNote...
py -c "import dxcam, cv2" 2>nul || (echo First time only: installing what it needs. This takes a minute or two, please wait... & py -m pip install --quiet dxcam opencv-python)
py mirror.py
pause
