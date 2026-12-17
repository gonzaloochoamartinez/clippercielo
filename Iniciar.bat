@echo off
cd /d "C:\YouTubeClipper"
start /b cmd /c "timeout /t 2 >nul && start http://localhost:8000"
"C:\Users\Gonzalo Ochoa\AppData\Local\Programs\Python\Python312\python.exe" -m uvicorn app:app --host 0.0.0.0 --port 8000
pause