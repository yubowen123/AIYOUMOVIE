Unicode true
RequestExecutionLevel user
ManifestDPIAware true
ManifestLongPathAware true
SetCompressor /SOLID lzma

!include "MUI2.nsh"
!include "WinVer.nsh"
!include "x64.nsh"
!include "LogicLib.nsh"

!define INSTALL_DIR "$LOCALAPPDATA\AIYOUMOVIE"
!define UNINSTALL_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\AIYOUMOVIE"

Name "AIYOUMOVIE"
OutFile "${OUTFILE}"
InstallDir "${INSTALL_DIR}"
BrandingText "AIYOUMOVIE ${VERSION}"

Var StageRoot
Var ManifestPath
Var UnexpectedPath
Var SetupMutex
Var CheckedApp

!define MUI_ICON "${BRAND_ICON}"
!define MUI_UNICON "${BRAND_ICON}"
!define MUI_FINISHPAGE_RUN "$INSTDIR\App\AIYOUMOVIE.exe"
!define MUI_ABORTWARNING
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "SimpChinese"
!insertmacro MUI_LANGUAGE "English"

VIProductVersion "${VERSION}.0"
VIAddVersionKey /LANG=2052 "ProductName" "AIYOUMOVIE"
VIAddVersionKey /LANG=2052 "FileDescription" "AIYOUMOVIE 安装程序"
VIAddVersionKey /LANG=2052 "FileVersion" "${VERSION}"
VIAddVersionKey /LANG=2052 "ProductVersion" "${VERSION}"
VIAddVersionKey /LANG=2052 "LegalCopyright" "AIYOU"
VIAddVersionKey /LANG=1033 "ProductName" "AIYOUMOVIE"
VIAddVersionKey /LANG=1033 "FileDescription" "AIYOUMOVIE Setup"
VIAddVersionKey /LANG=1033 "FileVersion" "${VERSION}"
VIAddVersionKey /LANG=1033 "ProductVersion" "${VERSION}"
VIAddVersionKey /LANG=1033 "LegalCopyright" "AIYOU"

LangString unsupported ${LANG_SIMPCHINESE} "此安装包需要 x64 版 Windows 10 或更新版本。"
LangString unsupported ${LANG_ENGLISH} "This installer requires Windows 10 or later on x64."
LangString occupied ${LANG_SIMPCHINESE} "安装目录中已有其他文件，无法安装。"
LangString occupied ${LANG_ENGLISH} "The installation folder already contains other files."
LangString running ${LANG_SIMPCHINESE} "请关闭 AIYOUMOVIE 及其剪辑任务，然后重试。"
LangString running ${LANG_ENGLISH} "Close AIYOUMOVIE and any active editing tasks, then retry."
LangString setupBusy ${LANG_SIMPCHINESE} "AIYOUMOVIE 安装或卸载程序正在运行。"
LangString setupBusy ${LANG_ENGLISH} "AIYOUMOVIE Setup or Uninstall is already running."
LangString mixedFiles ${LANG_SIMPCHINESE} "安装目录中有未归属程序的文件，已保留。请检查：$\r$\n$INSTDIR\App\$UnexpectedPath"
LangString mixedFiles ${LANG_ENGLISH} "An unrecognized file was preserved. Check this path before continuing:$\r$\n$INSTDIR\App\$UnexpectedPath"
LangString stagingFailed ${LANG_SIMPCHINESE} "无法完成安装。旧版应用和本地项目已保留。"
LangString stagingFailed ${LANG_ENGLISH} "Setup could not finish. The previous app and local projects were preserved."
LangString rollbackPending ${LANG_SIMPCHINESE} "上次安装的备份仍在。请关闭 AIYOUMOVIE，然后检查：$\r$\n$INSTDIR\App.previous"
LangString rollbackPending ${LANG_ENGLISH} "The previous app backup is still present. Close AIYOUMOVIE and check:$\r$\n$INSTDIR\App.previous"

LangString logsFailed ${LANG_SIMPCHINESE} "无法保留旧版诊断日志。请关闭 AIYOUMOVIE 后重试。"
LangString logsFailed ${LANG_ENGLISH} "Could not preserve the previous diagnostic log. Close AIYOUMOVIE and retry."

Function CleanupStaging
  SetOutPath "$INSTDIR"
  StrCmp $StageRoot "" done
  RMDir /r "$StageRoot"
  StrCpy $StageRoot ""
  done:
FunctionEnd

!macro InstallGuards prefix
Function ${prefix}AcquireSetupMutex
  System::Call 'kernel32::CreateMutexW(p 0, i 0, w "Local\com.aiyou.movie.setup") p.r0 ?e'
  Pop $1
  StrCpy $SetupMutex $0
  ${If} $SetupMutex == 0
  ${OrIf} $1 == 183
    MessageBox MB_OK|MB_ICONSTOP "$(setupBusy)" /SD IDOK
    SetErrorLevel 5
    Abort
  ${EndIf}
FunctionEnd

Function ${prefix}CheckAppDirectory
  Exch $0
  Push $1
  Push $2
  Push $3
  Push $4
  ClearErrors
  FindFirst $1 $2 "$CheckedApp\$0*"
  IfErrors inaccessible
  next:
    StrCmp $2 "." advance
    StrCmp $2 ".." advance
    System::Call 'kernel32::GetFileAttributesW(w "$CheckedApp\$0$2") i.r3'
    StrCmp $3 -1 unexpected
    IntOp $4 $3 & 0x400 ; Never traverse a junction or symbolic link.
    StrCmp $4 0 0 unexpected
    IntOp $4 $3 & 0x10
    StrCmp $4 0 file
    Push "$0$2\"
    Call ${prefix}CheckAppDirectory
    StrCmp $UnexpectedPath "" advance done
  file:
    ReadINIStr $3 "$ManifestPath" "Files" "$0$2"
    StrCmp $3 "1" advance
    StrCmp "$0$2" "debug.log" advance
    StrCmp "$0$2" "chrome_debug.log" advance
    ; This old bundled Whisper model is handled explicitly by setup.
    !if "${prefix}" == ""
      StrCmp "$0$2" "resources\Speech\ggml-base-q5_1.bin" advance
    !endif
  unexpected:
    StrCpy $UnexpectedPath "$0$2"
    Goto done
  advance:
    ClearErrors
    FindNext $1 $2
    IfErrors done next
  inaccessible:
    StrCpy $UnexpectedPath "$0."
    Goto restore
  done:
    FindClose $1
  restore:
    Pop $4
    Pop $3
    Pop $2
    Pop $1
    Pop $0
FunctionEnd

Function ${prefix}PreserveRuntimeLog
  Exch $0
  Push $1
  Push $2
  IfFileExists "$CheckedApp\$0" 0 done
  ClearErrors
  CreateDirectory "$INSTDIR\InstallerLogs"
  IfErrors failed
  GetTempFileName $1 "$INSTDIR\InstallerLogs"
  IfErrors failed
  System::Call 'kernel32::CopyFileW(w "$CheckedApp\$0", w r1, i 0) i.r2'
  StrCmp $2 0 0 done
  Delete "$1"
  failed:
    MessageBox MB_OK|MB_ICONSTOP "$(logsFailed)" /SD IDOK
    !if "${prefix}" == ""
      Call CleanupStaging
    !endif
    SetErrorLevel 4
    Abort
  done:
    Pop $2
    Pop $1
    Pop $0
FunctionEnd

Function ${prefix}VerifyExistingApp
  StrCpy $CheckedApp "$INSTDIR\App"
  System::Call 'kernel32::GetFileAttributesW(w "$CheckedApp") i.r0'
  StrCmp $0 -1 done
  IntOp $1 $0 & 0x410
  IntCmp $1 0x10 +1 unsafe unsafe
  ClearErrors
  IfFileExists "$INSTDIR\App\AIYOUMOVIE.exe" 0 checkFiles
  ; The running editor locks its executable. Keep it and the active project safe.
  System::Call 'kernel32::CreateFileW(w "$INSTDIR\App\AIYOUMOVIE.exe", i 0x80000000, i 0, p 0, i 3, i 0, p 0) p.r0'
  ${If} $0 == -1
    MessageBox MB_OK|MB_ICONSTOP "$(running)" /SD IDOK
    !if "${prefix}" == ""
      Call CleanupStaging
    !endif
    SetErrorLevel 3
    Abort
  ${EndIf}
  System::Call 'kernel32::CloseHandle(p r0)'
  checkFiles:
    StrCpy $UnexpectedPath ""
    Push ""
    Call ${prefix}CheckAppDirectory
    StrCmp $UnexpectedPath "" done mixed
  unsafe:
    StrCpy $UnexpectedPath "."
  mixed:
    MessageBox MB_OK|MB_ICONSTOP "$(mixedFiles)" /SD IDOK
    !if "${prefix}" == ""
      Call CleanupStaging
    !endif
    SetErrorLevel 6
    Abort
  done:
FunctionEnd
!macroend

!insertmacro InstallGuards ""
!insertmacro InstallGuards "un."

Function .onInit
  SetShellVarContext current
  StrCpy $INSTDIR "${INSTALL_DIR}"
  ${IfNot} ${AtLeastWin10}
  ${OrIfNot} ${IsNativeAMD64}
    MessageBox MB_OK|MB_ICONSTOP "$(unsupported)" /SD IDOK
    SetErrorLevel 1
    Abort
  ${EndIf}
  Call AcquireSetupMutex
  IfFileExists "$INSTDIR\App.previous\*.*" 0 existing
  ReadRegStr $0 HKCU "${UNINSTALL_KEY}" "InstallLocation"
  StrCmp $0 "$INSTDIR" 0 pending
  IfFileExists "$INSTDIR\App\*.*" previousRemainder
  IfFileExists "$INSTDIR\App.previous\AIYOUMOVIE.exe" 0 pending
  ClearErrors
  Rename "$INSTDIR\App.previous" "$INSTDIR\App"
  IfErrors pending existing
  previousRemainder:
    ; The published App has landed. Verify the backup contents before removing a stale copy.
    IfFileExists "$INSTDIR\App\AIYOUMOVIE.exe" 0 pending
    IfFileExists "$INSTDIR\App\resources\app\package.json" 0 pending
    StrCpy $ManifestPath "$INSTDIR\App\install-files.ini"
    IfFileExists "$ManifestPath" 0 pending
    StrCpy $CheckedApp "$INSTDIR\App.previous"
    System::Call 'kernel32::GetFileAttributesW(w "$CheckedApp") i.r0'
    IntOp $1 $0 & 0x410
    IntCmp $1 0x10 +1 pending pending
    StrCpy $UnexpectedPath ""
    Push ""
    Call CheckAppDirectory
    StrCmp $UnexpectedPath "" 0 pending
    Push "debug.log"
    Call PreserveRuntimeLog
    Push "chrome_debug.log"
    Call PreserveRuntimeLog
    ClearErrors
    RMDir /r "$CheckedApp"
    IfErrors pending existing
  pending:
    MessageBox MB_OK|MB_ICONSTOP "$(rollbackPending)" /SD IDOK
    SetErrorLevel 7
    Abort
  existing:
    IfFileExists "$INSTDIR\App\*.*" 0 safe
    ReadRegStr $0 HKCU "${UNINSTALL_KEY}" "InstallLocation"
    StrCmp $0 "$INSTDIR" safe
    MessageBox MB_OK|MB_ICONSTOP "$(occupied)" /SD IDOK
    SetErrorLevel 2
    Abort
  safe:
FunctionEnd

Function .onInstFailed
  Call CleanupStaging
FunctionEnd

Section "AIYOUMOVIE"
  ; Stage and check all application files on the same volume before replacing App.
  ClearErrors
  CreateDirectory "$INSTDIR"
  IfErrors failed
  GetTempFileName $0 "$INSTDIR"
  IfErrors failed
  Delete "$0"
  IfErrors failed
  StrCpy $StageRoot "$0"
  SetOutPath "$StageRoot\App"
  IfErrors failed
  File /r "${PAYLOAD}/*"
  IfErrors failed
  WriteUninstaller "$StageRoot\Uninstall.exe"
  IfErrors failed
  SetOutPath "$INSTDIR"
  StrCpy $ManifestPath "$StageRoot\App\install-files.ini"
  Call VerifyExistingApp
  Push "debug.log"
  Call PreserveRuntimeLog
  Push "chrome_debug.log"
  Call PreserveRuntimeLog

  ; Projects, settings, Agent workspaces, and downloaded components remain under Roaming AppData.
  ; Preserve the old bundled speech model on builds that shipped it.
  IfFileExists "$INSTDIR\App\resources\Speech\ggml-base-q5_1.bin" 0 replace
  IfFileExists "$APPDATA\AIYOUMOVIE\Components\Speech\ggml-base-q5_1.bin" replace
  ClearErrors
  CreateDirectory "$APPDATA\AIYOUMOVIE\Components\Speech"
  CopyFiles /SILENT "$INSTDIR\App\resources\Speech\ggml-base-q5_1.bin" "$APPDATA\AIYOUMOVIE\Components\Speech"
  IfErrors failed

  replace:
    IfFileExists "$INSTDIR\App\*.*" 0 install
    ClearErrors
    Rename "$INSTDIR\App" "$INSTDIR\App.previous"
    IfErrors failed
  install:
    ClearErrors
    Rename "$StageRoot\App" "$INSTDIR\App"
    IfErrors rollback
    ClearErrors
    CopyFiles /SILENT "$StageRoot\Uninstall.exe" "$INSTDIR"
    IfErrors rollbackNewApp
    CreateShortCut "$SMPROGRAMS\AIYOUMOVIE.lnk" "$INSTDIR\App\AIYOUMOVIE.exe"
    WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayName" "AIYOUMOVIE"
    WriteRegStr HKCU "${UNINSTALL_KEY}" "Publisher" "AIYOU"
    WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayVersion" "${VERSION}"
    WriteRegStr HKCU "${UNINSTALL_KEY}" "InstallLocation" "$INSTDIR"
    WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayIcon" "$INSTDIR\App\AIYOUMOVIE.exe"
    WriteRegStr HKCU "${UNINSTALL_KEY}" "UninstallString" '$\"$INSTDIR\Uninstall.exe$\"'
    WriteRegDWORD HKCU "${UNINSTALL_KEY}" "NoModify" 1
    WriteRegDWORD HKCU "${UNINSTALL_KEY}" "NoRepair" 1
    RMDir /r "$INSTDIR\App.previous"
    RMDir /r "$StageRoot"
    StrCpy $StageRoot ""
    Goto done
  rollbackNewApp:
    ClearErrors
    Rename "$INSTDIR\App" "$StageRoot\App"
    IfErrors restoreFailed
  rollback:
    IfFileExists "$INSTDIR\App.previous\*.*" 0 failed
    ClearErrors
    Rename "$INSTDIR\App.previous" "$INSTDIR\App"
    IfErrors restoreFailed
  failed:
    Call CleanupStaging
    MessageBox MB_OK|MB_ICONSTOP "$(stagingFailed)" /SD IDOK
    SetErrorLevel 4
    Abort
  restoreFailed:
    Call CleanupStaging
    MessageBox MB_OK|MB_ICONSTOP "$(rollbackPending)" /SD IDOK
    SetErrorLevel 7
    Abort
  done:
SectionEnd

Section "Uninstall"
  SetShellVarContext current
  StrCmp "$INSTDIR" "${INSTALL_DIR}" 0 removed
  Call un.AcquireSetupMutex
  IfFileExists "$INSTDIR\App.previous\*.*" pending
  StrCpy $ManifestPath "$INSTDIR\App\install-files.ini"
  Call un.VerifyExistingApp
  Push "debug.log"
  Call un.PreserveRuntimeLog
  Push "chrome_debug.log"
  Call un.PreserveRuntimeLog
  ClearErrors
  RMDir /r "$INSTDIR\App"
  IfErrors inUse
  Delete "$SMPROGRAMS\AIYOUMOVIE.lnk"
  DeleteRegKey HKCU "${UNINSTALL_KEY}"
  Delete "$INSTDIR\Uninstall.exe"
  RMDir "$INSTDIR"
  Goto removed
  pending:
    MessageBox MB_OK|MB_ICONSTOP "$(rollbackPending)" /SD IDOK
    SetErrorLevel 7
    Abort
  inUse:
    MessageBox MB_OK|MB_ICONSTOP "$(running)" /SD IDOK
    SetErrorLevel 3
    Abort
  removed:
SectionEnd
