@echo off
setlocal
set LOG=X:\apply-install.log
wpeinit >nul 2>&1
echo === apply-install start %DATE% %TIME% === > %LOG%
rem --- locate install media (volume with sources\install.swm + autounattend.xml)
set M=
for %%d in (C D E F G H I J K L M N O P Q R S T U V W Y Z) do (
  if exist "%%d:\sources\install.swm" if exist "%%d:\autounattend.xml" set M=%%d:
)
if "%M%"=="" (
  for %%d in (C D E F G H I J K L M N O P Q R S T U V W Y Z) do (
    if exist "%%d:\sources\install.swm" set M=%%d:
  )
)
echo media=%M% >> %LOG%
echo media=%M%
if "%M%"=="" goto :fail
if exist "%M%\apply-done.flag" (
  echo === apply-install SKIP - already applied %TIME% === >> %LOG%
  echo === SKIP already applied ===
  wpeutil reboot
  exit /b 0
)
rem --- disk inventory (diagnostics; verify disk 0 is the target before clean)
(echo list disk & echo list volume & echo exit) > X:\dp-info.txt
diskpart /s X:\dp-info.txt >> %LOG% 2>&1
rem --- partition + format target (disk 0 = ahci.0 target; media is disk 1)
(echo select disk 0 & echo clean & echo convert gpt & echo create partition efi size=512 & echo format quick fs=fat32 label=System & echo assign letter=S & echo create partition msr size=16 & echo create partition primary & echo format quick fs=ntfs label=Windows & echo assign letter=W & echo exit) > X:\dp-main.txt
diskpart /s X:\dp-main.txt >> %LOG% 2>&1
echo diskpart done %TIME% >> %LOG%
echo diskpart done %TIME%
if not exist W:\ (
  echo DISKPART_FAILED >> %LOG%
  echo DISKPART_FAILED
  goto :fail
)
copy /y X:\apply-install.log W:\apply-install.log >nul 2>&1
rem --- apply Windows 11 Pro (index 6) from split WIM
set SWM1=%M%\sources\install.swm
set SWM2=%M%\sources\install2.swm
set SWM3=%M%\sources\install3.swm
dism /Apply-Image /ImageFile:%SWM1% /SWMFile:%SWM2% /SWMFile:%SWM3% /Index:6 /ApplyDir:W:\ /LogPath:W:\dism-apply.log
echo dism exit=%ERRORLEVEL% %TIME% >> %LOG%
echo dism exit=%ERRORLEVEL% %TIME%
copy /y X:\apply-install.log W:\apply-install.log >nul 2>&1
rem --- boot files + unattend for specialize/oobeSystem
bcdboot W:\Windows /s S: /f UEFI >> %LOG% 2>&1
echo bcdboot exit=%ERRORLEVEL% >> %LOG%
if not exist W:\Windows\Panther mkdir W:\Windows\Panther
copy /y %M%\autounattend.xml W:\Windows\Panther\unattend.xml >> %LOG% 2>&1
echo === apply-install DONE %TIME% === >> %LOG%
echo === apply-install DONE %TIME% ===
copy /y X:\apply-install.log W:\apply-install.log >nul 2>&1
echo DONE %DATE% %TIME% > X:\apply-status.txt
copy /y X:\apply-status.txt W:\apply-status.txt >nul 2>&1
echo done > %M%\apply-done.flag
wpeutil reboot
exit /b 0
:fail
echo === apply-install FAIL %TIME% === >> %LOG%
echo === apply-install FAIL %TIME% ===
echo FAIL %DATE% %TIME% > X:\apply-status.txt
wpeutil reboot
