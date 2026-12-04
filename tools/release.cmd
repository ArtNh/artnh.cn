@echo off
REM ============================================================
REM  ARTNH 一键发布 · Windows 包装
REM  用法（在项目根目录）：tools\release.cmd "提交描述"
REM  实际逻辑全在 tools/release.sh，本文件只负责找到 bash
REM ============================================================
setlocal
set "SH=%~dp0release.sh"
where bash >nul 2>&1
if errorlevel 1 (
  echo [ERROR] 找不到 bash。请用 Git Bash 终端打开，或安装 Git for Windows。
  echo         也可以直接运行: bash "%~dp0release.sh" %*
  exit /b 1
)
bash "%SH%" %*
exit /b %ERRORLEVEL%
