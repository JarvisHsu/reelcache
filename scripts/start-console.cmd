@echo off
chcp 65001 >nul
cd /d "%~dp0.."
where node >nul 2>nul
if errorlevel 1 (
  echo 未找到 Node.js。请先安装 Node.js 18 LTS 或更新版本：https://nodejs.org/zh-cn/download
  echo 安装完成后重新双击本文件。
  pause
  exit /b 1
)
node web\server.mjs
if errorlevel 1 pause
