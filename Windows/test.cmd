@echo off
setlocal
cd /d "%~dp0"
set "csc=%WINDIR%\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if not exist "%csc%" set "csc=%WINDIR%\Microsoft.NET\Framework\v4.0.30319\csc.exe"
if not exist "..\.build" mkdir "..\.build"
"%csc%" /nologo /codepage:65001 /target:exe /optimize+ /out:..\.build\HelperSessionTests.exe Session.cs ..\Tests\HelperSessionTests.cs
if errorlevel 1 exit /b 1
"..\.build\HelperSessionTests.exe"
if errorlevel 1 exit /b 1
"%csc%" /nologo /codepage:65001 /target:exe /optimize+ /r:System.Drawing.dll /out:..\.build\TargetScreenTests.exe Session.cs TargetScreen.cs ..\Tests\TargetScreenTests.cs
if errorlevel 1 exit /b 1
"..\.build\TargetScreenTests.exe"
exit /b %errorlevel%
