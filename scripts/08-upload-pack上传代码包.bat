@echo off
rem ============================================================
rem  08-upload-pack上传代码包.bat —— 上传代码包(zip) / SQL 到服务器
rem ------------------------------------------------------------
rem  做什么：把本地选中的文件上传到服务器：
rem            .zip  → uploadDir（默认 /usr/qgTest/qgTest-upgradePacks）
rem            .sql  → sqlDir  （默认 /usr/qgTest/qgTest-files）
rem  用法：
rem      双击                    弹出文件选择框（可多选 zip / sql）
rem      把文件拖到本 bat 上     直接上传
rem      08-upload-pack上传代码包.bat "D:\x\a.zip" "D:\x\b.sql"
rem  上传时显示进度条和百分比；完成后自动弹窗提示结果（无需按回车）
rem  上传完成后双击 02-server-upgrade低内存升级.bat 升级
rem ============================================================
setlocal
chcp 65001 >nul
set "HERE=%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -STA -File "%HERE%08-upload-pack.ps1" -ConfigPath "%HERE%08-upload-pack.config.json" %*
set "RC=%ERRORLEVEL%"
if not "%RC%"=="0" (
  echo.
  echo [失败] 退出码 %RC%，请看上面的输出
  echo 按任意键继续...
  pause >nul
)
endlocal & exit /b %RC%
