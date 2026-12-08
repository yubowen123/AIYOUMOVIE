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
LangString oldRuntime ${LANG_SIMPCHINESE} "无法清理旧版本的内置组件，请关闭程序后重试。"
LangString oldRuntime ${LANG_ENGLISH} "Could not remove the previous version's bundled components. Close the app and retry."

Function .onInit
  SetShellVarContext current
  StrCpy $INSTDIR "${INSTALL_DIR}"
  ${IfNot} ${AtLeastWin10}
  ${OrIfNot} ${IsNativeAMD64}
    MessageBox MB_OK|MB_ICONSTOP "$(unsupported)" /SD IDOK
    SetErrorLevel 1
    Abort
  ${EndIf}
  IfFileExists "$INSTDIR\App\*.*" 0 safe
  ReadRegStr $0 HKCU "${UNINSTALL_KEY}" "InstallLocation"
  StrCmp $0 "$INSTDIR" safe
  MessageBox MB_OK|MB_ICONSTOP "$(occupied)" /SD IDOK
  SetErrorLevel 2
  Abort
  safe:
FunctionEnd

Section "AIYOUMOVIE"
  ClearErrors
  IfFileExists "$INSTDIR\App\AIYOUMOVIE.exe" 0 copy
  ; Acquire and release a handle allowing no sharing to detect a running editor.
  System::Call 'kernel32::CreateFileW(w "$INSTDIR\App\AIYOUMOVIE.exe", i 0x80000000, i 0, p 0, i 3, i 0, p 0) p.r0'
  ${If} $0 == -1
    MessageBox MB_OK|MB_ICONSTOP "$(running)" /SD IDOK
    SetErrorLevel 3
    Abort
  ${EndIf}
  System::Call 'kernel32::CloseHandle(p r0)'
  ; AppData projects, preferences, Agent workspaces, and downloaded components are retained.
  IfFileExists "$INSTDIR\App\resources\AgentRuntime\*.*" 0 noRuntime
  ClearErrors
  RMDir /r "$INSTDIR\App\resources\AgentRuntime"
  IfErrors runtimeCleanupFailed
  noRuntime:
  IfFileExists "$INSTDIR\App\resources\Speech\ggml-base-q5_1.bin" 0 copy
  IfFileExists "$APPDATA\AIYOUMOVIE\Components\Speech\ggml-base-q5_1.bin" removeOldModel
  CreateDirectory "$APPDATA\AIYOUMOVIE\Components\Speech"
  ClearErrors
  Rename "$INSTDIR\App\resources\Speech\ggml-base-q5_1.bin" "$APPDATA\AIYOUMOVIE\Components\Speech\ggml-base-q5_1.bin"
  IfErrors removeOldModel copy
  removeOldModel:
  ClearErrors
  Delete "$INSTDIR\App\resources\Speech\ggml-base-q5_1.bin"
  IfErrors runtimeCleanupFailed
  copy:
  SetOutPath "$INSTDIR\App"
  File /r "${PAYLOAD}/*"
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  CreateShortCut "$SMPROGRAMS\AIYOUMOVIE.lnk" "$INSTDIR\App\AIYOUMOVIE.exe"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayName" "AIYOUMOVIE"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "Publisher" "AIYOU"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayVersion" "${VERSION}"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "InstallLocation" "$INSTDIR"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayIcon" "$INSTDIR\App\AIYOUMOVIE.exe"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "UninstallString" '$\"$INSTDIR\Uninstall.exe$\"'
  WriteRegDWORD HKCU "${UNINSTALL_KEY}" "NoModify" 1
  WriteRegDWORD HKCU "${UNINSTALL_KEY}" "NoRepair" 1
  Goto done
  runtimeCleanupFailed:
    MessageBox MB_OK|MB_ICONSTOP "$(oldRuntime)" /SD IDOK
    SetErrorLevel 4
    Abort
  done:
SectionEnd

Section "Uninstall"
  SetShellVarContext current
  StrCmp "$INSTDIR" "${INSTALL_DIR}" 0 removed
  ClearErrors
  RMDir /r "$INSTDIR\App"
  IfErrors inUse
  Delete "$SMPROGRAMS\AIYOUMOVIE.lnk"
  DeleteRegKey HKCU "${UNINSTALL_KEY}"
  Delete "$INSTDIR\Uninstall.exe"
  RMDir "$INSTDIR"
  Goto removed
  inUse:
  MessageBox MB_OK|MB_ICONSTOP "$(running)" /SD IDOK
  SetErrorLevel 3
  removed:
SectionEnd
