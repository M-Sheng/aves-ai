@echo off
setlocal
set "HERE=%~dp0"
set "PYTHONPATH=%HERE%"
if exist "%HERE%..\.venv\Scripts\python.exe" (
  "%HERE%..\.venv\Scripts\python.exe" -m aves_desktop %*
) else (
  python -m aves_desktop %*
)
endlocal
