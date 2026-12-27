@echo off
setlocal
cd /d "%~dp0"
set "csc=%WINDIR%\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if not exist "%csc%" set "csc=%WINDIR%\Microsoft.NET\Framework\v4.0.30319\csc.exe"
"%csc%" /nologo /codepage:65001 /target:winexe /optimize+ /out:JingQiao.exe /r:System.Windows.Forms.dll /r:System.Drawing.dll Program.cs HidLink.cs TargetScreen.cs Session.cs
exit /b %errorlevel%
