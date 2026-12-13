@echo off
setlocal
if not defined DEVECO_ROOT set "DEVECO_ROOT=C:\Program Files\Huawei\DevEco Studio"
set "DEVECO_SDK_HOME=%DEVECO_ROOT%\sdk"
set "JAVA_HOME=%DEVECO_ROOT%\jbr"
set "PATH=%DEVECO_ROOT%\tools\node;%DEVECO_ROOT%\tools\ohpm\bin;%DEVECO_ROOT%\tools\hvigor\bin;%JAVA_HOME%\bin;%PATH%"
call ohpm.bat install
if errorlevel 1 exit /b 1
call hvigorw.bat --mode module -p module=entry@default -p product=default -p buildMode=debug assembleHap --no-daemon
exit /b %errorlevel%
