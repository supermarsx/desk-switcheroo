; Desk Switcheroo NSIS Installer Script
; Requires NSIS 3.x with MUI2

!include "MUI2.nsh"
!include "FileFunc.nsh"

; ============================================================
; General Settings
; ============================================================
Name "Desk Switcheroo"
OutFile "..\build\DeskSwitcheroo_Setup.exe"
InstallDir "$PROGRAMFILES64\DeskSwitcheroo"
InstallDirRegKey HKLM "Software\DeskSwitcheroo" "InstallDir"
RequestExecutionLevel admin
Unicode True

; Version info
!define PRODUCT_NAME "Desk Switcheroo"
!define PRODUCT_PUBLISHER "supermarsx"
!define PRODUCT_WEB_SITE "https://github.com/supermarsx/desk-switcheroo"

; Executable metadata — version can be overridden at compile time:
;   makensis /DVI_VERSION=26.6.0.0 /DPRODUCT_VERSION=26.6 desk_switcheroo.nsi
!ifndef PRODUCT_VERSION
    !define PRODUCT_VERSION "26.6"
!endif
!ifndef VI_VERSION
    !define VI_VERSION "26.6.0.0"
!endif

VIProductVersion "${VI_VERSION}"
VIAddVersionKey "ProductName" "Desk Switcheroo"
VIAddVersionKey "CompanyName" "supermarsx"
VIAddVersionKey "LegalCopyright" "MIT License"
VIAddVersionKey "FileDescription" "Desk Switcheroo Virtual Desktop Switcher"
VIAddVersionKey "FileVersion" "${PRODUCT_VERSION}"
VIAddVersionKey "ProductVersion" "${PRODUCT_VERSION}"
!define PRODUCT_UNINST_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\DeskSwitcheroo"
!define PRODUCT_UNINST_ROOT_KEY "HKLM"

; ============================================================
; MUI Settings
; ============================================================
!define MUI_ABORTWARNING
!define MUI_ICON "..\assets\desk_switcheroo.ico"
!define MUI_UNICON "..\assets\desk_switcheroo.ico"

; Welcome page
!insertmacro MUI_PAGE_WELCOME

; License page
!insertmacro MUI_PAGE_LICENSE "..\license.md"

; Components page
!insertmacro MUI_PAGE_COMPONENTS

; Directory page
!insertmacro MUI_PAGE_DIRECTORY

; Install files page
!insertmacro MUI_PAGE_INSTFILES

; Finish page
!define MUI_FINISHPAGE_RUN "$INSTDIR\DeskSwitcheroo.exe"
!define MUI_FINISHPAGE_RUN_TEXT "Launch Desk Switcheroo"
!insertmacro MUI_PAGE_FINISH

; Uninstaller pages
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES

; Language
!insertmacro MUI_LANGUAGE "English"

; ============================================================
; Installer Sections
; ============================================================

Section "Core Files (required)" SecCore
    SectionIn RO ; Read-only, cannot be deselected

    SetOutPath "$INSTDIR"
    File "..\build\DeskSwitcheroo.exe"
    File "..\build\VirtualDesktopAccessor.dll"
    File "..\build\VERSION"

    ; Write install dir to registry
    WriteRegStr HKLM "Software\DeskSwitcheroo" "InstallDir" "$INSTDIR"

    ; Create uninstaller
    WriteUninstaller "$INSTDIR\Uninstall.exe"

    ; Write uninstall info to registry
    WriteRegStr ${PRODUCT_UNINST_ROOT_KEY} "${PRODUCT_UNINST_KEY}" "DisplayName" "${PRODUCT_NAME}"
    WriteRegStr ${PRODUCT_UNINST_ROOT_KEY} "${PRODUCT_UNINST_KEY}" "UninstallString" "$INSTDIR\Uninstall.exe"
    WriteRegStr ${PRODUCT_UNINST_ROOT_KEY} "${PRODUCT_UNINST_KEY}" "DisplayIcon" "$INSTDIR\DeskSwitcheroo.exe"
    WriteRegStr ${PRODUCT_UNINST_ROOT_KEY} "${PRODUCT_UNINST_KEY}" "Publisher" "${PRODUCT_PUBLISHER}"
    WriteRegStr ${PRODUCT_UNINST_ROOT_KEY} "${PRODUCT_UNINST_KEY}" "URLInfoAbout" "${PRODUCT_WEB_SITE}"

    ; Calculate installed size
    ${GetSize} "$INSTDIR" "/S=0K" $0 $1 $2
    IntFmt $0 "0x%08X" $0
    WriteRegDWORD ${PRODUCT_UNINST_ROOT_KEY} "${PRODUCT_UNINST_KEY}" "EstimatedSize" "$0"

    ; Start Menu shortcuts
    CreateDirectory "$SMPROGRAMS\Desk Switcheroo"
    CreateShortCut "$SMPROGRAMS\Desk Switcheroo\Desk Switcheroo.lnk" "$INSTDIR\DeskSwitcheroo.exe"
    CreateShortCut "$SMPROGRAMS\Desk Switcheroo\Uninstall.lnk" "$INSTDIR\Uninstall.exe"
SectionEnd

Section "Fira Code Fonts" SecFonts
    SetOutPath "$INSTDIR\fonts"
    File /nonfatal /r "..\build\fonts\*.*"
SectionEnd

Section "Desktop Shortcut" SecDesktop
    CreateShortCut "$DESKTOP\Desk Switcheroo.lnk" "$INSTDIR\DeskSwitcheroo.exe"
SectionEnd

Section "Start with Windows" SecAutostart
    WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "DeskSwitcheroo" "$INSTDIR\DeskSwitcheroo.exe"
SectionEnd

; ============================================================
; Section Descriptions
; ============================================================
!insertmacro MUI_FUNCTION_DESCRIPTION_BEGIN
    !insertmacro MUI_DESCRIPTION_TEXT ${SecCore} "Core application files (required)."
    !insertmacro MUI_DESCRIPTION_TEXT ${SecFonts} "Install Fira Code fonts used for the desktop overlay display."
    !insertmacro MUI_DESCRIPTION_TEXT ${SecDesktop} "Create a shortcut on the desktop."
    !insertmacro MUI_DESCRIPTION_TEXT ${SecAutostart} "Automatically start Desk Switcheroo when Windows starts."
!insertmacro MUI_FUNCTION_DESCRIPTION_END

; ============================================================
; Uninstaller Section
; ============================================================
Section "Uninstall"
    ; Refuse to touch a relocated uninstaller or another installation.
    ReadRegStr $0 HKLM "Software\DeskSwitcheroo" "InstallDir"
    StrCmp $0 "" un_owned_error
    StrCmp $0 "$INSTDIR" 0 un_owned_error

    ; Close this copy normally first. Never kill portable or other copies by name.
    ClearErrors
    Delete "$INSTDIR\DeskSwitcheroo.exe"
    IfErrors un_files_error
    Delete "$INSTDIR\VirtualDesktopAccessor.dll"
    IfErrors un_files_error
    Delete "$INSTDIR\VERSION"
    IfErrors un_files_error

    ; Leave fonts and any user-created files alone; remove only empty folders.
    ; Resolve shell links before deleting; a user may have redirected any of them.
    ; Paths are passed via environment, never interpolated into PowerShell code.
    System::Call 'kernel32::SetEnvironmentVariableW(w "DESK_UN_INSTALL", w "$INSTDIR") i.r0'
    StrCmp $0 0 un_skip_links
    System::Call 'kernel32::SetEnvironmentVariableW(w "DESK_UN_MENU", w "$SMPROGRAMS\Desk Switcheroo") i.r0'
    StrCmp $0 0 un_skip_links
    System::Call 'kernel32::SetEnvironmentVariableW(w "DESK_UN_DESKTOP", w "$DESKTOP") i.r0'
    StrCmp $0 0 un_skip_links
    nsExec::ExecToLog `"$SYSDIR\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -NonInteractive -Command "$$ErrorActionPreference='Stop'; $$w=New-Object -ComObject WScript.Shell; function Remove-OwnLink($$p,$$exe) { if ([IO.File]::Exists($$p)) { $$s=$$w.CreateShortcut($$p); if (($$s.TargetPath -ieq [IO.Path]::Combine($$env:DESK_UN_INSTALL,$$exe)) -and [string]::IsNullOrEmpty($$s.Arguments)) { [IO.File]::Delete($$p) } } }; Remove-OwnLink ([IO.Path]::Combine($$env:DESK_UN_MENU,'Desk Switcheroo.lnk')) 'DeskSwitcheroo.exe'; Remove-OwnLink ([IO.Path]::Combine($$env:DESK_UN_MENU,'Uninstall.lnk')) 'Uninstall.exe'; Remove-OwnLink ([IO.Path]::Combine($$env:DESK_UN_DESKTOP,'Desk Switcheroo.lnk')) 'DeskSwitcheroo.exe'"`
    Pop $0
    RMDir "$SMPROGRAMS\Desk Switcheroo"
un_skip_links:

    ; The portable edition uses the same Run value. Remove only our own target.
    ReadRegStr $0 HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "DeskSwitcheroo"
    StrCmp $0 "$INSTDIR\DeskSwitcheroo.exe" un_remove_startup
    StrCmp $0 '$\"$INSTDIR\DeskSwitcheroo.exe$\"' un_remove_startup un_finish

un_remove_startup:
    DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "DeskSwitcheroo"
un_finish:
    DeleteRegValue HKLM "Software\DeskSwitcheroo" "InstallDir"
    DeleteRegKey /ifempty HKLM "Software\DeskSwitcheroo"
    DeleteRegKey ${PRODUCT_UNINST_ROOT_KEY} "${PRODUCT_UNINST_KEY}"
    Delete "$INSTDIR\Uninstall.exe"
    RMDir "$INSTDIR\fonts"
    RMDir "$INSTDIR"
    Return

un_owned_error:
    SetErrorLevel 1
    MessageBox MB_OK|MB_ICONSTOP "This uninstaller does not match the registered Desk Switcheroo installation. No files were removed." /SD IDOK
    Abort
un_files_error:
    SetErrorLevel 1
    MessageBox MB_OK|MB_ICONSTOP "A program file could not be removed. Close Desk Switcheroo normally and try again." /SD IDOK
    Abort
SectionEnd
