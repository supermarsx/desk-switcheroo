#include <GUIConstantsEx.au3>
#include <WindowsConstants.au3>
#include <WinAPISysWin.au3>
#include <StaticConstants.au3>
#include <TrayConstants.au3>

; ---- Named constants (declared before includes so UDFs can reference them) ----
Global Const $VK_LBUTTON = 0x01
Global Const $VK_RBUTTON = 0x02
Global Const $VK_MBUTTON = 0x04
Global Const $VK_RETURN  = 0x0D
Global Const $VK_ESCAPE  = 0x1B
Global Const $VK_UP      = 0x26
Global Const $VK_DOWN    = 0x28
Global Const $VK_1       = 0x31
Global Const $VK_9       = 0x39
Global Const $VK_KEYDOWN = 0x8000
Global Const $TRIPLE_CLICK_MS = 500
Global Const $QUICK_ACCESS_TIMEOUT = 3000
Global Const $DESKTOP_LIMIT_HARD = 50 ; absolute safety cap

#include "includes\Config.au3"
#include "includes\Lifecycle.au3"
#include "includes\WidgetArrow.au3"
#include "includes\Logger.au3"
#include "includes\Theme.au3"
#include "includes\Labels.au3"
#include "includes\VirtualDesktop.au3"
#include "includes\Wallpaper.au3"
#include "includes\Peek.au3"
#include "includes\ContextMenu.au3"
#include "includes\RenameDialog.au3"
#include "includes\DesktopList.au3"
#include "includes\WindowList.au3"
#include "includes\ConfigDialog.au3"
#include "includes\AboutDialog.au3"
#include "includes\UpdateChecker.au3"
#include "includes\ExplorerMonitor.au3"
#include "includes\TaskbarAutoHide.au3"
#include "includes\i18n.au3"
#include "includes\WindowRules.au3"
#include "includes\SessionRestore.au3"
#include "includes\CLI.au3"
#include "includes\Hooks.au3"
#include "includes\Slideshow.au3"
#include "includes\Profiles.au3"

; ---- App version (read from VERSION file or fallback) ----
Global $APP_VERSION = "dev"
Local $__sVerFile = @ScriptDir & "\VERSION"
If FileExists($__sVerFile) Then
    $APP_VERSION = StringStripWS(FileRead($__sVerFile), 3)
    If $APP_VERSION = "" Then $APP_VERSION = "dev"
EndIf

; ---- Error handling and crash recovery ----
Global $__g_bShuttingDown = False
Global $__g_bPeekWasActive = False
Global $__g_bWasCursorActive = False
Global $__g_oErrorHandler = ObjEvent("AutoIt.Error", "_OnAutoItError")
; Preserve AutoIt's fatal-error code in @exitCode instead of reporting a misleading 0.
Opt("SetExitCode", 1)
OnAutoItExitRegister("_OnExit")

; ---- Early CLI action relay (must run before the singleton kill and before we
; ---- register our own IPC window) ----
; Action commands (--goto, --next, --add-desktop, --rename, --toggle-list, etc.)
; are meant to drive a RUNNING widget. We must relay them over WM_COPYDATA to the
; running instance's IPC window BEFORE two things happen below: (1) the singleton
; block, which would kill the very instance we want to talk to, and (2)
; _CLI_RegisterIPC, which would create a SECOND window sharing the IPC title and
; make the target lookup ambiguous. If a running instance receives the command we
; exit cleanly without ever starting a widget. Query commands (--status etc.) are
; left untouched and handled later after modules initialize.
_CLI_ParseArgs()
Global $__g_bCliActionInvocation = False
Local $__bCliEarlyAutostart = False
Local $__iCliArg
For $__iCliArg = 1 To $CmdLine[0]
    If $CmdLine[$__iCliArg] = "-autostart" Then $__bCliEarlyAutostart = True
Next
If (Not $__bCliEarlyAutostart) And _CLI_HasCommand() And Not _CLI_IsQueryCommand() Then
    $__g_bCliActionInvocation = True
    If _CLI_SendToRunning() Then
        ; Relayed to the running instance — suppress _OnExit's crash-log path and
        ; _Shutdown cleanup (nothing of ours is initialized yet) and exit success.
        $__g_bShuttingDown = True
        Exit 0
    EndIf
    ; No running instance found: fall through to normal init. Because no instance
    ; exists, the singleton block is a no-op, and the action is executed locally at
    ; the CLI dispatch point below (which needs Config/VD/Labels initialized).
EndIf

; ---- Early CLI query path (must run before the singleton kill) ----
; Query commands (--help, --version, --list-desktops, --get-current, --status) are
; read-only. Handle them HERE, before the singleton block, so a query invocation of
; desk_switcheroo never terminates the running widget as a side effect (the reported
; bug). We initialize only the lightweight modules a query needs — no GUI, tray,
; monitors, hotkeys, startup checks or IPC-window registration, and crucially no
; singleton kill. Set the shutting-down flag first so the _OnExit / _Shutdown callbacks
; guard-return cleanly instead of writing a spurious crash log and tearing down
; half-initialized modules.
If _CLI_HasCommand() And _CLI_IsQueryCommand() Then
    $__g_bShuttingDown = True
    _Cfg_Init()
    _i18n_Init(_Cfg_GetLanguage())
    ; Initialize the VirtualDesktopAccessor DLL (read-only calls) so list-desktops /
    ; get-current / status report the ACTUAL desktop count, current index and names
    ; rather than the fallback "1 desktop" the pre-fix code printed (it ran before
    ; _VD_Init). Graceful degradation: if the DLL is missing or fails to load, _VD_Init
    ; returns False and leaves the DLL closed, so _VD_GetCount / _VD_GetCurrent fall back
    ; to 1 exactly as before — the query still prints, it never crashes.
    _VD_Init()
    ; Labels with OS-name sync DISABLED. Passing sync=False sets the INI path so real
    ; labels are read, but skips _Labels_InitialSync's push step, which would IniWrite the
    ; labels file and call _VD_SetName to overwrite OS desktop names. A query must stay
    ; strictly read-only (no OS mutation, no INI writes) per the safety law.
    _Labels_Init(Default, False)
    _CLI_ExecuteLocal()
    Exit
EndIf

; ---- Singleton: kill previous instance on relaunch ----
; Read singleton_enabled directly from INI (before _Cfg_Init)
Local $__sSingletonIni = @ScriptDir & "\desk_switcheroo.ini"
Local $__bSingleton = True
If FileExists($__sSingletonIni) Then
    Local $__sVal = StringLower(IniRead($__sSingletonIni, "General", "singleton_enabled", "true"))
    If $__sVal = "false" Or $__sVal = "0" Then $__bSingleton = False
EndIf
If $__bSingleton And Not $__g_bCliActionInvocation Then
    Local $sMutexName = "DesktopSwitcherMutex_7F3A"
    Local $hMutex = DllCall("kernel32.dll", "handle", "CreateMutexW", "ptr", 0, "bool", True, "wstr", $sMutexName)
    Local $aLastErr = DllCall("kernel32.dll", "dword", "GetLastError")
    If Not @error And IsArray($aLastErr) And $aLastErr[0] = 183 Then
        ; Previous instance running — kill only instances of THIS script (not all AutoIt)
        If @Compiled Then
            ; Compiled: ProcessList(@AutoItExe) only finds our own exe
            Local $aProcs = ProcessList(@AutoItExe)
            Local $p
            For $p = 1 To $aProcs[0][0]
                If $aProcs[$p][1] <> @AutoItPID Then ProcessClose($aProcs[$p][1])
            Next
        Else
            ; Source mode: find AutoIt processes running our specific script
            Local $aProcs = ProcessList("AutoIt3_x64.exe")
            If $aProcs[0][0] = 0 Then $aProcs = ProcessList("AutoIt3.exe")
            Local $p
            For $p = 1 To $aProcs[0][0]
                If $aProcs[$p][1] <> @AutoItPID Then
                    ; Check command line to verify it's running our script
                    Local $sCmdLine = ""
                    Local $oWMI = ObjGet("winmgmts:\\.\root\cimv2")
                    If @error Or Not IsObj($oWMI) Then ContinueLoop
                    Local $aWMI = $oWMI.ExecQuery("SELECT CommandLine FROM Win32_Process WHERE ProcessId=" & $aProcs[$p][1])
                    If @error Or Not IsObj($aWMI) Then ContinueLoop
                    For $oProc In $aWMI
                        $sCmdLine = $oProc.CommandLine
                    Next
                    If StringInStr($sCmdLine, "desktop_switcher.au3") Then ProcessClose($aProcs[$p][1])
                EndIf
            Next
        EndIf
        Sleep(200)
    EndIf
EndIf

; ---- Load bundled fonts ----
_Theme_LoadFonts()

; ---- Initialize config ----
_Cfg_Init()

; ---- Initialize i18n ----
_i18n_Init(_Cfg_GetLanguage())

; ---- Apply theme scheme ----
_Theme_ApplyScheme(_Cfg_GetTheme())

; ---- Tray icon visibility ----
If Not _Cfg_GetTrayIconMode() Then Opt("TrayIconHide", 1)

; ---- Initialize wallpaper management ----
_WP_Init()

; ---- Initialize logging ----
_Log_Init()

; ---- Notify user if config was reset to defaults ----
If _Cfg_DidLoadDefaults() Then
    _Log_Warn("Config was reset to defaults — user notification pending")
    TrayTip(__AppName(), _i18n("Extra.warn_config_defaults", "Config file was unreadable. Using default settings."), 10, 2)
EndIf

; ---- Start explorer crash monitor ----
_EM_Start()

; ---- Start taskbar auto-hide monitor ----
_TAH_Start()

; ---- Start window rules engine ----
_WR_Start()

; ---- Initialize hooks system ----
_Hooks_Init()

; ---- Initialize profiles system ----
_Prof_Init()

; ---- Register CLI/IPC handler ----
_CLI_RegisterIPC()

; ---- Startup checks ----
_RunStartupChecks()

; ---- Log font status ----
If $__g_Theme_bFiraLoaded Then
    _Log_Info("Fira Code font loaded successfully")
Else
    _Log_Warn("Fira Code font not available, falling back to " & $THEME_FONT_MONO_FB)
EndIf

; ---- Parse command-line arguments ----
Global $bAutoStart = False
_CLI_ParseArgs()
If $CmdLine[0] >= 1 Then
    Local $c
    For $c = 1 To $CmdLine[0]
        If $CmdLine[$c] = "-autostart" Then $bAutoStart = True
    Next
EndIf
; Handle CLI commands sent to running instance or execute locally
If _CLI_HasCommand() Then
    If _CLI_IsQueryCommand() Then
        _CLI_ExecuteLocal()
        Exit
    ElseIf Not $bAutoStart Then
        ; Action command that reached this point had NO running instance to relay to
        ; (the early IPC relay above found none). Execute it locally against the OS
        ; and exit — virtual desktops are global, so goto/next/prev/add/remove/rename/
        ; move-window work standalone. GUI-only actions (toggle-list, toggle-slideshow,
        ; load-/save-profile) print a "requires running instance" error and exit non-
        ; zero, since there is no widget to drive. This mirrors query-command handling
        ; and avoids spawning a persistent widget as a side effect of a one-shot action.
        Local $bCliActionOk = _CLI_ExecuteLocal()
        Exit ($bCliActionOk ? 0 : 1)
    EndIf
EndIf

; ---- Initialize modules ----
If Not _VD_Init() Then
    Local $sDllPath = @ScriptDir & "\VirtualDesktopAccessor.dll"
    Local $sDllExists = FileExists($sDllPath) ? _i18n("General.btn_yes", "Yes") : _i18n("General.btn_no", "No")
    Local $sDllSize = FileExists($sDllPath) ? _i18n_Format("Extra.file_size_bytes", "{1} bytes", String(FileGetSize($sDllPath))) : _i18n("Extra.value_na", "N/A")
    Local $sErrDetail = _i18n_Format("Errors.err_dll_msg", _
        "Failed to load VirtualDesktopAccessor.dll." & @CRLF & @CRLF & _
        "Path: {1}" & @CRLF & _
        "File exists: {2}" & @CRLF & _
        "File size: {3}" & @CRLF & @CRLF & _
        "Make sure the DLL is in the same folder as this script.", _
        $sDllPath, $sDllExists, $sDllSize)
    _Log_Error("VirtualDesktopAccessor.dll init failed - path=" & $sDllPath & " exists=" & $sDllExists & " size=" & $sDllSize)
    MsgBox(16, __AppName(), $sErrDetail)
    Exit 1
EndIf
_Labels_Init()
_RD_Init()

; ---- Auto-ensure minimum desktops ----
Local $__iMinDesktops = _Cfg_GetMinDesktops()
If $__iMinDesktops > 0 Then
    Local $__iCurCount = _VD_GetCount()
    If $__iCurCount < $__iMinDesktops Then
        Local $__iCreated = 0
        While _VD_GetCount() < $__iMinDesktops And _VD_GetCount() < _GetDesktopLimit()
            _VD_CreateDesktop()
            $__iCreated += 1
            Sleep(100)
        WEnd
        If $__iCreated > 0 Then
            _Log_Info("Auto-created " & $__iCreated & " desktop(s) to meet minimum of " & $__iMinDesktops)
        EndIf
    EndIf
EndIf

; ---- Globals ----
Global $iDesktop = _VD_GetCurrent()
; Last OS-confirmed desktop index. $iDesktop is advanced OPTIMISTICALLY on nav (so rapid
; relative next/prev chains off a fresh index — see _NavigateTo), which would otherwise
; defeat _RefreshIndex's change-detection; this baseline is written only by _RefreshIndex
; from OS ground truth, so desktop-change side effects (OSD/hooks/prev-tracking) still fire.
Global $__g_iConfirmedDesktop = $iDesktop
Global $iPrevDesktop = 1
Global $gui, $lblNum, $lblName, $lblLeft, $lblRight, $lblColorBar
Global $iTaskbarH, $iTaskbarY
Global $bHoverLeft = False, $bHoverRight = False
Global $iRenameTarget = 0
Global $hMoveWindowTarget = 0   ; last known external foreground window
Global $hLastExternalWindow = 0 ; continuously tracked
Global $__g_hInetDownload = 0   ; background update download handle
Global $__g_sInetTempFile = ""  ; temp file for update check
Global $bDesktopChanged = False
Global $bNamesChanged = False
; Deferred desktop-index refresh: after _VD_GoTo we used to Sleep(50) then _RefreshIndex()
; synchronously at ~18 sites, blocking input on every switch. Instead we arm a pending
; refresh and run it from the main loop once the settle window has elapsed, so a rapid
; second key/scroll is not dropped. The event-driven _WM_DESKTOPCHANGE refresh supersedes it.
Global $__g_bPendingRefresh = False
Global $__g_hPendingRefreshTimer = 0
Global Const $NAV_SETTLE_MS = 50
; Widget arrow press-and-hold state. The SS_NOTIFY labels deliver the ordinary first
; step through GUIGetMsg; raw LMB polling below only owns the delayed repeat steps.
Global $__g_iArrowHoldDirection = 0 ; -1 = previous, +1 = next, 0 = idle
Global $__g_hArrowHoldTimer = 0
Global $__g_hArrowRepeatTimer = 0
Global $__g_bArrowHasRepeated = False
Global $__g_iLastCursorX = -1, $__g_iLastCursorY = -1
Global $__g_hFgTrackTimer = 0
Global $__g_iLastScreenW = @DesktopWidth, $__g_iLastScreenH = @DesktopHeight
Global Const $WM_VD_NOTIFY = 0x04C8 ; WM_USER + 200

; -- Triple-click to edit --
Global $__g_iClickCount = 0
Global $__g_hClickTimer = 0

; -- Widget drag --
Global $__g_bWidgetDragging = False
Global $__g_iWidgetDragOffsetX = 0
Global $__g_bWidgetDragPending = False
Global $__g_iWidgetDragStartX = 0

; -- Quick-access number input --
Global $__g_bQuickAccessActive = False
Global $__g_hQuickAccessTimer = 0

; ---- Tray icon mode globals ----
Global $__g_bTrayMode = False
Global $__g_iTrayToggleList = 0, $__g_iTrayEditLabel = 0
Global $__g_iTrayAddDesktop = 0, $__g_iTrayDelDesktop = 0
Global $__g_iTraySettings = 0, $__g_iTrayAbout = 0, $__g_iTrayQuit = 0
Global $__g_iTraySlideshow = 0

; ---- Slideshow runtime globals ----
; Pending auto-start (armed at startup when slideshow_enabled AND slideshow_autostart)
Global $__g_bSSAutostartPending = False
Global $__g_hSSAutostartTimer = 0
; GetLastInputInfo baseline captured after each own-step switch, for break-on-any-input.
Global $__g_iSSInputBaseline = 0
; Consecutive out-of-range steps (desktop count shrank mid-run); stop when it reaches seq len.
Global $__g_iSSInvalidStreak = 0
Global $__g_hTrayDesktopMenu = 0, $__g_hTrayMoveMenu = 0
Global $__g_aTrayDesktopItems[51], $__g_aTrayMoveItems[51]
Global $__g_iTrayDesktopSubCount = 0, $__g_iTrayMoveSubCount = 0
Global $__g_bForceQuit = False
Global $__g_hTrayClickTimer = 0
Global $__g_bTrayClickPending = False

; ---- Config file watcher global ----
Global $__g_sCfgFileTime = ""

; ---- Auto-update checker global ----
Global $__g_hUpdateTimer = 0
Global $__g_hUpdatePollTimer = 0

; ---- Get taskbar dimensions ----
Local $hTaskbar = WinGetHandle("[CLASS:Shell_TrayWnd]")
Local $aTaskbarPos = WinGetPos($hTaskbar)
$iTaskbarH = $aTaskbarPos[3]
$iTaskbarY = $aTaskbarPos[1]

Local $iTopMargin = 2
Local $iInnerH = $iTaskbarH - $iTopMargin
; Apply custom dimension overrides (0 = use defaults)
Global $__g_iWidgetW = _Cfg_GetWidgetWidth()
If $__g_iWidgetW <= 0 Then $__g_iWidgetW = $THEME_MAIN_WIDTH
Global $__g_iWidgetH = _Cfg_GetWidgetHeight()
If $__g_iWidgetH <= 0 Then $__g_iWidgetH = $iInnerH
Local $iBtnW = $THEME_BTN_WIDTH
Local $iCenterX = $iBtnW
Local $iCenterW = $__g_iWidgetW - (2 * $iBtnW)

; ---- Create main GUI ----
Local $aInitPos = __CalcWidgetXY()
; WS_EX_NOACTIVATE keeps taskbar/other-window clicks from deactivating the widget
; (which used to fire _WM_ACTIVATE -> _ForceTopMost repaint churn / flicker). Input is
; GetAsyncKeyState/MouseGetPos polling and $SS_NOTIFY control clicks, none focus-dependent.
$gui = GUICreate(String($iDesktop), $__g_iWidgetW, $__g_iWidgetH, $aInitPos[0], $aInitPos[1], _
    $WS_POPUP, BitOR($WS_EX_TOPMOST, $WS_EX_TOOLWINDOW, $WS_EX_LAYERED, $WS_EX_NOACTIVATE))
GUISetBkColor($THEME_BG_MAIN)
_WinAPI_SetLayeredWindowAttributes($gui, 0, _Cfg_GetThemeAlphaMain(), $LWA_ALPHA)

; Left arrow
$lblLeft = GUICtrlCreateLabel(ChrW(9664), 0, 0, $iBtnW, $__g_iWidgetH, BitOR($SS_CENTER, $SS_CENTERIMAGE, $SS_NOTIFY))
GUICtrlSetFont($lblLeft, 9, 400, 0, $THEME_FONT_SYMBOL)
GUICtrlSetColor($lblLeft, $THEME_FG_NORMAL)
GUICtrlSetBkColor($lblLeft, $GUI_BKCOLOR_TRANSPARENT)
GUICtrlSetCursor($lblLeft, 0)

; Desktop number
$lblNum = GUICtrlCreateLabel(String($iDesktop), $iCenterX, 2, $iCenterW, $__g_iWidgetH * 0.55, BitOR($SS_CENTER, $SS_CENTERIMAGE, $SS_NOTIFY))
GUICtrlSetFont($lblNum, 13, 700, 0, $THEME_FONT_MAIN)
GUICtrlSetColor($lblNum, $THEME_FG_PRIMARY)
GUICtrlSetBkColor($lblNum, $GUI_BKCOLOR_TRANSPARENT)

; Desktop label
Local $sLabel = _Labels_Load($iDesktop)
$lblName = GUICtrlCreateLabel($sLabel, $iCenterX, $__g_iWidgetH * 0.52, $iCenterW, $__g_iWidgetH * 0.42, BitOR($SS_CENTER, $SS_CENTERIMAGE, $SS_NOTIFY))
GUICtrlSetFont($lblName, 7, 400, 0, $THEME_FONT_MAIN)
GUICtrlSetColor($lblName, $THEME_FG_LABEL)
GUICtrlSetBkColor($lblName, $GUI_BKCOLOR_TRANSPARENT)

; Right arrow
$lblRight = GUICtrlCreateLabel(ChrW(9654), $__g_iWidgetW - $iBtnW, 0, $iBtnW, $__g_iWidgetH, BitOR($SS_CENTER, $SS_CENTERIMAGE, $SS_NOTIFY))
GUICtrlSetFont($lblRight, 9, 400, 0, $THEME_FONT_SYMBOL)
GUICtrlSetColor($lblRight, $THEME_FG_NORMAL)
GUICtrlSetBkColor($lblRight, $GUI_BKCOLOR_TRANSPARENT)
GUICtrlSetCursor($lblRight, 0)
If Not _WidgetArrow_NoCopyInstall($lblLeft, $lblRight) Then _
    _Log_Warn("Widget arrow clipboard guard failed to install")

; Color bar — thin accent at bottom showing the current desktop's color
Local $iBarH = _Cfg_GetWidgetColorBarHeight()
$lblColorBar = GUICtrlCreateLabel("", 0, $__g_iWidgetH - $iBarH, $__g_iWidgetW, $iBarH)
_Theme_ColorBarAttach($lblColorBar, 0, $__g_iWidgetH - $iBarH, $__g_iWidgetW, $iBarH)
_UpdateWidgetColorBar()

; Widget fade-in on startup
If __Theme_ShouldAnimate("widget") Then
    _WinAPI_SetLayeredWindowAttributes($gui, 0, 0, $LWA_ALPHA)
    GUISetState(@SW_SHOW)
    Local $iWStep = _Cfg_GetFadeStep()
    Local $iWSleep = _Cfg_GetFadeSleepMs()
    Local $iWTarget = _Cfg_GetThemeAlphaMain()
    Local $iWS
    For $iWS = 0 To $iWTarget Step $iWStep
        _WinAPI_SetLayeredWindowAttributes($gui, 0, $iWS, $LWA_ALPHA)
        Sleep($iWSleep)
    Next
    _WinAPI_SetLayeredWindowAttributes($gui, 0, $iWTarget, $LWA_ALPHA)
Else
    GUISetState(@SW_SHOW)
EndIf

; Start minimized if autostart flag or config says so
If $bAutoStart Or _Cfg_GetStartMinimized() Then
    GUISetState(@SW_HIDE, $gui)
EndIf

; ---- Register messages ----
GUIRegisterMsg($WM_ACTIVATE, "_WM_ACTIVATE")
GUIRegisterMsg($WM_WINDOWPOSCHANGING, "_WM_POSCHANGING")
GUIRegisterMsg($WM_CTLCOLOREDIT, "_WM_CTLCOLOREDIT_Delegate")

; ---- Register mouse wheel handler if scroll is enabled ----
If _Cfg_GetScrollEnabled() Or _Cfg_GetListScrollEnabled() Then GUIRegisterMsg(0x020A, "_WM_MOUSEWHEEL")

; ---- Event-driven desktop change notification ----
_VD_RegisterNotify($gui, $WM_VD_NOTIFY)
GUIRegisterMsg($WM_VD_NOTIFY, "_WM_DESKTOPCHANGE")

; ---- Register TaskbarCreated message for explorer restart detection ----
Global $__g_iWM_TaskbarCreated = 0
Local $aRegMsg = DllCall("user32.dll", "uint", "RegisterWindowMessageW", "wstr", "TaskbarCreated")
If Not @error And IsArray($aRegMsg) Then
    $__g_iWM_TaskbarCreated = $aRegMsg[0]
    If $__g_iWM_TaskbarCreated <> 0 Then GUIRegisterMsg($__g_iWM_TaskbarCreated, "_WM_TASKBARCREATED")
EndIf

; ---- Periodic tasks (adlib) ----
AdlibRegister("_ForceTopMost", _Cfg_GetTopmostInterval())
AdlibRegister("_AdlibSyncNames", _Cfg_GetNameSyncInterval())
AdlibRegister("_CheckDLLHealth", _Cfg_GetDllCheckInterval())

; ---- Register hotkeys ----
_RegisterHotkeys()

; ---- Bridge the Settings dialog to the main loop (t8-c) ----
; Registers the three string callbacks ConfigDialog.au3 invokes via Call():
;   1. suspend global hotkeys while the hotkey builder popup is open (t8-a),
;   2. resume them on every builder exit path, and
;   3. drive one main-loop frame per Settings iteration so the widget/tray/DL/WL/
;      toasts/slideshow/IPC stay live while Settings is open (async settings).
; Before this line the callbacks are empty strings and every wrapper no-ops, which
; is exactly what headless tests want.
_CD_RegisterMainCallbacks("_UnregisterHotkeys", "_RegisterHotkeys", "_MainTick_FromDialog")
_Log_Info("CD main callbacks registered")

; ---- Tray icon mode (if enabled) ----
If _Cfg_GetTrayIconMode() Then _InitTrayMode()

; ---- Config file watcher (if enabled) ----
If _Cfg_GetConfigWatcherEnabled() Then
    $__g_sCfgFileTime = FileGetTime(_Cfg_GetPath(), 0, 1)
    AdlibRegister("_AdlibConfigWatcher", _Cfg_GetConfigWatcherInterval())
EndIf

; ---- Auto-update checker (if enabled) ----
If _Cfg_GetAutoUpdateEnabled() Then
    AdlibRegister("_UC_AdlibCheck", _Cfg_GetAutoUpdateInterval())
EndIf

; ---- Slideshow auto-start (armed; actual start fires from _SlideshowTick after the
; ---- configured delay, so the widget is fully up first). Master switch gates it. ----
If _Cfg_GetSlideshowEnabled() And _Cfg_GetSlideshowAutostart() Then
    $__g_bSSAutostartPending = True
    $__g_hSSAutostartTimer = TimerInit()
    _Log_Info("Slideshow auto-start armed (delay=" & _Cfg_GetSlideshowAutostartDelay() & "ms)")
EndIf

; ---- Restore persisted window state ----
Local $sStateFile = @ScriptDir & "\desk_switcheroo_state.ini"
If FileExists($sStateFile) Then
    Local $iSavedScroll = Int(IniRead($sStateFile, "State", "scroll_offset", 0))
    If $iSavedScroll > 0 Then _DL_SetScrollOffset($iSavedScroll)
EndIf

; ---- Auto-show pinned desktop list ----
If _Cfg_GetDesktopListPinned() Then
    _DL_Show($iTaskbarY, $iDesktop)
    _Log_Info("Desktop list pinned — auto-showing on startup")
EndIf

; Apply Windows widgets toggle on startup
If _Cfg_GetDisableWinWidgets() Then _ApplyWinWidgetsToggle()

_Log_Info("Startup complete")

; ---- Startup update check (if enabled and enough days have passed) ----
If _Cfg_GetUpdateCheckOnStartup() Then
    Local $sLastCheck = IniRead(_Cfg_GetPath(), "Updates", "_last_check_date", "0")
    Local $iToday = Int(@YEAR & @MON & @MDAY)
    Local $iLast = Int($sLastCheck)
    If $iToday - $iLast >= _Cfg_GetUpdateCheckDays() Then
        _UC_AdlibCheck()
        _Log_Info("Startup update check triggered")
    EndIf
EndIf

; ---- Main loop ----
Global $bRightWasDown = False
Global $bLeftWasDown = False
Global $bMiddleWasDown = False

While 1
    _Theme_CacheFrameState()
    Local $aMsg = GUIGetMsg(1)
    _CheckTrayMessages()
    _ProcessGUIEvents($aMsg[0], $aMsg[1])
    If Not _ProcessMouseInput() Then ContinueLoop
    _ProcessKeyboardInput()
    _ProcessEventFlags()
    _ProcessIPCPending()
    Local $bActive = _ProcessHoverAndVisuals()
    _ProcessTimersAndSleep($bActive)
WEnd

; Name:        _MainTick_FromDialog
; Description: Runs one main-loop frame from inside the Settings message loop so the
;              widget/tray/DL/CM/WL, toasts/OSD/TAH ticks, event flags, slideshow and
;              relayed IPC actions all stay live while Settings is open (async settings,
;              t8 Decision 3 "hybrid option b"). Invoked by ConfigDialog.au3 via
;              Call($__g_CD_sCbMainTick, ...) once per CD loop iteration.
; Parameters:  $msg/$hFrom - the event __CD_MessageLoop just read and did NOT consume
;              (0/0 when idle or CD-owned, so CD control clicks are never double-processed).
; Notes:       Mirrors the While-loop above, minus GUIGetMsg (the CD loop owns the single
;              message read — guard 2) and _CheckTrayMessages placement. GUISwitch back to
;              the CD GUI happens in the CD loop AFTER this returns (guard 3), so phase
;              functions that create/switch GUIs don't break CD hover/cursor info.
Func _MainTick_FromDialog($msg, $hFrom)
    _Theme_CacheFrameState()
    _CheckTrayMessages()
    ; Route the non-CD event exactly once; never feed a CD-owned event to the widget
    ; handlers (guard 12 — double protection over the CD loop's own 0/0 gating).
    If $hFrom <> 0 And (Not _CD_IsVisible() Or $hFrom <> _CD_GetGUI()) Then _ProcessGUIEvents($msg, $hFrom)
    If Not _ProcessMouseInput() Then Return ; preserve main-loop short-circuit order
    _ProcessKeyboardInput()
    _ProcessEventFlags()
    _ProcessIPCPending()
    Local $bActive = _ProcessHoverAndVisuals()
    _ProcessTimersAndSleep($bActive)
EndFunc

; Name:        _ProcessIPCPending
; Description: Consumes a relayed, instance-bound CLI command that __CLI_ProcessIPCCommand
;              queued because it needs the running GUI/main loop (toggle-list,
;              toggle-slideshow, load-/save-profile). Before t8-c nothing drained this
;              queue, so relayed commands silently never executed (t6-b latent find).
;              Runs from BOTH the main loop and _MainTick_FromDialog, so IPC works while
;              Settings is open. Dispatches to the same handlers tray/hotkeys use.
Func _ProcessIPCPending()
    Local $sPending = _CLI_CheckIPCPending()
    If $sPending = "" Then Return
    Local $sArg = _CLI_GetIPCPendingArg()
    Switch _CLI_IPCPendingToken($sPending)
        Case "dl_toggle"
            _Log_Info("IPC: dispatching toggle-list")
            _HK_ToggleList()
        Case "slideshow_toggle"
            _Log_Info("IPC: dispatching toggle-slideshow")
            _HK_ToggleSlideshow()
        Case "profile_load"
            _Log_Info("IPC: dispatching load-profile '" & $sArg & "'")
            If _Prof_LoadProfile($sArg) Then
                _Theme_Toast(_i18n_Format("Extra.toast_profile_loaded", "Profile: {1}", $sArg), Default, Default, 1500, $TOAST_INFO)
                _RefreshIndex()
            EndIf
        Case "profile_save"
            _Log_Info("IPC: dispatching save-profile '" & $sArg & "'")
            _Prof_SaveProfile($sArg)
        Case Else
            _Log_Warn("IPC: unknown pending action '" & $sPending & "' ignored")
    EndSwitch
EndFunc

; Name:        _ProcessGUIEvents
; Description: Handles GUI messages from all windows (widget, menus, dialogs, color picker)
; Parameters:  $msg - GUI message, $hFrom - source GUI handle
Func _ProcessGUIEvents($msg, $hFrom)
    ; Main GUI events
    If $hFrom = $gui Then
        ; Clicking the widget body breaks an active slideshow (arrow navigation does
        ; the same inside __WidgetArrowNavigate, including repeated hold steps).
        If $msg = $lblNum Or $msg = $lblName Then _Slideshow_Break("widget_click")
        Switch $msg
            Case $GUI_EVENT_CLOSE
                _Shutdown()
            Case $lblLeft
                __WidgetArrowNavigate(-1)
            Case $lblRight
                __WidgetArrowNavigate(1)
            Case $lblNum, $lblName
                If _Cfg_GetQuickAccessEnabled() And $msg = $lblNum And $__g_iClickCount >= 2 Then
                    _Log_Debug("Click: quick-access mode activated")
                    _QuickAccess_Show()
                ElseIf _DL_IsPinned() Then
                    ; Pinned: do nothing — list stays open permanently
                    _Log_Debug("Click: widget number — list is pinned, ignoring")
                ElseIf _DL_IsVisible() Then
                    _Log_Debug("Click: widget number — closing desktop list")
                    _DL_Destroy()
                Else
                    _Log_Debug("Click: widget number — opening desktop list")
                    _DL_ShowTemp($iTaskbarY, $iDesktop)
                EndIf
        EndSwitch
    EndIf

    ; Context menu events
    If _CM_IsVisible() And $hFrom = _CM_GetGUI() Then
        Local $sAction = _CM_HandleClick($msg)
        If $sAction <> "" Then _Log_Debug("Context menu: " & $sAction)
        Switch $sAction
            Case "edit"
                _CM_Destroy()
                $iRenameTarget = $iDesktop
                _RD_Show($iDesktop, $iTaskbarY)
            Case "set_color"
                _DL_ColorPickerShow($iDesktop, _CM_GetGUI(), _CM_GetSetColorID())
            Case "toggle_list"
                _CM_Destroy()
                _DL_SetPinned(Not _DL_IsPinned(), $iTaskbarY, $iDesktop)
            Case "add"
                _CM_Destroy()
                _DoCreateDesktop()
            Case "delete"
                _CM_Destroy()
                _DoDeleteDesktop($iDesktop)
            Case "pin_window"
                _CM_Destroy()
                Local $hFg = WinGetHandle("[ACTIVE]")
                If $hFg <> 0 Then _VD_PinWindow($hFg)
            Case "window_list"
                _CM_Destroy()
                _WL_Toggle($iDesktop)
            Case "gather"
                _CM_Destroy()
                _GatherWindowsToCurrentDesktop()
            Case "settings"
                _CM_Destroy()
                _CD_Show()
            Case "about"
                _CM_Destroy()
                _ShowAbout()
            Case "slideshow"
                _CM_Destroy()
                _Slideshow_Toggle()
            Case "crash"
                _CM_Destroy()
                ; Intentional crash for testing — user picks crash type
                __TriggerTestCrash()
            Case "quit"
                _Shutdown()
        EndSwitch
    EndIf

    ; Desktop list events
    If _DL_IsVisible() And $hFrom = _DL_GetGUI() Then
        Local $iTarget = _DL_HandleClick($msg)
        If $iTarget = -1 Then
            ; Scroll up arrow clicked
            _DL_ScrollUp($iTaskbarY, $iDesktop)
        ElseIf $iTarget = -2 Then
            ; Scroll down arrow clicked
            _DL_ScrollDown($iTaskbarY, $iDesktop)
        ElseIf $iTarget > 0 Then
            _Log_Debug("Click: desktop list item " & $iTarget & " — switching")
            _DL_CtxDestroy()
            _NavigateTo($iTarget)
        EndIf
    EndIf

    ; Desktop list context menu events
    If _DL_CtxIsVisible() And $hFrom = _DL_CtxGetGUI() Then
        Local $sDLAction = _DL_CtxHandleClick($msg)
        Local $iCtxTarget = _DL_CtxGetTarget()
        If $sDLAction <> "" Then _Log_Debug("List context menu: " & $sDLAction & " (target=" & $iCtxTarget & ")")
        Switch $sDLAction
            Case "switch"
                _DL_CtxDestroy()
                _NavigateTo($iCtxTarget)
            Case "rename"
                _DL_CtxDestroy()
                $iRenameTarget = $iCtxTarget
                _RD_Show($iCtxTarget, $iTaskbarY)
            Case "peek"
                _DL_CtxDestroy()
                _Peek_Start($iCtxTarget)
            Case "set_color"
                _DL_ColorPickerShow($iCtxTarget)
            Case "move_menu"
                ; Clickable "Move Here" (Decision 5): when move_here_click_enabled is on,
                ; a click moves the active window straight to the row's desktop, reusing the
                ; same primitive as the submenu's "move_window". Default OFF re-shows the
                ; submenu (unchanged). Hover still auto-opens the submenu in both modes.
                If _DL_MoveHereClickAction(_Cfg_GetMoveHereClickEnabled()) = "move_direct" Then
                    _DL_CtxDestroy()
                    _MoveTrackedWindowToDesktop($iCtxTarget)
                Else
                    _DL_MoveMenuShow($iCtxTarget)
                EndIf
            Case "add"
                _DL_CtxDestroy()
                _DoCreateDesktop()
            Case "delete"
                _DL_CtxDestroy()
                _DoDeleteDesktop($iCtxTarget)
        EndSwitch
    EndIf

    ; Move submenu events
    If _DL_MoveMenuIsVisible() And $hFrom = _DL_MoveMenuGetGUI() Then
        Local $sMoveAction = _DL_MoveMenuHandleClick($msg)
        Local $iMoveTarget = _DL_CtxGetTarget()
        If $iMoveTarget = 0 Then $iMoveTarget = _DL_MoveMenuGetTarget()
        If $sMoveAction <> "" Then _Log_Debug("List move submenu: " & $sMoveAction & " (target=" & $iMoveTarget & ")")
        Switch $sMoveAction
            Case "move_window"
                _DL_CtxDestroy()
                _MoveTrackedWindowToDesktop($iMoveTarget)
            Case "move_all_current"
                _DL_CtxDestroy()
                _MoveCurrentDesktopWindowsToDesktop($iMoveTarget)
        EndSwitch
    EndIf

    ; Color picker events
    If _DL_ColorPickerIsVisible() And $hFrom = _DL_ColorPickerGetGUI() Then
        Local $vColorResult = _DL_ColorPickerHandleClick($msg)
        If $vColorResult <> "" Then
            Local $iColorTarget = _DL_ColorPickerGetTarget()
            If $vColorResult = "none" Then
                ; Clear color — set to 0 (transparent/disabled for this desktop)
                _Cfg_SetDesktopColor($iColorTarget, 0)
                _Cfg_SetDesktopColorsEnabled(True)
                _Cfg_Save(True) ; force: unset must never be debounce-dropped
            ElseIf $vColorResult = "custom" Then
                Local $iCustomColor = _DL_ColorPickerCustomDialog()
                If $iCustomColor >= 0 Then
                    _Cfg_SetDesktopColor($iColorTarget, $iCustomColor)
                    _Cfg_SetDesktopColorsEnabled(True)
                    _Cfg_Save(True) ; force: deliberate color pick must land
                EndIf
            Else
                _Cfg_SetDesktopColor($iColorTarget, Int($vColorResult))
                _Cfg_SetDesktopColorsEnabled(True)
                _Cfg_Save(True) ; force: deliberate color pick must land
            EndIf
            ; Repaint the widget accent bar immediately (animated) so the new
            ; color shows without waiting for the next desktop switch.
            _UpdateWidgetColorBar(True)
            _DL_ColorPickerDestroy()
            _DL_CtxDestroy()
            _CM_Destroy()
            ; Refresh the list in place ONLY if it is already open, so setting a
            ; color from the widget context menu doesn't force-open/flash the list.
            ; In-place swatch recolor (no destroy/recreate, no fade) avoids the visible
            ; flash the old rebuild caused for a single-swatch change.
            If _DL_IsVisible() Then _DL_RefreshColors()
        EndIf
    EndIf

    ; Window list events
    If _WL_IsVisible() And $hFrom = _WL_GetGUI() Then
        Local $hClickedWnd = _WL_HandleClick($msg)
        If $hClickedWnd <> 0 Then
            ; Single click on a window item — activate it
            WinActivate($hClickedWnd)
        EndIf
    EndIf

    ; Window list context menu events
    If _WL_CtxIsVisible() And $hFrom = _WL_CtxGetGUI() Then
        Local $sWLAction = _WL_CtxHandleClick($msg)
        Local $hWLTarget = _WL_GetCtxTarget()
        If $sWLAction <> "" Then _Log_Debug("WindowList ctx: " & $sWLAction)
        Switch $sWLAction
            Case "pin"
                If _Cfg_GetPinningEnabled() Then
                    Local $bWasPinnedWL = _VD_IsPinnedWindow($hWLTarget)
                    _VD_TogglePinWindow($hWLTarget)
                    If _Cfg_GetNotificationsEnabled() And Not $bWasPinnedWL And _Cfg_GetNotifyWindowPinned() Then
                        _Theme_Toast(_i18n("Toasts.toast_window_pinned", "Window pinned to all desktops"), Default, Default, 1500, $TOAST_INFO)
                    ElseIf _Cfg_GetNotificationsEnabled() And $bWasPinnedWL And _Cfg_GetNotifyWindowUnpinned() Then
                        _Theme_Toast(_i18n("Toasts.toast_window_unpinned", "Window unpinned"), Default, Default, 1500, $TOAST_INFO)
                    EndIf
                    _WL_Refresh($iDesktop)
                EndIf
            Case "goto"
                Local $iWinDesk = _VD_GetWindowDesktopNumber($hWLTarget)
                If $iWinDesk > 0 And $iWinDesk <> $iDesktop Then
                    _NavigateTo($iWinDesk)
                EndIf
            Case "pull"
                _VD_MoveWindowToDesktop($hWLTarget, $iDesktop)
                If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyWindowMoved() Then _Theme_Toast(_i18n_Format("Toasts.toast_window_sent", "Window sent to Desktop {1}", $iDesktop), Default, Default, 1500, $TOAST_INFO)
                _WL_Refresh($iDesktop)
            Case "minimize"
                WinSetState($hWLTarget, "", @SW_MINIMIZE)
            Case "maximize"
                WinSetState($hWLTarget, "", @SW_MAXIMIZE)
            Case "restore"
                WinSetState($hWLTarget, "", @SW_RESTORE)
            Case "toggle_topmost"
                ; Best-effort: SetWindowPos silently fails on elevated windows (UIPI).
                ; _WL_ToggleAlwaysOnTop verifies the ex-style actually changed and
                ; reports "failed" when it didn't, so the toast stays honest.
                Local $sTopmostResult = _WL_ToggleAlwaysOnTop($hWLTarget)
                If _Cfg_GetNotificationsEnabled() Then
                    Switch $sTopmostResult
                        Case "set"
                            _Theme_Toast(_i18n("Toasts.toast_window_always_on_top", "Window set always on top"), Default, Default, 1500, $TOAST_INFO)
                        Case "removed"
                            _Theme_Toast(_i18n("Toasts.toast_window_not_always_on_top", "Window no longer always on top"), Default, Default, 1500, $TOAST_INFO)
                        Case "failed"
                            _Theme_Toast(_i18n("Toasts.toast_window_topmost_failed", "Cannot change an elevated window"), Default, Default, 2000, $TOAST_WARNING)
                    EndSwitch
                EndIf
            Case "close"
                WinClose($hWLTarget)
                Sleep(200)
                _WL_Refresh($iDesktop)
            Case "pin_app"
                If _Cfg_GetPinningEnabled() Then
                    Local $bWasAppPinned = _VD_IsPinnedApp($hWLTarget)
                    If $bWasAppPinned Then
                        _VD_UnpinApp($hWLTarget)
                    Else
                        _VD_PinApp($hWLTarget)
                    EndIf
                    If _Cfg_GetNotificationsEnabled() And Not $bWasAppPinned And _Cfg_GetNotifyWindowPinned() Then
                        _Theme_Toast(_i18n("Toasts.toast_app_pinned", "App pinned to all desktops"), Default, Default, 1500, $TOAST_INFO)
                    ElseIf _Cfg_GetNotificationsEnabled() And $bWasAppPinned And _Cfg_GetNotifyWindowUnpinned() Then
                        _Theme_Toast(_i18n("Toasts.toast_app_unpinned", "App unpinned"), Default, Default, 1500, $TOAST_INFO)
                    EndIf
                    _WL_Refresh($iDesktop)
                EndIf
        EndSwitch
        If $sWLAction <> "" Then _WL_CtxDestroy()
    EndIf

    ; Window list send-to submenu events
    If _WL_SendToIsVisible() And $hFrom = _WL_SendToGetGUI() Then
        Local $sSendAction = _WL_SendToHandleClick($msg)
        Local $hSendTarget = _WL_GetCtxTarget()
        If $sSendAction <> "" Then
            _Log_Debug("WindowList send-to: " & $sSendAction)
            Switch $sSendAction
                Case "send_next"
                    Local $iWLNext = $iDesktop + 1
                    If $iWLNext > _VD_GetCount() And _Cfg_GetWrapNavigation() Then $iWLNext = 1
                    If $iWLNext >= 1 And $iWLNext <= _VD_GetCount() Then
                        _VD_MoveWindowToDesktop($hSendTarget, $iWLNext)
                        If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyWindowMoved() Then _Theme_Toast(_i18n_Format("Toasts.toast_window_sent", "Window sent to Desktop {1}", $iWLNext), Default, Default, 1500, $TOAST_INFO)
                        _WL_Refresh($iDesktop)
                    EndIf
                Case "send_prev"
                    Local $iWLPrev = $iDesktop - 1
                    If $iWLPrev < 1 And _Cfg_GetWrapNavigation() Then $iWLPrev = _VD_GetCount()
                    If $iWLPrev >= 1 And $iWLPrev <= _VD_GetCount() Then
                        _VD_MoveWindowToDesktop($hSendTarget, $iWLPrev)
                        If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyWindowMoved() Then _Theme_Toast(_i18n_Format("Toasts.toast_window_sent", "Window sent to Desktop {1}", $iWLPrev), Default, Default, 1500, $TOAST_INFO)
                        _WL_Refresh($iDesktop)
                    EndIf
                Case "send_new"
                    Local $iWLNew = _DoCreateDesktop()
                    If $iWLNew > 0 Then
                        _VD_MoveWindowToDesktop($hSendTarget, $iWLNew)
                        If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyWindowMoved() Then _Theme_Toast(_i18n_Format("Toasts.toast_window_sent", "Window sent to Desktop {1}", $iWLNew), Default, Default, 1500, $TOAST_INFO)
                        _WL_Refresh($iDesktop)
                    EndIf
                Case Else
                    If StringLeft($sSendAction, 8) = "send_to:" Then
                        Local $iTargetDesk = Int(StringMid($sSendAction, 9))
                        If $iTargetDesk >= 1 And $iTargetDesk <= _VD_GetCount() Then
                            _VD_MoveWindowToDesktop($hSendTarget, $iTargetDesk)
                            If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyWindowMoved() Then
                                _Theme_Toast(_i18n_Format("Toasts.toast_window_sent", "Window sent to Desktop {1}", $iTargetDesk), Default, Default, 1500, $TOAST_INFO)
                            EndIf
                            _WL_Refresh($iDesktop)
                        EndIf
                    EndIf
            EndSwitch
            _WL_CtxDestroy()
        EndIf
    EndIf

    ; Window list title-bar context menu events (Pin/Unpin, Refresh, Close)
    If _WL_TitleCtxIsVisible() And $hFrom = _WL_TitleCtxGetGUI() Then
        Local $sWLTitleAction = _WL_TitleCtxHandleClick($msg)
        If $sWLTitleAction <> "" Then
            _Log_Debug("WindowList title ctx: " & $sWLTitleAction)
            Switch $sWLTitleAction
                Case "pin", "unpin"
                    Local $bWLPinNow = ($sWLTitleAction = "pin")
                    _Cfg_SetWindowListPinned($bWLPinNow)
                    _Cfg_Save()
                    If _Cfg_GetNotificationsEnabled() Then
                        If $bWLPinNow Then
                            _Theme_Toast(_i18n("Toasts.toast_wl_pinned", "Window list pinned"), Default, Default, 1500, $TOAST_INFO)
                        Else
                            _Theme_Toast(_i18n("Toasts.toast_wl_unpinned", "Window list unpinned"), Default, Default, 1500, $TOAST_INFO)
                        EndIf
                    EndIf
                Case "refresh"
                    _WL_Refresh($iDesktop)
                Case "min_all"
                    Local $iMinAll = _WL_MinimizeAll()
                    _WL_Refresh($iDesktop)
                    If _Cfg_GetNotificationsEnabled() Then
                        _Theme_Toast(_i18n_Format("Toasts.toast_windows_minimized_all", "{1} windows minimized", $iMinAll), Default, Default, 1500, $TOAST_INFO)
                    EndIf
                Case "max_all"
                    Local $iMaxAll = _WL_MaximizeAll()
                    _WL_Refresh($iDesktop)
                    If _Cfg_GetNotificationsEnabled() Then
                        _Theme_Toast(_i18n_Format("Toasts.toast_windows_maximized_all", "{1} windows maximized", $iMaxAll), Default, Default, 1500, $TOAST_INFO)
                    EndIf
                Case "close_all"
                    ; Destructive: reuse the delete-desktop confirm precedent, gated on
                    ; the same "confirm destructive actions" preference. Graceful closes
                    ; (WM_CLOSE) let apps still prompt to save.
                    Local $bDoCloseAll = True
                    If _Cfg_GetConfirmDelete() Then
                        $bDoCloseAll = _Theme_Confirm(_i18n("Dialogs.confirm_close_all_title", "Close All Windows?"), _
                            _i18n("Dialogs.confirm_close_all_msg", "All windows listed on this desktop will be closed. Unsaved work may be lost."))
                    EndIf
                    If $bDoCloseAll Then
                        Local $iCloseAll = _WL_CloseAll()
                        _WL_Refresh($iDesktop)
                        If _Cfg_GetNotificationsEnabled() Then
                            _Theme_Toast(_i18n_Format("Toasts.toast_windows_closed_all", "{1} windows closed", $iCloseAll), Default, Default, 1500, $TOAST_INFO)
                        EndIf
                    EndIf
                Case "close"
                    _WL_Destroy()
            EndSwitch
            ; _WL_Destroy already cascades the title menu; guard against a double-destroy
            If _WL_TitleCtxIsVisible() Then _WL_TitleCtxDestroy()
        EndIf
    EndIf

    ; Window list "Send All to Desktop" submenu events
    If _WL_SendAllIsVisible() And $hFrom = _WL_SendAllGetGUI() Then
        Local $sSendAllAction = _WL_SendAllHandleClick($msg)
        If $sSendAllAction <> "" Then
            _Log_Debug("WindowList send-all: " & $sSendAllAction)
            Local $iAllTarget = 0
            Switch $sSendAllAction
                Case "send_all_next"
                    $iAllTarget = $iDesktop + 1
                    If $iAllTarget > _VD_GetCount() And _Cfg_GetWrapNavigation() Then $iAllTarget = 1
                    If $iAllTarget < 1 Or $iAllTarget > _VD_GetCount() Then $iAllTarget = 0
                Case "send_all_prev"
                    $iAllTarget = $iDesktop - 1
                    If $iAllTarget < 1 And _Cfg_GetWrapNavigation() Then $iAllTarget = _VD_GetCount()
                    If $iAllTarget < 1 Or $iAllTarget > _VD_GetCount() Then $iAllTarget = 0
                Case "send_all_new"
                    $iAllTarget = _DoCreateDesktop()
                Case Else
                    If StringLeft($sSendAllAction, 12) = "send_all_to:" Then
                        $iAllTarget = Int(StringMid($sSendAllAction, 13))
                        If $iAllTarget < 1 Or $iAllTarget > _VD_GetCount() Then $iAllTarget = 0
                    EndIf
            EndSwitch
            If $iAllTarget >= 1 Then
                Local $iAllMoved = _WL_SendAllToDesktop($iAllTarget)
                _WL_Refresh($iDesktop)
                If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyWindowMoved() Then
                    _Theme_Toast(_i18n_Format("Toasts.toast_windows_sent_all", "{1} windows sent to Desktop {2}", $iAllMoved, $iAllTarget), Default, Default, 1500, $TOAST_INFO)
                EndIf
            EndIf
            _WL_TitleCtxDestroy()
        EndIf
    EndIf

    ; Rename dialog events
    If _RD_IsVisible() And $hFrom = _RD_GetGUI() Then
        Local $sRDAction = _RD_HandleEvent($msg)
        Switch $sRDAction
            Case "close", "cancel"
                _RD_SetCancelled()
                _RD_Destroy()
            Case "submit"
                If Not $__g_RD_bCancelled Then
                    Local $sNewLabel = _RD_Submit($iRenameTarget)
                    If $iRenameTarget = $iDesktop Then
                        GUICtrlSetData($lblName, $sNewLabel)
                    EndIf
                    _DL_UpdateItemText($iRenameTarget, $sNewLabel)
                EndIf
        EndSwitch
    EndIf

    ; Key handling for rename dialog
    If _RD_IsVisible() Then
        Local $sKey = _RD_CheckKeys()
        Switch $sKey
            Case "submit"
                If Not $__g_RD_bCancelled Then
                    Local $sNewLabel2 = _RD_Submit($iRenameTarget)
                    If $iRenameTarget = $iDesktop Then
                        GUICtrlSetData($lblName, $sNewLabel2)
                    EndIf
                    _DL_UpdateItemText($iRenameTarget, $sNewLabel2)
                EndIf
            Case "cancel"
                _RD_SetCancelled()
                _RD_Destroy()
        EndSwitch
    EndIf
EndFunc

; Name:        _ProcessMouseInput
; Description: Handles raw mouse button state for right-click, middle-click, left-click/drag
; Return:      False if the main loop should ContinueLoop, True otherwise
Func _ProcessMouseInput()
    ; Right-click detection
    Local $rBtn = DllCall("user32.dll", "short", "GetAsyncKeyState", "int", $VK_RBUTTON)
    If @error Or Not IsArray($rBtn) Then Return False
    Local $bRightDown = (BitAND($rBtn[0], $VK_KEYDOWN) <> 0)

    If $bRightWasDown And Not $bRightDown Then
        ; Right-click during drag -> cancel drag
        If _DL_IsDragging() Then
            _DL_DragCancel($iDesktop)
        Else
            Local $aWinPos = WinGetPos($gui)

            ; Right-click over main widget -> toggle widget context menu
            If $__g_Theme_iCachedCursorX >= $aWinPos[0] And $__g_Theme_iCachedCursorX < $aWinPos[0] + $aWinPos[2] And _
               $__g_Theme_iCachedCursorY >= $aWinPos[1] And $__g_Theme_iCachedCursorY < $aWinPos[1] + $aWinPos[3] Then
                _DL_CtxDestroy()
                If _CM_IsVisible() Then
                    _Log_Debug("Click: right-click — closing context menu")
                    _CM_Destroy()
                Else
                    _Log_Debug("Click: right-click — opening context menu")
                    _CM_Show($iTaskbarY, _DL_IsVisible())
                EndIf

            ; Right-click over desktop list -> show per-item context menu
            ElseIf _DL_IsVisible() And _Theme_IsCursorOverWindow(_DL_GetGUI()) Then
                _CM_Destroy()
                Local $iRightClickRow = _DL_GetItemAtPos()
                If $iRightClickRow > 0 Then
                    If _DL_CtxIsVisible() Then
                        _DL_CtxDestroy()
                    Else
                        ; Use last tracked external window for Move Window Here
                        $hMoveWindowTarget = $hLastExternalWindow
                        _DL_CtxShow($iRightClickRow)
                    EndIf
                EndIf

            ; Right-click over window list -> title-bar menu (title area) or per-row menu
            ElseIf _WL_IsVisible() And _Theme_IsCursorOverWindow(_WL_GetGUI()) Then
                _CM_Destroy()
                _DL_CtxDestroy()
                If _WL_IsOverTitleBar() Then
                    ; Title bar -> Pin/Refresh/Send All/Close menu (mutually exclusive with row menu, handled in WindowList)
                    If _WL_TitleCtxIsVisible() Then
                        _WL_TitleCtxDestroy()
                    Else
                        _WL_TitleCtxShow()
                    EndIf
                Else
                    Local $hRightClickWnd = _WL_GetItemAtPos()
                    If $hRightClickWnd <> 0 Then
                        If _WL_CtxIsVisible() Then
                            _WL_CtxDestroy()
                        Else
                            _WL_CtxShow($hRightClickWnd)
                        EndIf
                    EndIf
                EndIf

            Else
                If _CM_IsVisible() Then _CM_Destroy()
                If _DL_CtxIsVisible() Then _DL_CtxDestroy()
            EndIf
        EndIf
    EndIf
    $bRightWasDown = $bRightDown

    ; Middle-click detection
    Local $mBtn = DllCall("user32.dll", "short", "GetAsyncKeyState", "int", $VK_MBUTTON)
    If @error Or Not IsArray($mBtn) Then Return False
    Local $bMiddleDown = (BitAND($mBtn[0], $VK_KEYDOWN) <> 0)

    If $bMiddleWasDown And Not $bMiddleDown Then
        If _Cfg_GetMiddleClickDelete() And _DL_IsVisible() And _Theme_IsCursorOverWindow(_DL_GetGUI()) Then
            Local $iMiddleClickRow = _DL_GetItemAtPos()
            If $iMiddleClickRow > 0 Then _DoDeleteDesktop($iMiddleClickRow)
        EndIf
    EndIf
    $bMiddleWasDown = $bMiddleDown

    ; Left-click drag detection for desktop list + triple-click + widget drag
    Local $lBtn = DllCall("user32.dll", "short", "GetAsyncKeyState", "int", $VK_LBUTTON)
    If @error Or Not IsArray($lBtn) Then Return False
    Local $bLeftDown = (BitAND($lBtn[0], $VK_KEYDOWN) <> 0)

    If $bLeftDown And Not $bLeftWasDown Then
        ; Track click count for triple-click
        If TimerDiff($__g_hClickTimer) < $TRIPLE_CLICK_MS Then
            $__g_iClickCount += 1
        Else
            $__g_iClickCount = 1
        EndIf
        $__g_hClickTimer = TimerInit()

        ; The SS_NOTIFY arrow label already dispatched the immediate first step via
        ; GUIGetMsg earlier in this frame. Arm only the non-blocking hold repeats.
        __WidgetArrowRepeatBegin()

        ; Triple-click to edit: takes priority over drag
        If $__g_iClickCount >= 3 And _DL_IsVisible() And _Theme_IsCursorOverWindow(_DL_GetGUI()) Then
            Local $iTripleRow = _DL_GetItemAtPos()
            If $iTripleRow > 0 Then
                $__g_iClickCount = 0
                $iRenameTarget = $iTripleRow
                _RD_Show($iTripleRow, $iTaskbarY)
            EndIf
        ; LMB just pressed -- start drag tracking if over desktop list
        ElseIf _DL_IsVisible() And Not _DL_CtxIsVisible() And _Theme_IsCursorOverWindow(_DL_GetGUI()) Then
            _DL_DragMouseDown()
        ; Widget drag: LMB on center of widget (not arrows, not when list visible)
        ElseIf _Cfg_GetWidgetDragEnabled() And Not _DL_IsVisible() And _Theme_IsCursorOverWindow($gui) Then
            Local $aCurWidget = GUIGetCursorInfo($gui)
            If Not @error And $aCurWidget[4] <> $lblLeft And $aCurWidget[4] <> $lblRight Then
                Local $aWPDrag = WinGetPos($gui)
                $__g_iWidgetDragOffsetX = $__g_Theme_iCachedCursorX - $aWPDrag[0]
                $__g_iWidgetDragStartX = $__g_Theme_iCachedCursorX
                $__g_bWidgetDragPending = True
                $__g_bWidgetDragging = False
            EndIf
        EndIf
    EndIf

    ; Repeats are main-loop driven: no Sleep and no blocking mouse loop. Leaving the
    ; originating arrow or releasing LMB cancels immediately.
    __WidgetArrowRepeatTick($bLeftDown)

    If $bLeftDown And _DL_IsDragging() Then
        _DL_DragMouseMove()
    EndIf

    ; Widget drag: check threshold and move
    If $bLeftDown And $__g_bWidgetDragPending And Not $__g_bWidgetDragging Then
        If Abs($__g_Theme_iCachedCursorX - $__g_iWidgetDragStartX) >= 5 Then
            $__g_bWidgetDragging = True
        EndIf
    EndIf

    If $bLeftDown And $__g_bWidgetDragging Then
        Local $iNewX = $__g_Theme_iCachedCursorX - $__g_iWidgetDragOffsetX
        ; Clamp to screen bounds
        If $iNewX < 0 Then $iNewX = 0
        If $iNewX + $__g_iWidgetW > @DesktopWidth Then $iNewX = @DesktopWidth - $__g_iWidgetW
        WinMove($gui, "", $iNewX, $iTaskbarY + 2)
        If _DL_IsVisible() Then _DL_Reposition($iTaskbarY)
    EndIf

    ; Window list title-bar drag (self-contained; no-op unless draggable + LMB over title)
    _WL_ProcessDrag()

    ; LMB released
    If Not $bLeftDown And $bLeftWasDown Then
        ; Widget drag end
        If $__g_bWidgetDragging Then
            ; On drag release, determine anchor from final position
            Local $aFinalPos = WinGetPos($gui)
            Local $iFinalX = $aFinalPos[0]
            Local $iFinalY = $aFinalPos[1]
            Local $iScreenW = @DesktopWidth
            Local $iScreenH = @DesktopHeight
            Local $iThirdX = $iScreenW / 3
            Local $iThirdY = $iScreenH / 3
            ; Determine vertical zone
            Local $sV = "bottom"
            If $iFinalY < $iThirdY Then
                $sV = "top"
            ElseIf $iFinalY < $iThirdY * 2 Then
                $sV = "middle"
            EndIf
            ; Determine horizontal zone
            Local $sH = "left"
            If $iFinalX > $iThirdX * 2 Then
                $sH = "right"
            ElseIf $iFinalX > $iThirdX Then
                $sH = "center"
            EndIf
            ; middle-center is not a valid anchor — snap to bottom-center
            Local $sAnchor = $sV & "-" & $sH
            If $sAnchor = "middle-center" Then $sAnchor = "bottom-center"
            _Cfg_SetWidgetPosition($sAnchor)
            ; Compute offsets relative to the new anchor
            Local $aRef = __CalcWidgetXY() ; recalc with offsets=0 would be ideal, but we already set the anchor
            _Cfg_SetWidgetOffsetX(0)
            _Cfg_SetWidgetOffsetY(0)
            Local $aBase = __CalcWidgetXY()
            _Cfg_SetWidgetOffsetX($iFinalX - $aBase[0])
            _Cfg_SetWidgetOffsetY($iFinalY - $aBase[1])
            _Cfg_Save()
            $__g_bWidgetDragging = False
            $__g_bWidgetDragPending = False
        ElseIf $__g_bWidgetDragPending Then
            ; Threshold not met — reset, normal click handled by GUIGetMsg
            $__g_bWidgetDragPending = False
        EndIf

        ; Desktop list drag end
        If _DL_IsDragging() Then
            Local $iNewCurrent = _DL_DragMouseUp($iDesktop, $iTaskbarY)
            If $iNewCurrent > 0 Then
                _NavigateTo($iNewCurrent)
            EndIf
        EndIf
    EndIf

    ; Escape cancels drag
    If _DL_IsDragging() Then
        Local $retEscDrag = DllCall("user32.dll", "short", "GetAsyncKeyState", "int", $VK_ESCAPE)
        If Not @error And IsArray($retEscDrag) And BitAND($retEscDrag[0], $VK_KEYDOWN) <> 0 Then
            _DL_DragCancel($iDesktop)
        EndIf
    EndIf

    $bLeftWasDown = $bLeftDown

    Return True
EndFunc

; Name:        _ProcessKeyboardInput
; Description: Handles keyboard navigation, quick-access, and escape-cancel during drag
Func _ProcessKeyboardInput()
    ; Keyboard navigation in desktop list
    If _Cfg_GetListKeyboardNav() And _DL_IsVisible() And Not _DL_IsDragging() Then
        Local $retUp = DllCall("user32.dll", "short", "GetAsyncKeyState", "int", $VK_UP)
        If Not @error And IsArray($retUp) And BitAND($retUp[0], 0x0001) <> 0 Then
            If $iDesktop > 1 Then
                _NavigateTo($iDesktop - 1)
            EndIf
        EndIf
        Local $retDown = DllCall("user32.dll", "short", "GetAsyncKeyState", "int", $VK_DOWN)
        If Not @error And IsArray($retDown) And BitAND($retDown[0], 0x0001) <> 0 Then
            If $iDesktop < _VD_GetCount() Then
                _NavigateTo($iDesktop + 1)
            EndIf
        EndIf
    EndIf

    ; Quick-access number input polling
    If $__g_bQuickAccessActive Then _QuickAccess_Check()
EndFunc

; Name:        _ProcessEventFlags
; Description: Processes event-driven flags (desktop change, name sync, explorer recovery)
Func _ProcessEventFlags()
    ; Explorer crash notification
    If _EM_CheckCrash() And _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyExplorerCrash() Then
        _Theme_Toast(_i18n("Toasts.toast_explorer_crashed", "Shell process crashed"), Default, Default, 3000, $TOAST_ERROR)
    EndIf

    ; Explorer crash recovery
    If _EM_CheckRecovery() Then
        _Log_Info("Explorer recovery: reinitializing")
        _VD_Init()
        ; Re-register desktop change hook
        _VD_RegisterNotify($gui, $WM_VD_NOTIFY)
        ; Re-check taskbar auto-hide state after explorer restart
        _TAH_Reset()
        ; Show notification
        If _Cfg_GetNotificationsEnabled() And (_Cfg_GetExplorerNotifyRecovery() Or _Cfg_GetNotifyExplorerRecovery()) Then
            _Theme_Toast(_i18n("Toasts.toast_explorer_recovered", "Explorer recovered — reinitializing"), Default, Default, 3000, $TOAST_WARNING)
        EndIf
    EndIf

    ; Taskbar auto-hide sync
    If _TAH_CheckHidden() Then
        If Not $__g_bTrayMode And Not (_Cfg_GetAutoHideSkipIfDialog() And _CD_IsVisible()) Then
            _TAH_HideWidget($gui)
            If _Cfg_GetAutoHideSyncDesktopList() And _DL_IsVisible() Then _DL_Destroy()
            If _Cfg_GetAutoHideSyncWindowList() And _WL_IsVisible() Then _WL_Destroy()
        EndIf
    EndIf
    If _TAH_CheckShown() Then
        If Not $__g_bTrayMode Then
            _TAH_ShowWidget($gui, _Cfg_GetThemeAlphaMain())
        EndIf
    EndIf

    ; Event-driven desktop change (flag set by _WM_DESKTOPCHANGE) — supersedes any pending settle
    If $bDesktopChanged And Not _Peek_IsActive() Then
        $bDesktopChanged = False
        $__g_bPendingRefresh = False
        _RefreshIndex()
    EndIf

    ; Deferred post-navigation settle (armed by _NavigateTo / _RequestDeferredRefresh)
    _ProcessPendingRefresh()

    ; Event-driven name sync (flag set by _AdlibSyncNames)
    If $bNamesChanged Then
        $bNamesChanged = False
        _ApplyDesktopChange()
    EndIf

    ; Track last external foreground window (for Move Window Here) — debounced to 200ms
    If TimerDiff($__g_hFgTrackTimer) >= 200 Then
        $__g_hFgTrackTimer = TimerInit()
        Local $hFg = WinGetHandle("[ACTIVE]")
        If $hFg <> 0 And $hFg <> $gui And (Not _DL_IsVisible() Or $hFg <> _DL_GetGUI()) And _
           (Not _CM_IsVisible() Or $hFg <> _CM_GetGUI()) And _
           (Not _DL_CtxIsVisible() Or $hFg <> _DL_CtxGetGUI()) And _
           (Not _RD_IsVisible() Or $hFg <> _RD_GetGUI()) And _
           (Not _CD_IsVisible() Or $hFg <> _CD_GetGUI()) Then
            $hLastExternalWindow = $hFg
        EndIf
    EndIf
EndFunc

; Name:        _ProcessHoverAndVisuals
; Description: Handles cursor tracking, hover effects, peek indicator, hover clear
; Return:      True if cursor is over any of our windows (for sleep decision)
Func _ProcessHoverAndVisuals()
    ; Lazy hover check: skip when cursor hasn't moved and no state changed
    Local $bCursorMoved = ($__g_Theme_iCachedCursorX <> $__g_iLastCursorX Or $__g_Theme_iCachedCursorY <> $__g_iLastCursorY)
    If $bCursorMoved Then
        $__g_iLastCursorX = $__g_Theme_iCachedCursorX
        $__g_iLastCursorY = $__g_Theme_iCachedCursorY
    EndIf

    ; Skip all hit-testing when nothing changed (cursor still, no events, no drag)
    Local $bStateChanged = ($bCursorMoved Or _DL_IsDragging() Or $bDesktopChanged Or $bNamesChanged)
    If Not $bStateChanged And Not $__g_bWasCursorActive Then
        ; Cursor idle and away from all windows — the TAH poll may hide freely
        _TAH_SetCursorOverWidget(False)
        Return False
    EndIf

    ; Single-pass hit-test: determine which window (if any) the cursor is over
    Local $bOverWidget = _Theme_IsCursorOverWindow($gui)
    ; Feed the auto-hide poll so it never hides the widget out from under the cursor
    _TAH_SetCursorOverWidget($bOverWidget)
    Local $bOverDL = (_DL_IsVisible() And _Theme_IsCursorOverWindow(_DL_GetGUI()))
    Local $bOverCM = (_CM_IsVisible() And _Theme_IsCursorOverWindow(_CM_GetGUI()))
    Local $bOverCtx = (_DL_CtxIsVisible() And _Theme_IsCursorOverWindow(_DL_CtxGetGUI()))
    Local $bOverCP = (_DL_ColorPickerIsVisible() And _Theme_IsCursorOverWindow(_DL_ColorPickerGetGUI()))
    Local $bOverMove = (_DL_MoveMenuIsVisible() And _Theme_IsCursorOverWindow(_DL_MoveMenuGetGUI()))
    Local $bOverRD = (_RD_IsVisible() And _Theme_IsCursorOverWindow(_RD_GetGUI()))
    Local $bOverThumb = (_DL_ThumbIsVisible() And _Theme_IsCursorOverWindow(_DL_ThumbGetGUI()))
    Local $bOverWL = (_WL_IsVisible() And _Theme_IsCursorOverWindow(_WL_GetGUI()))
    Local $bOverWLCtx = (_WL_CtxIsVisible() And _Theme_IsCursorOverWindow(_WL_CtxGetGUI()))
    Local $bOverWLSend = (_WL_SendToIsVisible() And _Theme_IsCursorOverWindow(_WL_SendToGetGUI()))
    Local $bOverWLTitleCtx = (_WL_TitleCtxIsVisible() And _Theme_IsCursorOverWindow(_WL_TitleCtxGetGUI()))
    Local $bOverWLSendAll = (_WL_SendAllIsVisible() And _Theme_IsCursorOverWindow(_WL_SendAllGetGUI()))
    Local $bCursorActive = ($bOverWidget Or $bOverDL Or $bOverCM Or $bOverCtx Or $bOverCP Or $bOverMove Or $bOverRD Or $bOverThumb Or $bOverWL Or $bOverWLCtx Or $bOverWLSend Or $bOverWLTitleCtx Or $bOverWLSendAll)

    ; Hover effects — reuse hit-test results (no redundant WinGetPos calls)
    If $bCursorActive And $bStateChanged Then
        If $bOverWidget Then _CheckHover()
        If _DL_IsVisible() Then _DL_CheckHover($iDesktop) ; always call — clears hover via @error when cursor not over list
        If $bOverCM Then _CM_CheckHover($iDesktop)
        If $bOverCtx Then _DL_CtxCheckHover()
        If $bOverCP Then _DL_ColorPickerCheckHover()
        If $bOverMove Then _DL_MoveMenuCheckHover()
        If $bOverRD Then _RD_CheckHover()
        If $bOverWL Then _WL_CheckHover()
        If $bOverWLCtx Then _WL_CtxCheckHover()
        If $bOverWLSend Then _WL_SendToCheckHover()
        If $bOverWLTitleCtx Then _WL_TitleCtxCheckHover()
        If $bOverWLSendAll Then _WL_SendAllCheckHover()
    EndIf

    ; Clear hover states when cursor leaves all windows (prevents stuck highlights)
    If $__g_bWasCursorActive And Not $bCursorActive Then
        If $bHoverLeft Then
            _Theme_RemoveHover($lblLeft, $THEME_FG_NORMAL)
            $bHoverLeft = False
        EndIf
        If $bHoverRight Then
            _Theme_RemoveHover($lblRight, $THEME_FG_NORMAL)
            $bHoverRight = False
        EndIf
        If _DL_IsVisible() Then _DL_CheckHover($iDesktop)
    EndIf
    $__g_bWasCursorActive = $bCursorActive

    Return $bCursorActive
EndFunc

; Name:        _ProcessTimersAndSleep
; Description: Handles toast, update check, peek bounce, auto-hide, and dynamic sleep
; Parameters:  $bCursorActive - whether cursor is over any window
Func _ProcessTimersAndSleep($bCursorActive)
    ; Toast fade-in/out tick
    _Theme_ToastTick()

    ; OSD fade-out tick
    _Theme_OsdTick()

    ; Taskbar auto-hide widget fade tick (non-blocking hide/show animation)
    _TAH_FadeTick()

    ; Color-bar grow/fade animation tick (non-blocking; no-op when idle)
    _Theme_ColorBarTick()

    ; Slideshow step/auto-start/break tick (main-loop, not Adlib)
    _SlideshowTick()

    ; Themed tooltip auto-dismiss
    _Theme_TooltipTick()

    ; Check non-blocking update download result (rate-limited)
    If TimerDiff($__g_hUpdatePollTimer) >= _Cfg_GetUpdatePollInterval() Then
        _UC_CheckResult()
        $__g_hUpdatePollTimer = TimerInit()
    EndIf

    ; Peek bounce-back
    _Peek_CheckBounce()

    ; Peek visual indicator on widget (only update on state change to avoid flicker)
    Local $bPeekNow = _Peek_IsActive()
    If $bPeekNow <> $__g_bPeekWasActive Then
        If $bPeekNow Then
            GUICtrlSetColor($lblNum, $THEME_FG_LINK)
        Else
            GUICtrlSetColor($lblNum, $THEME_FG_PRIMARY)
        EndIf
        $__g_bPeekWasActive = $bPeekNow
    EndIf

    ; Wallpaper debounce tick
    _WP_Tick()

    ; Auto-hide temp list and context menus
    _DL_CheckAutoHide($gui)
    _CM_CheckAutoHide($gui)
    _DL_CtxCheckAutoHide()

    ; Window list auto-hide, auto-refresh, search polling
    If _WL_IsVisible() Then
        _WL_CheckAutoHide($gui)
        _WL_CheckAutoRefresh($iDesktop)
        _WL_CheckSearchInput()
    EndIf
    _WL_CtxCheckAutoHide()
    _WL_TitleCtxCheckAutoHide()

    ; Dynamic sleep: responsive when interactive, lightweight when idle
    ; 3 tiers: active hover / animating / pending settle (5ms), popups visible (15ms), fully idle (100ms)
    ; A running fade or an armed deferred refresh needs the fast tier so the animation stays
    ; smooth and the settle completes promptly (both were previously blocking Sleep loops).
    If $bCursorActive Or $__g_bPendingRefresh Or _TAH_IsFading() Or _Theme_ColorBarIsAnimating() Then
        Sleep(5)
    ElseIf _Theme_IsToastActive() Or _DL_IsVisible() Or _CM_IsVisible() Or _DL_CtxIsVisible() Or _DL_ColorPickerIsVisible() Or _DL_MoveMenuIsVisible() Or _WL_CtxIsVisible() Or _WL_SendToIsVisible() Or _WL_TitleCtxIsVisible() Or _WL_SendAllIsVisible() Or _CD_IsVisible() Then
        ; _CD_IsVisible: with async settings (t8-c) this tick is the Settings loop's single
        ; sleep source, so keep the dialog on the 15 ms popup tier (was the loop's own 10 ms).
        Sleep(15)
    Else
        Sleep(100)
    EndIf
EndFunc

; =============================================
; MAIN HELPERS
; =============================================

; Name:        _UpdateWidgetColorBar
; Description: Computes the color accent target for the current desktop and hands the
;              paint to the Theme color-bar state machine. The target math is exactly
;              as before (bar off / colors off / no desktop color => the "no color"
;              fill $THEME_BG_MAIN). $bAnimate is True only on a real desktop change;
;              init / settings-apply / name-sync repaint instantly (byte-for-byte the
;              old GUICtrlSetBkColor behavior via _Theme_ColorBarSet's instant path).
; Parameters:  $bAnimate - animate the transition (grow/fade) when enabled
Func _UpdateWidgetColorBar($bAnimate = False)
    Local $iBg = $THEME_BG_MAIN
    Local $iColor = $iBg
    If _Cfg_GetWidgetColorBar() And _Cfg_GetDesktopColorsEnabled() Then
        Local $iDeskColor = _Cfg_GetDesktopColor($iDesktop)
        If $iDeskColor <> 0 Then $iColor = $iDeskColor
    EndIf
    _Theme_ColorBarSet($iColor, $iBg, $bAnimate)
EndFunc

; Name:        _ApplyDesktopChange
; Description: Updates widget display labels and list after desktop change
; Parameters:  $bAnimateColorBar - animate the color-bar transition (True only on a
;                                   genuine desktop change; default False for repaints)
Func _ApplyDesktopChange($bAnimateColorBar = False)
    ; Lock window to batch all updates into a single repaint (prevents flicker)
    DllCall("user32.dll", "bool", "LockWindowUpdate", "hwnd", $gui)

    If _Cfg_GetShowCount() Then
        Local $iTotal = _VD_GetCount()
        GUICtrlSetData($lblNum, String($iDesktop) & "/" & String($iTotal))
        GUICtrlSetFont($lblNum, _Cfg_GetCountFontSize(), 700, 0, $THEME_FONT_MAIN)
    Else
        GUICtrlSetData($lblNum, String($iDesktop))
        GUICtrlSetFont($lblNum, 13, 700, 0, $THEME_FONT_MAIN)
    EndIf
    GUICtrlSetData($lblName, _Labels_Load($iDesktop))
    _UpdateWidgetColorBar($bAnimateColorBar)
    WinSetTitle($gui, "", String($iDesktop))

    ; Unlock — triggers a single repaint with all changes applied
    DllCall("user32.dll", "bool", "LockWindowUpdate", "hwnd", 0)
    _DL_Refresh($iTaskbarY, $iDesktop)
    If $__g_bTrayMode Then
        _UpdateTrayTooltip()
        ; Balloon notification on desktop switch
        If _Cfg_GetTrayNotifySwitch() Then
            Local $sBalloon = __FormatDesktopNameDash($iDesktop, _Labels_Load($iDesktop))
            TrayTip(__AppName(), $sBalloon, Int(_Cfg_GetTrayBalloonDuration() / 1000), 1)
        EndIf
        ; Refresh dynamic submenus
        If _Cfg_GetTrayMenuShowDesktopSub() Then _UpdateTrayDesktopSubmenu()
        If _Cfg_GetTrayMenuShowMoveWindow() Then _UpdateTrayMoveSubmenu()
    EndIf
EndFunc

; Name:        _ApplySettingsLive
; Description: Reloads all runtime state from config after Settings Apply.
;              Called by ConfigDialog after saving.
Func _ApplySettingsLive()
    ; Re-register hotkeys with new bindings
    _UnregisterHotkeys()
    _RegisterHotkeys()

    ; Update widget opacity
    _WinAPI_SetLayeredWindowAttributes($gui, 0, _Cfg_GetThemeAlphaMain(), $LWA_ALPHA)

    ; Update topmost interval
    AdlibUnRegister("_ForceTopMost")
    If Not _Cfg_GetTrayIconMode() Then
        AdlibRegister("_ForceTopMost", _Cfg_GetTopmostInterval())
    EndIf

    ; Apply Windows widgets toggle (Win11 taskbar widgets button)
    _ApplyWinWidgetsToggle()

    ; Handle tray mode toggle or tray settings change
    Local $bNewTrayMode = _Cfg_GetTrayIconMode()
    If $bNewTrayMode And $__g_bTrayMode Then
        ; Tray was and still is active — rebuild menu to reflect changed settings
        $__g_bTrayMode = False
        Opt("TrayIconHide", 1)
        Opt("TrayMenuMode", 3)
        _InitTrayMode()
    ElseIf $bNewTrayMode And Not $__g_bTrayMode Then
        _InitTrayMode()
    ElseIf Not $bNewTrayMode And $__g_bTrayMode Then
        ; Disable tray mode: show widget, hide tray
        $__g_bTrayMode = False
        Opt("TrayIconHide", 1)
        GUISetState(@SW_SHOW, $gui)
        AdlibRegister("_ForceTopMost", _Cfg_GetTopmostInterval())
    EndIf

    ; Update config watcher
    AdlibUnRegister("_AdlibConfigWatcher")
    If _Cfg_GetConfigWatcherEnabled() Then
        $__g_sCfgFileTime = FileGetTime(_Cfg_GetPath(), 0, 1)
        AdlibRegister("_AdlibConfigWatcher", _Cfg_GetConfigWatcherInterval())
    EndIf

    ; Update auto-update checker
    AdlibUnRegister("_UC_AdlibCheck")
    If _Cfg_GetAutoUpdateEnabled() Then
        AdlibRegister("_UC_AdlibCheck", _Cfg_GetAutoUpdateInterval())
    EndIf

    ; Slideshow live-apply: an active slideshow restarts with fresh config so selection/
    ; timing/loop edits take effect; disabling the master switch stops it. (Tray item
    ; visibility is rebuilt below via the tray-mode reinit.)
    If _SS_IsActive() Then
        If _Cfg_GetSlideshowEnabled() Then
            _Slideshow_Stop("restart")
            _Slideshow_Start()
        Else
            _Slideshow_Stop("disabled")
        EndIf
    EndIf

    ; Refresh display (count format, label, list)
    _ApplyDesktopChange()

    ; Rebuild desktop list to apply scroll/font/color changes immediately
    If _DL_IsVisible() Then
        _DL_Destroy()
        _DL_Show($iTaskbarY, $iDesktop)
    EndIf

    ; Re-register scroll wheel handler (unregister first to avoid duplicates)
    GUIRegisterMsg(0x020A, "")
    If _Cfg_GetScrollEnabled() Or _Cfg_GetListScrollEnabled() Then
        GUIRegisterMsg(0x020A, "_WM_MOUSEWHEEL")
    EndIf

    ; Update taskbar auto-hide monitor
    _TAH_Stop()
    _TAH_Start()

    ; Rules engine live-apply (P2): restart to pick up enabled/interval/rule edits.
    ; _WR_Start no-ops when rules are disabled in config; _WR_Start reads the getters (B3).
    _WR_Stop()
    _WR_Start()

    ; Logging live-apply (F6): re-init so enabled/level/folder/max-size changes take effect.
    ; _Log_Init no-ops when logging is disabled in config.
    _Log_Shutdown()
    _Log_Init()

    ; Explorer crash monitor live-apply (F7): _EM_Start no-ops when disabled in config.
    _EM_Stop()
    _EM_Start()

    ; Re-register the periodic Adlibs with current intervals (PA-8/PA-9). AdlibRegister with the
    ; same handler replaces the prior registration, so a config-watcher reload honors interval edits.
    AdlibRegister("_AdlibSyncNames", _Cfg_GetNameSyncInterval())
    AdlibRegister("_CheckDLLHealth", _Cfg_GetDllCheckInterval())

    ; Force reposition with new widget position/offset
    _ForceTopMost()
EndFunc

; Name:        _RequestDeferredRefresh
; Description: Arms a non-blocking settle: _RefreshIndex() runs from the main loop once
;              $NAV_SETTLE_MS has elapsed, instead of a synchronous Sleep(50)+_RefreshIndex().
Func _RequestDeferredRefresh()
    $__g_bPendingRefresh = True
    $__g_hPendingRefreshTimer = TimerInit()
EndFunc

; Name:        __WidgetArrowNavigate
; Description: Shared widget-arrow step used by ordinary clicks and hold repeats.
; Parameters:  $iDirection - -1 for previous, +1 for next
;              $bRepeat    - True when invoked by press-and-hold repetition
Func __WidgetArrowNavigate($iDirection, $bRepeat = False)
    _Slideshow_Break("widget_click")
    Local $sKind = ($bRepeat ? "Hold" : "Click")
    Local $iCount = _VD_GetCount()
    Local $iTarget

    If $iDirection < 0 Then
        _Log_Debug($sKind & ": left arrow (prev desktop)")
        $iTarget = _Nav_PrevTarget($iDesktop, $iCount, _Cfg_GetWrapNavigation())
        If $iTarget <> $iDesktop Then _NavigateTo($iTarget)
        Return
    EndIf

    _Log_Debug($sKind & ": right arrow (next desktop)")
    Local $bAutoCreate = _Cfg_GetAutoCreateDesktop()
    $iTarget = _Nav_NextTarget($iDesktop, $iCount, $bAutoCreate, _Cfg_GetWrapNavigation())
    If $iTarget = $iDesktop Then Return
    If $iDesktop >= $iCount And $bAutoCreate Then
        If _DoCreateDesktop() <= 0 Then Return
    EndIf
    _NavigateTo($iTarget)
EndFunc

; Name:        __WidgetArrowRepeatBegin
; Description: Arms a hold gesture when LMB was just pressed over a widget arrow.
Func __WidgetArrowRepeatBegin()
    __WidgetArrowRepeatReset()
    If Not _Cfg_GetArrowRepeatEnabled() Then Return

    Local $aCursor = GUIGetCursorInfo($gui)
    If @error Then Return
    If $aCursor[4] = $lblLeft Then
        $__g_iArrowHoldDirection = -1
    ElseIf $aCursor[4] = $lblRight Then
        $__g_iArrowHoldDirection = 1
    Else
        Return
    EndIf

    $__g_hArrowHoldTimer = TimerInit()
    $__g_hArrowRepeatTimer = TimerInit()
EndFunc

; Name:        __WidgetArrowRepeatTick
; Description: Fires due repeat steps and cancels on release, leave, or disable.
Func __WidgetArrowRepeatTick($bLeftDown)
    If $__g_iArrowHoldDirection = 0 Then Return
    If Not $bLeftDown Or Not _Cfg_GetArrowRepeatEnabled() Then
        __WidgetArrowRepeatReset()
        Return
    EndIf

    Local $aCursor = GUIGetCursorInfo($gui)
    If @error Then
        __WidgetArrowRepeatReset()
        Return
    EndIf
    Local $idExpected = ($__g_iArrowHoldDirection < 0 ? $lblLeft : $lblRight)
    Local $bOverArrow = ($aCursor[4] = $idExpected)
    If Not $bOverArrow Then
        __WidgetArrowRepeatReset()
        Return
    EndIf

    If _Nav_ArrowRepeatDue(True, $bLeftDown, $bOverArrow, $__g_bArrowHasRepeated, _
            TimerDiff($__g_hArrowHoldTimer), TimerDiff($__g_hArrowRepeatTimer), _
            _Cfg_GetArrowRepeatDelay(), _Cfg_GetArrowRepeatInterval()) Then
        __WidgetArrowNavigate($__g_iArrowHoldDirection, True)
        $__g_bArrowHasRepeated = True
        ; Re-arm even when navigation hit a no-move boundary, otherwise the 5ms active
        ; loop would hammer target calculation and auto-create limits continuously.
        $__g_hArrowRepeatTimer = TimerInit()
    EndIf
EndFunc

Func __WidgetArrowRepeatReset()
    $__g_iArrowHoldDirection = 0
    $__g_hArrowHoldTimer = 0
    $__g_hArrowRepeatTimer = 0
    $__g_bArrowHasRepeated = False
EndFunc

; Name:        _NavigateTo
; Description: Switches to the given desktop and arms a deferred refresh (no blocking settle).
; Parameters:  $iNew - target desktop number
Func _NavigateTo($iNew)
    _VD_GoTo($iNew)
    ; Regression 2026-07-03: optimistically advance the tracked index to the target so
    ; back-to-back relative nav chains off a fresh index instead of the stale value the
    ; deferred refresh only writes ~$NAV_SETTLE_MS later. Reconciliation (deferred
    ; _RefreshIndex / event-driven _WM_DESKTOPCHANGE) corrects $iDesktop to OS ground
    ; truth, so a denied/failed/external switch can never leave it permanently drifted.
    $iDesktop = $iNew
    _RequestDeferredRefresh()
EndFunc

; Name:        _ProcessPendingRefresh
; Description: Runs a pending deferred refresh once the settle window has elapsed. Call from
;              the main loop. No-op when nothing is pending.
Func _ProcessPendingRefresh()
    If $__g_bPendingRefresh And TimerDiff($__g_hPendingRefreshTimer) >= $NAV_SETTLE_MS Then
        $__g_bPendingRefresh = False
        _RefreshIndex()
    EndIf
EndFunc

; Name:        _RefreshIndex
; Description: Gets current desktop from OS, tracks previous desktop, auto-focuses, and updates display
Func _RefreshIndex()
    ; Change-detection compares against the last OS-confirmed index, NOT $iDesktop:
    ; $iDesktop may hold an optimistic post-nav value (see _NavigateTo), so using it here
    ; would mask the change and skip OSD/hooks/prev-tracking. Reconcile both to ground truth.
    Local $iOld = $__g_iConfirmedDesktop
    $iDesktop = _Nav_Reconcile($iDesktop, _VD_GetCurrent())
    $__g_iConfirmedDesktop = $iDesktop
    If $iDesktop <> $iOld Then
        _Log_Debug("Desktop changed: " & $iOld & " -> " & $iDesktop)
        If $iOld > 0 Then $iPrevDesktop = $iOld
        If _Cfg_GetAutoFocusAfterSwitch() Then _AutoFocusTopWindow()
        _WP_OnDesktopChanged($iDesktop)
        If _WL_IsVisible() Then _WL_Refresh($iDesktop)
        ; OSD toast notification on desktop switch
        If _Cfg_GetOsdEnabled() Then
            Local $sOsdText = _Cfg_GetOsdFormat()
            If _Cfg_GetOsdShowNumber() Then
                $sOsdText = StringReplace($sOsdText, "{number}", $iDesktop)
            Else
                $sOsdText = StringReplace($sOsdText, "{number}", "")
            EndIf
            If _Cfg_GetOsdShowName() Then
                $sOsdText = StringReplace($sOsdText, "{name}", _Labels_Load($iDesktop))
            Else
                $sOsdText = StringReplace($sOsdText, "{name}", "")
            EndIf
            $sOsdText = StringStripWS($sOsdText, 3)
            If $sOsdText <> "" Then _Theme_ShowOsd($sOsdText, _Cfg_GetOsdDuration(), _Cfg_GetOsdPosition(), _Cfg_GetOsdFontSize(), _Cfg_GetOsdOpacity(), _Cfg_GetOsdWidth())
        EndIf
        ; Fire hook for desktop change
        _Hooks_Fire("on_desktop_change", "desktop=" & $iDesktop & "|desktop_name=" & _Labels_Load($iDesktop) & "|desktop_count=" & _VD_GetCount() & "|prev_desktop=" & $iPrevDesktop)
        ; Break the slideshow if this change wasn't the one it commanded (manual switch).
        _Slideshow_NotifyDesktopChanged()
    EndIf
    _ApplyDesktopChange($iDesktop <> $iOld)
    _ForceTopMost()
EndFunc

; Name:        _GetDesktopLimit
; Description: Returns the effective desktop limit (config max_desktops, or hard cap if 0/unlimited)
; Return:      Integer limit
Func _GetDesktopLimit()
    Local $iMax = _Cfg_GetMaxDesktops()
    If $iMax <= 0 Then Return $DESKTOP_LIMIT_HARD
    Return $iMax
EndFunc

; Name:        _DoCreateDesktop
; Description: Creates a new virtual desktop with limit check and toast notification.
;              Does NOT call _RefreshIndex() — caller must handle refresh and any
;              post-creation navigation (e.g. _VD_GoTo) as needed.
; Return:      New desktop count on success, 0 if limit reached
Func _DoCreateDesktop()
    If _VD_GetCount() >= _GetDesktopLimit() Then
        _Theme_Toast(_i18n("Toasts.toast_desktop_limit", "Desktop limit reached"), Default, Default, 1500, $TOAST_WARNING)
        Return 0
    EndIf
    _VD_CreateDesktop()
    ; No blocking settle: _VD_CreateDesktop invalidates the count cache synchronously, so the
    ; count below is already current. Display refresh is deferred to the main loop (R10).
    Local $iNewCount = _VD_GetCount()
    If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyDesktopCreated() Then
        _Theme_Toast(_i18n_Format("Toasts.toast_desktop_created", "Desktop {1} created", $iNewCount), Default, Default, 1500, $TOAST_SUCCESS)
    EndIf
    _Hooks_Fire("on_desktop_create", "desktop=" & $iNewCount & "|desktop_count=" & $iNewCount)
    _RequestDeferredRefresh()
    Return $iNewCount
EndFunc

; Name:        _DoDeleteDesktop
; Description: Deletes a virtual desktop with count check, confirmation, toast, and refresh.
; Parameters:  $iTarget - desktop number to delete
; Return:      True on success, False on cancel/failure
Func _DoDeleteDesktop($iTarget)
    If _VD_GetCount() <= 1 Then
        _Theme_Confirm(_i18n("Dialogs.confirm_cannot_delete_title", "Cannot Delete"), _i18n("Dialogs.confirm_cannot_delete_msg", "This is the last desktop."))
        Return False
    EndIf
    Local $sDelName = _Labels_Load($iTarget)
    Local $sDelLabel = __FormatDesktopNameQuoted($iTarget, $sDelName)
    If _Cfg_GetConfirmDelete() And Not _Theme_Confirm(_i18n_Format("Dialogs.confirm_delete_title", "Delete {1}?", $sDelLabel), _
            _i18n("Dialogs.confirm_delete_msg", "Windows will be moved to an adjacent desktop.")) Then Return False
    Local $iOldCount = _VD_GetCount()
    Local $aSnap = _Labels_SnapshotLabels($iOldCount)
    _VD_RemoveDesktop($iTarget)
    ; No blocking settle: the label shift is a pure snapshot-based memory op (timing-independent,
    ; see Test_Labels double-shift regression) and the count cache is refreshed synchronously.
    ; Ordering (remove -> shift -> deferred refresh) is preserved; refresh runs from the main loop.
    _Labels_RemoveAndShift($iTarget, $iOldCount, $aSnap)
    If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyDesktopDeleted() Then
        _Theme_Toast(_i18n("Toasts.toast_desktop_deleted", "Desktop deleted"), Default, Default, 1500, $TOAST_INFO)
    EndIf
    _Hooks_Fire("on_desktop_delete", "desktop=" & $iTarget & "|desktop_count=" & _VD_GetCount())
    _RequestDeferredRefresh()
    Return True
EndFunc

; Name:        _ApplyWinWidgetsToggle
; Description: Hides or shows the Windows 11 Widgets button on the taskbar
;              via the TaskbarDa registry key. Requires explorer refresh to take effect.
Func _ApplyWinWidgetsToggle()
    Local $sKey = "HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"
    If _Cfg_GetDisableWinWidgets() Then
        RegWrite($sKey, "TaskbarDa", "REG_DWORD", 0)
        _Log_Debug("Windows widgets: disabled (TaskbarDa=0)")
    Else
        RegWrite($sKey, "TaskbarDa", "REG_DWORD", 1)
        _Log_Debug("Windows widgets: enabled (TaskbarDa=1)")
    EndIf
EndFunc

; Name:        _AutoFocusTopWindow
; Description: Activates the topmost visible, non-minimized window on the current desktop
Func _AutoFocusTopWindow()
    Local $aWindows = _VD_EnumWindowsOnDesktop($iDesktop)
    If Not IsArray($aWindows) Or $aWindows[0] = 0 Then Return
    Local $i
    For $i = 1 To $aWindows[0]
        Local $hW = $aWindows[$i]
        Local $iState = WinGetState($hW)
        If $iState <> 0 And BitAND($iState, 16) = 0 Then ; visible and not minimized
            WinActivate($hW)
            Return
        EndIf
    Next
EndFunc

; =============================================
; QUICK-ACCESS NUMBER INPUT
; =============================================

; Name:        _QuickAccess_Show
; Description: Activates quick-access mode: replaces desktop number with "_" prompt
Func _QuickAccess_Show()
    $__g_bQuickAccessActive = True
    $__g_hQuickAccessTimer = TimerInit()
    GUICtrlSetData($lblNum, "_")
EndFunc

; Name:        _QuickAccess_Check
; Description: Polls VK_1-VK_9 for quick desktop jump. 3s timeout. Escape cancels.
Func _QuickAccess_Check()
    If Not $__g_bQuickAccessActive Then Return

    ; Check for escape
    Local $retEsc = DllCall("user32.dll", "short", "GetAsyncKeyState", "int", $VK_ESCAPE)
    If Not @error And IsArray($retEsc) And BitAND($retEsc[0], $VK_KEYDOWN) <> 0 Then
        _QuickAccess_Cancel()
        Return
    EndIf

    ; Check 3s timeout
    If TimerDiff($__g_hQuickAccessTimer) > $QUICK_ACCESS_TIMEOUT Then
        _QuickAccess_Cancel()
        Return
    EndIf

    ; Poll VK_1 through VK_9
    Local $i
    For $i = $VK_1 To $VK_9
        Local $retKey = DllCall("user32.dll", "short", "GetAsyncKeyState", "int", $i)
        If Not @error And IsArray($retKey) And BitAND($retKey[0], $VK_KEYDOWN) <> 0 Then
            Local $iTarget = $i - $VK_1 + 1
            $__g_bQuickAccessActive = False
            If $iTarget > _VD_GetCount() Then
                _QuickAccess_Cancel()
                Return
            EndIf
            _NavigateTo($iTarget)
            Return
        EndIf
    Next
EndFunc

; Name:        _QuickAccess_Cancel
; Description: Cancels quick-access mode and restores the display
Func _QuickAccess_Cancel()
    $__g_bQuickAccessActive = False
    _ApplyDesktopChange()
EndFunc

; =============================================
; EVENT-DRIVEN CALLBACKS
; =============================================

; Name:        _WM_DESKTOPCHANGE
; Description: WM handler for VD desktop change notification
; Parameters:  $hWnd, $iMsg, $wParam, $lParam - standard Windows message params
; Return:      $GUI_RUNDEFMSG
Func _WM_DESKTOPCHANGE($hWnd, $iMsg, $wParam, $lParam)
    _VD_InvalidateCountCache()
    $bDesktopChanged = True  ; Always set flag; main loop checks peek state
    Return $GUI_RUNDEFMSG
EndFunc

; Name:        _WM_TASKBARCREATED
; Description: WM handler for explorer.exe restart (TaskbarCreated broadcast)
; Parameters:  $hWnd, $iMsg, $wParam, $lParam - standard Windows message params
; Return:      $GUI_RUNDEFMSG
Func _WM_TASKBARCREATED($hWnd, $iMsg, $wParam, $lParam)
    _Log_Info("WM_TASKBARCREATED received — explorer restarted")
    $__g_EM_bRecoveryPending = True
    Return $GUI_RUNDEFMSG
EndFunc

; Name:        _AdlibSyncNames
; Description: Periodic callback to sync OS desktop names
Func _AdlibSyncNames()
    If _Peek_IsActive() Then Return
    If _Labels_SyncFromOS() Then $bNamesChanged = True
EndFunc

; Update checker functions extracted to includes\UpdateChecker.au3
; (_UC_AdlibCheck, _UC_CheckResult, _UC_CheckNow, _UC_DownloadPortable)

Func _CheckHover()
    Local $aCursor = GUIGetCursorInfo($gui)
    If @error Then Return

    If $aCursor[4] = $lblLeft Then
        If Not $bHoverLeft Then
            _Theme_ApplyHover($lblLeft, $THEME_FG_WHITE, $THEME_BG_ARROW_HOV)
            $bHoverLeft = True
        EndIf
    Else
        If $bHoverLeft Then
            _Theme_RemoveHover($lblLeft, $THEME_FG_NORMAL)
            $bHoverLeft = False
        EndIf
    EndIf

    If $aCursor[4] = $lblRight Then
        If Not $bHoverRight Then
            _Theme_ApplyHover($lblRight, $THEME_FG_WHITE, $THEME_BG_ARROW_HOV)
            $bHoverRight = True
        EndIf
    Else
        If $bHoverRight Then
            _Theme_RemoveHover($lblRight, $THEME_FG_NORMAL)
            $bHoverRight = False
        EndIf
    EndIf
EndFunc

; =============================================
; SCROLL WHEEL HANDLER
; =============================================

; Name:        __ScrollNavigate
; Description: Navigate to adjacent desktop with optional wrap
; Parameters:  $iDirection - +1 for next, -1 for prev
;              $bWrap - whether to wrap at ends
Func __ScrollNavigate($iDirection, $bWrap)
    Local $iCount = _VD_GetCount()
    Local $iNew = $iDesktop + $iDirection
    If $iNew < 1 Then
        If Not $bWrap Then Return
        $iNew = $iCount
    ElseIf $iNew > $iCount Then
        If Not $bWrap Then Return
        $iNew = 1
    EndIf
    _NavigateTo($iNew)
EndFunc

; Name:        _WM_MOUSEWHEEL
; Description: WM handler for mouse scroll wheel events on widget and list
; Parameters:  $hWnd, $iMsg, $wParam, $lParam - standard Windows message params
; Return:      0 if handled, $GUI_RUNDEFMSG otherwise
Func _WM_MOUSEWHEEL($hWnd, $iMsg, $wParam, $lParam)
    Local $iDelta = BitShift(BitAND($wParam, 0xFFFF0000), 16)
    ; Convert to signed
    If $iDelta > 32767 Then $iDelta -= 65536

    ; Check if scroll is over the desktop list
    If _DL_IsVisible() And $hWnd = _DL_GetGUI() Then
        If Not _Cfg_GetListScrollEnabled() Then Return $GUI_RUNDEFMSG

        ; "scroll" action scrolls the list view, "switch" switches desktops
        If _Cfg_GetListScrollAction() = "scroll" Then
            If $iDelta > 0 Then
                _DL_ScrollUp($iTaskbarY, $iDesktop)
            Else
                _DL_ScrollDown($iTaskbarY, $iDesktop)
            EndIf
            Return 0
        EndIf

        Local $iDir = ($iDelta > 0) ? -1 : 1
        If _Cfg_GetScrollDirection() = "inverted" Then $iDir = -$iDir
        __ScrollNavigate($iDir, _Cfg_GetScrollWrap())
        Return 0
    EndIf

    ; Check if scroll is over the main widget
    If $hWnd = $gui Then
        If Not _Cfg_GetScrollEnabled() Then Return $GUI_RUNDEFMSG

        ; Scrolling the widget is a widget interaction — break the slideshow if configured.
        _Slideshow_Break("widget_click")
        Local $iDir2 = ($iDelta > 0) ? -1 : 1
        If _Cfg_GetScrollDirection() = "inverted" Then $iDir2 = -$iDir2
        __ScrollNavigate($iDir2, _Cfg_GetScrollWrap())
        Return 0
    EndIf

    Return $GUI_RUNDEFMSG
EndFunc

; =============================================
; TOPMOST ENFORCEMENT
; =============================================

; Name:        __CalcWidgetXY
; Description: Calculates widget X,Y position based on anchor setting + offsets.
; Return:      2-element array [X, Y]
Func __CalcWidgetXY()
    Local $sAnchor = _Cfg_GetWidgetPosition()
    Local $iOX = _Cfg_GetWidgetOffsetX()
    Local $iOY = _Cfg_GetWidgetOffsetY()
    Local $iSW = @DesktopWidth
    Local $iSH = @DesktopHeight
    Local $iWW = $__g_iWidgetW
    Local $iWH = $__g_iWidgetH
    Local $aXY[2] = [0, $iTaskbarY + 2]

    ; Legacy compat
    If $sAnchor = "left" Then $sAnchor = "bottom-left"
    If $sAnchor = "center" Then $sAnchor = "bottom-center"
    If $sAnchor = "right" Then $sAnchor = "bottom-right"

    Switch $sAnchor
        Case "bottom-left"
            $aXY[0] = $iOX
            $aXY[1] = $iTaskbarY + 2 + $iOY
        Case "bottom-center"
            $aXY[0] = ($iSW / 2) - ($iWW / 2) + $iOX
            $aXY[1] = $iTaskbarY + 2 + $iOY
        Case "bottom-right"
            $aXY[0] = $iSW - $iWW + $iOX
            $aXY[1] = $iTaskbarY + 2 + $iOY
        Case "middle-left"
            $aXY[0] = $iOX
            $aXY[1] = ($iSH / 2) - ($iWH / 2) + $iOY
        Case "middle-right"
            $aXY[0] = $iSW - $iWW + $iOX
            $aXY[1] = ($iSH / 2) - ($iWH / 2) + $iOY
        Case "top-left"
            $aXY[0] = $iOX
            $aXY[1] = $iOY
        Case "top-center"
            $aXY[0] = ($iSW / 2) - ($iWW / 2) + $iOX
            $aXY[1] = $iOY
        Case "top-right"
            $aXY[0] = $iSW - $iWW + $iOX
            $aXY[1] = $iOY
        Case Else
            $aXY[0] = $iOX
            $aXY[1] = $iTaskbarY + 2 + $iOY
    EndSwitch
    Return $aXY
EndFunc

; Name:        __WidgetIsOccluded
; Description: Live z-order probe for the widget — thin wrapper over _Theme_WindowIsOccluded (the
;              shared, unit-tested walk+decision), passing @AutoItPID so our own list/menus/toasts,
;              which stack above the widget on purpose, are not mistaken for occluders.
; Return:      True if a visible topmost window owned by another process covers the widget rect.
Func __WidgetIsOccluded()
    Return _Theme_WindowIsOccluded($gui, @AutoItPID)
EndFunc

; Name:        _ForceTopMost
; Description: Taskbar tracking and topmost enforcement for the widget
Func _ForceTopMost()
    ; Don't steal focus from blocking dialogs (Settings, About, Confirm)
    If _CD_IsVisible() Then Return

    ; Skip topmost enforcement in tray mode (no widget to manage)
    If $__g_bTrayMode Then Return

    ; Skip when widget is hidden by taskbar auto-hide sync
    If _TAH_IsWidgetHidden() Then Return

    ; Re-read taskbar dimensions in case screen resized or taskbar moved
    Local $bTaskbarMoved = False
    Local $bScreenChanged = (@DesktopWidth <> $__g_iLastScreenW Or @DesktopHeight <> $__g_iLastScreenH)
    If $bScreenChanged Then
        $__g_iLastScreenW = @DesktopWidth
        $__g_iLastScreenH = @DesktopHeight
    EndIf
    Local $hTB = WinGetHandle("[CLASS:Shell_TrayWnd]")
    If $hTB Then
        Local $aTBPos = WinGetPos($hTB)
        If Not @error Then
            If $aTBPos[1] <> $iTaskbarY Or $aTBPos[3] <> $iTaskbarH Then
                $iTaskbarY = $aTBPos[1]
                $iTaskbarH = $aTBPos[3]
                $bTaskbarMoved = True
            EndIf
        EndIf
    EndIf

    Local $aPos = __CalcWidgetXY()
    Local $bWidgetMoved = False
    Local $aCurPos = WinGetPos($gui)
    If $bTaskbarMoved Or $bScreenChanged Or @error Or Not IsArray($aCurPos) Then
        $bWidgetMoved = True
    ElseIf $aCurPos[0] <> $aPos[0] Or $aCurPos[1] <> $aPos[1] Or $aCurPos[2] <> $__g_iWidgetW Or $aCurPos[3] <> $__g_iWidgetH Then
        $bWidgetMoved = True
    EndIf

    Local $bListNeedsGeometryRefresh = (_DL_IsVisible() And ($bTaskbarMoved Or $bScreenChanged))
    Local $bListNeedsReposition = False

    ; Verify TOPMOST style bit — other windows can steal it. Restore the bit if lost.
    Local $iStyle = _WinAPI_GetWindowLong($gui, $GWL_EXSTYLE)
    Local $bTopmostLost = (BitAND($iStyle, $WS_EX_TOPMOST) = 0)
    If $bTopmostLost Then
        _WinAPI_SetWindowLong($gui, $GWL_EXSTYLE, BitOR($iStyle, $WS_EX_TOPMOST))
    EndIf

    ; Idempotent: only touch z-order/geometry when something actually changed OR the widget is
    ; genuinely buried under another topmost window. The old unconditional WinSetOnTop + double
    ; SWP_SHOWWINDOW SetWindowPos fired every 300ms tick and on every _WM_ACTIVATE, causing the
    ; repaint storm / flicker. But the pure style-bit + geometry gates alone miss the occlusion
    ; case: when a peer topmost window is placed above us, our WS_EX_TOPMOST bit stays set and our
    ; geometry is unchanged, so nothing re-asserts and the widget stays buried (the broken
    ; "permanence"). Probe occlusion only when no cheaper gate already fired, so the walk is skipped
    ; on the common no-op tick.
    Local $bOccluded = False
    If Not $bWidgetMoved And Not $bTopmostLost Then $bOccluded = __WidgetIsOccluded()

    If $bWidgetMoved Or $bTopmostLost Or $bOccluded Then
        ; When only re-asserting z-order (bit lost or buried, no geometry change) skip move/size so
        ; this stays a pure top-insert — no SWP_SHOWWINDOW, no reposition — so it cannot strobe: a
        ; re-assert that fires only when genuinely buried self-quiesces once we jump back on top.
        Local $iFlags = $SWP_NOACTIVATE
        If Not $bWidgetMoved Then $iFlags = BitOR($iFlags, $SWP_NOMOVE, $SWP_NOSIZE)
        DllCall("user32.dll", "bool", "SetWindowPos", _
            "hwnd", $gui, "hwnd", $HWND_TOPMOST, _
            "int", $aPos[0], "int", $aPos[1], _
            "int", $__g_iWidgetW, "int", $__g_iWidgetH, _
            "uint", $iFlags)
        If $bWidgetMoved Then $bListNeedsReposition = _DL_IsVisible()
    EndIf

    If $bListNeedsGeometryRefresh Then
        _DL_Realign($iTaskbarY, $iDesktop, True)
    ElseIf $bListNeedsReposition Then
        _DL_Realign($iTaskbarY, $iDesktop)
    EndIf
EndFunc

; =============================================
; SLIDESHOW MODE
; =============================================
; The pure engine lives in includes\Slideshow.au3 (selection/sequence/timing/loop/
; break decisions). These wrappers own the effects: label snapshotting, switching via
; _NavigateTo, toasts, hooks, and break wiring. All switching happens HERE, never in
; the module. Driven by _SlideshowTick from the main loop (NOT an Adlib) so per-step
; intervals can vary and there is no Adlib-reentrancy hazard.

; Name:        _Slideshow_Start
; Description: Resolves the participating-desktop selection + per-desktop timing from
;              config, snapshots labels at start time (Risk 11), and arms the engine.
;              An empty/invalid selection refuses the start with a toast and fires NO
;              hooks (it never started).
Func _Slideshow_Start()
    If _SS_IsActive() Then Return

    Local $iCount = _VD_GetCount()
    ; Snapshot labels: 0-based, $aNames[i-1] is the label of desktop i (resolved HERE,
    ; never inside the dependency-free module). Renames mid-run do not re-filter.
    Local $aNames[$iCount]
    Local $i
    For $i = 1 To $iCount
        $aNames[$i - 1] = _Labels_Load($i)
    Next

    Local $aSeq = _SS_BuildSelection(_Cfg_GetSlideshowSelectionMode(), _Cfg_GetSlideshowDirection(), _
        $iCount, $aNames, _Cfg_GetSlideshowNameFilter(), _Cfg_GetSlideshowSequence())
    If @error Then
        ; Empty selection (empty/no-match filter, invalid/empty custom CSV) — refuse start.
        If _Cfg_GetNotificationsEnabled() Then
            _Theme_Toast(_i18n("Toasts.toast_slideshow_invalid", "No desktops match the slideshow selection"), _
                Default, Default, 2000, $TOAST_WARNING)
        EndIf
        _Log_Info("Slideshow: start refused — empty selection (mode=" & _Cfg_GetSlideshowSelectionMode() & ")")
        Return
    EndIf

    Local $aIntervals = _SS_ParseDesktopIntervals(_Cfg_GetSlideshowDesktopIntervals(), $iCount, _Cfg_GetSlideshowInterval())
    _SS_Start($aSeq, $aIntervals, _Cfg_GetSlideshowLoopMode(), _Cfg_GetSlideshowLoopCount(), _Cfg_GetSlideshowLoopDuration())
    $__g_iSSInvalidStreak = 0
    __Slideshow_CaptureInputBaseline()
    _Log_Info("Slideshow started (mode=" & _Cfg_GetSlideshowSelectionMode() & ", direction=" & _Cfg_GetSlideshowDirection() & ", steps=" & UBound($aSeq) & ")")
    _Hooks_Fire("on_slideshow_start", "mode=" & _Cfg_GetSlideshowSelectionMode() & "|direction=" & _Cfg_GetSlideshowDirection() & _
        "|steps=" & UBound($aSeq) & "|loop=" & _Cfg_GetSlideshowLoopMode())
    If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifySlideshowToggle() Then
        _Theme_Toast(_i18n("Toasts.toast_slideshow_on", "Slideshow started"), Default, Default, 1500, $TOAST_INFO)
    EndIf
EndFunc

; Name:        _Slideshow_Stop
; Description: Stops an active slideshow, fires on_slideshow_stop with the reason, and
;              toasts stopped/finished. No-op when not active.
Func _Slideshow_Stop($sReason = "manual")
    If Not _SS_IsActive() Then Return
    _SS_Stop()
    $__g_iSSInvalidStreak = 0
    _Log_Info("Slideshow stopped (reason=" & $sReason & ")")
    _Hooks_Fire("on_slideshow_stop", "reason=" & $sReason)
    If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifySlideshowToggle() Then
        Local $sKey = "Toasts.toast_slideshow_off", $sDef = "Slideshow stopped"
        If $sReason = "finished" Then
            $sKey = "Toasts.toast_slideshow_finished"
            $sDef = "Slideshow finished"
        EndIf
        _Theme_Toast(_i18n($sKey, $sDef), Default, Default, 1500, $TOAST_INFO)
    EndIf
EndFunc

; Name:        _Slideshow_Toggle
; Description: Toggles the slideshow. Always available regardless of break config
;              (guaranteed stop of an active slideshow).
Func _Slideshow_Toggle()
    If _SS_IsActive() Then
        _Slideshow_Stop("toggle")
    Else
        _Slideshow_Start()
    EndIf
EndFunc

; Name:        _SlideshowTick
; Description: Main-loop tick (from _ProcessTimersAndSleep). Handles the pending
;              auto-start deadline, break-on-any-input, and the engine poll: -1 stops
;              with "finished", a target desktop is validated then switched via
;              _NavigateTo. NEVER an Adlib (variable per-step intervals; no reentrancy).
Func _SlideshowTick()
    ; Pending auto-start (armed at startup)
    If $__g_bSSAutostartPending Then
        If _SS_IsActive() Then
            $__g_bSSAutostartPending = False
        ElseIf TimerDiff($__g_hSSAutostartTimer) >= _Cfg_GetSlideshowAutostartDelay() Then
            $__g_bSSAutostartPending = False
            _Slideshow_Start()
        EndIf
    EndIf

    If Not _SS_IsActive() Then Return
    If $__g_bShuttingDown Then Return

    ; Break-on-any-input: the slideshow's own DLL switches generate no HID input, so a
    ; changed GetLastInputInfo tick since the last own switch means the user did something.
    If _Cfg_GetSlideshowBreakOnAnyInput() Then
        Local $iLast = __Slideshow_GetLastInputTick()
        If $iLast <> 0 And $iLast <> $__g_iSSInputBaseline Then
            _Slideshow_Stop("break_any_input")
            Return
        EndIf
    EndIf

    Local $iTarget = _SS_Poll()
    If $iTarget = 0 Then Return
    If $iTarget = -1 Then
        _Slideshow_Stop("finished")
        Return
    EndIf

    ; Validate against the live desktop count (create/delete can change it mid-run).
    ; Skip invalid steps; stop only when the whole resolved selection is out of range.
    Local $iCount = _VD_GetCount()
    If $iTarget < 1 Or $iTarget > $iCount Then
        $__g_iSSInvalidStreak += 1
        If $__g_iSSInvalidStreak >= _SS_GetSeqLen() Then _Slideshow_Stop("sequence_invalid")
        Return
    EndIf
    $__g_iSSInvalidStreak = 0

    _NavigateTo($iTarget)
    __Slideshow_CaptureInputBaseline() ; own switch — re-baseline so it isn't seen as user input
    _Hooks_Fire("on_slideshow_step", "desktop=" & $iTarget & "|step=" & _SS_CurrentStep() & "|desktop_count=" & $iCount)
    ; Legacy back-compat: on_carousel_tick keeps firing on every slideshow step (Decision 1).
    _Hooks_Fire("on_carousel_tick", "desktop=" & $iTarget & "|desktop_count=" & $iCount)
EndFunc

; Name:        _Slideshow_Break
; Description: Runs the break rule for an input event; stops the slideshow when the
;              matching break condition is enabled. No-op when inactive.
; Parameters:  $sEvent - "manual_switch" | "widget_click" | "hotkey" | "any_input"
Func _Slideshow_Break($sEvent)
    If Not _SS_IsActive() Then Return
    If _SS_ShouldBreakOn($sEvent, _Cfg_GetSlideshowBreakOnManualSwitch(), _Cfg_GetSlideshowBreakOnWidgetClick(), _
            _Cfg_GetSlideshowBreakOnHotkey(), _Cfg_GetSlideshowBreakOnAnyInput()) Then
        _Slideshow_Stop("break_" & $sEvent)
    EndIf
EndFunc

; Name:        _Slideshow_NotifyDesktopChanged
; Description: Called from _RefreshIndex on every APPLIED desktop change. A change to a
;              desktop the slideshow did not command is treated as a manual switch.
Func _Slideshow_NotifyDesktopChanged()
    If Not _SS_IsActive() Then Return
    If $iDesktop <> _SS_ExpectedTarget() Then _Slideshow_Break("manual_switch")
EndFunc

; Name:        __Slideshow_GetLastInputTick
; Description: Returns the system's last-input tick (GetLastInputInfo dwTime), or 0 on failure.
Func __Slideshow_GetLastInputTick()
    Local $tLII = DllStructCreate("uint cbSize;dword dwTime")
    DllStructSetData($tLII, "cbSize", DllStructGetSize($tLII))
    Local $aRet = DllCall("user32.dll", "bool", "GetLastInputInfo", "struct*", $tLII)
    If @error Or Not IsArray($aRet) Or $aRet[0] = 0 Then Return 0
    Return DllStructGetData($tLII, "dwTime")
EndFunc

; Name:        __Slideshow_CaptureInputBaseline
; Description: Records the current last-input tick as the baseline for break-on-any-input.
Func __Slideshow_CaptureInputBaseline()
    $__g_iSSInputBaseline = __Slideshow_GetLastInputTick()
EndFunc

; Name:        _WM_ACTIVATE
; Description: WM handler for window activation; re-enforces topmost
; Parameters:  $hWnd, $iMsg, $wParam, $lParam - standard Windows message params
; Return:      $GUI_RUNDEFMSG
Func _WM_ACTIVATE($hWnd, $iMsg, $wParam, $lParam)
    _ForceTopMost()
    Return $GUI_RUNDEFMSG
EndFunc

; Name:        _WM_POSCHANGING
; Description: WM handler for window position changes; forces topmost z-order
; Parameters:  $hWnd, $iMsg, $wParam, $lParam - standard Windows message params
; Return:      $GUI_RUNDEFMSG
Func _WM_POSCHANGING($hWnd, $iMsg, $wParam, $lParam)
    Local $tPos = DllStructCreate("uint;uint;int;int;int;int;uint", $lParam)
    DllStructSetData($tPos, 2, $HWND_TOPMOST)
    Return $GUI_RUNDEFMSG
EndFunc

; Name:        _WM_CTLCOLOREDIT_Delegate
; Description: Delegates WM_CTLCOLOREDIT to rename dialog for dark input styling
; Parameters:  $hWnd, $iMsg, $wParam, $lParam - standard Windows message params
; Return:      Brush handle from _RD_WM_CTLCOLOREDIT
Func _WM_CTLCOLOREDIT_Delegate($hWnd, $iMsg, $wParam, $lParam)
    Return _RD_WM_CTLCOLOREDIT($hWnd, $iMsg, $wParam, $lParam)
EndFunc

; =============================================
; HOTKEY REGISTRATION
; =============================================

; Name:        _RegisterHotkeys
; Description: Registers all configured global hotkeys
Func _RegisterHotkeys()
    If Not _Cfg_GetHotkeysEnabled() Then Return
    Local $sKey, $i, $iRet
    $sKey = _Cfg_GetHotkeyNext()
    If $sKey <> "" Then
        $iRet = HotKeySet($sKey, "_HK_Next")
        If $iRet = 0 Then _Log_Warn("Hotkey registration failed: " & $sKey & " (next)")
    EndIf
    $sKey = _Cfg_GetHotkeyPrev()
    If $sKey <> "" Then
        $iRet = HotKeySet($sKey, "_HK_Prev")
        If $iRet = 0 Then _Log_Warn("Hotkey registration failed: " & $sKey & " (prev)")
    EndIf
    For $i = 1 To 9
        $sKey = _Cfg_GetHotkeyDesktop($i)
        If $sKey <> "" Then
            $iRet = HotKeySet($sKey, "_HK_Desktop" & $i)
            If $iRet = 0 Then _Log_Warn("Hotkey registration failed: " & $sKey & " (desktop " & $i & ")")
        EndIf
    Next
    $sKey = _Cfg_GetHotkeyToggleList()
    If $sKey <> "" Then
        $iRet = HotKeySet($sKey, "_HK_ToggleList")
        If $iRet = 0 Then _Log_Warn("Hotkey registration failed: " & $sKey & " (toggle list)")
    EndIf
    $sKey = _Cfg_GetHotkeyToggleLast()
    If $sKey <> "" Then
        $iRet = HotKeySet($sKey, "_HK_ToggleLast")
        If $iRet = 0 Then _Log_Warn("Hotkey registration failed: " & $sKey & " (toggle last)")
    EndIf
    $sKey = _Cfg_GetHotkeyMoveFollowNext()
    If $sKey <> "" Then
        $iRet = HotKeySet($sKey, "_HK_MoveFollowNext")
        If $iRet = 0 Then _Log_Warn("Hotkey registration failed: " & $sKey & " (move+follow next)")
    EndIf
    $sKey = _Cfg_GetHotkeyMoveFollowPrev()
    If $sKey <> "" Then
        $iRet = HotKeySet($sKey, "_HK_MoveFollowPrev")
        If $iRet = 0 Then _Log_Warn("Hotkey registration failed: " & $sKey & " (move+follow prev)")
    EndIf
    $sKey = _Cfg_GetHotkeyMoveNext()
    If $sKey <> "" Then
        $iRet = HotKeySet($sKey, "_HK_MoveNext")
        If $iRet = 0 Then _Log_Warn("Hotkey registration failed: " & $sKey & " (move next)")
    EndIf
    $sKey = _Cfg_GetHotkeyMovePrev()
    If $sKey <> "" Then
        $iRet = HotKeySet($sKey, "_HK_MovePrev")
        If $iRet = 0 Then _Log_Warn("Hotkey registration failed: " & $sKey & " (move prev)")
    EndIf
    $sKey = _Cfg_GetHotkeySendNewDesktop()
    If $sKey <> "" Then
        $iRet = HotKeySet($sKey, "_HK_SendNewDesktop")
        If $iRet = 0 Then _Log_Warn("Hotkey registration failed: " & $sKey & " (send new desktop)")
    EndIf
    $sKey = _Cfg_GetHotkeyPinWindow()
    If $sKey <> "" Then
        $iRet = HotKeySet($sKey, "_HK_PinWindow")
        If $iRet = 0 Then _Log_Warn("Hotkey registration failed: " & $sKey & " (pin window)")
    EndIf
    $sKey = _Cfg_GetHotkeyToggleWindowList()
    If $sKey <> "" Then
        $iRet = HotKeySet($sKey, "_HK_ToggleWindowList")
        If $iRet = 0 Then _Log_Warn("Hotkey registration failed: " & $sKey & " (toggle window list)")
    EndIf
    $sKey = _Cfg_GetHotkeyOpenSettings()
    If $sKey <> "" Then
        If HotKeySet($sKey, "_HK_OpenSettings") = 0 Then _Log_Warn("Hotkey failed: " & $sKey & " (settings)")
    EndIf
    $sKey = _Cfg_GetHotkeyAddDesktop()
    If $sKey <> "" Then
        $iRet = HotKeySet($sKey, "_HK_AddDesktop")
        If $iRet = 0 Then _Log_Warn("Hotkey registration failed: " & $sKey & " (add desktop)")
    EndIf
    $sKey = _Cfg_GetHotkeyDeleteDesktop()
    If $sKey <> "" Then
        $iRet = HotKeySet($sKey, "_HK_DeleteDesktop")
        If $iRet = 0 Then _Log_Warn("Hotkey registration failed: " & $sKey & " (delete desktop)")
    EndIf
    $sKey = _Cfg_GetHotkeyRenameDesktop()
    If $sKey <> "" Then
        $iRet = HotKeySet($sKey, "_HK_RenameDesktop")
        If $iRet = 0 Then _Log_Warn("Hotkey registration failed: " & $sKey & " (rename desktop)")
    EndIf
    $sKey = _Cfg_GetHotkeyCloseWindow()
    If $sKey <> "" Then
        $iRet = HotKeySet($sKey, "_HK_CloseWindow")
        If $iRet = 0 Then _Log_Warn("Hotkey registration failed: " & $sKey & " (close window)")
    EndIf
    $sKey = _Cfg_GetHotkeyMinimizeWindow()
    If $sKey <> "" Then
        $iRet = HotKeySet($sKey, "_HK_MinimizeWindow")
        If $iRet = 0 Then _Log_Warn("Hotkey registration failed: " & $sKey & " (minimize window)")
    EndIf
    $sKey = _Cfg_GetHotkeyToggleSlideshow()
    If $sKey <> "" Then
        $iRet = HotKeySet($sKey, "_HK_ToggleSlideshow")
        If $iRet = 0 Then _Log_Warn("Hotkey registration failed: " & $sKey & " (toggle slideshow)")
    EndIf
    $sKey = _Cfg_GetHotkeyTaskView()
    If $sKey <> "" Then
        $iRet = HotKeySet($sKey, "_HK_TaskView")
        If $iRet = 0 Then _Log_Warn("Hotkey registration failed: " & $sKey & " (task view)")
    EndIf
    $sKey = _Cfg_GetHotkeyToggleRules()
    If $sKey <> "" Then
        If HotKeySet($sKey, "_HK_ToggleRules") = 0 Then _Log_Warn("Hotkey failed: " & $sKey & " (toggle rules)")
    EndIf
    $sKey = _Cfg_GetHotkeyLoadNextProfile()
    If $sKey <> "" Then
        If HotKeySet($sKey, "_HK_LoadNextProfile") = 0 Then _Log_Warn("Hotkey failed: " & $sKey & " (next profile)")
    EndIf
    $sKey = _Cfg_GetHotkeyLoadPrevProfile()
    If $sKey <> "" Then
        If HotKeySet($sKey, "_HK_LoadPrevProfile") = 0 Then _Log_Warn("Hotkey failed: " & $sKey & " (prev profile)")
    EndIf
    $sKey = _Cfg_GetHotkeyToggleOsd()
    If $sKey <> "" Then
        If HotKeySet($sKey, "_HK_ToggleOsd") = 0 Then _Log_Warn("Hotkey failed: " & $sKey & " (toggle OSD)")
    EndIf
    $sKey = _Cfg_GetHotkeyToggleWidget()
    If $sKey <> "" Then
        If HotKeySet($sKey, "_HK_ToggleWidget") = 0 Then _Log_Warn("Hotkey failed: " & $sKey & " (toggle widget)")
    EndIf
    $sKey = _Cfg_GetHotkeyMaximizeWindow()
    If $sKey <> "" Then
        If HotKeySet($sKey, "_HK_MaximizeWindow") = 0 Then _Log_Warn("Hotkey failed: " & $sKey & " (maximize)")
    EndIf
    $sKey = _Cfg_GetHotkeyRestoreWindow()
    If $sKey <> "" Then
        If HotKeySet($sKey, "_HK_RestoreWindow") = 0 Then _Log_Warn("Hotkey failed: " & $sKey & " (restore)")
    EndIf
    $sKey = _Cfg_GetHotkeySwapDesktops()
    If $sKey <> "" Then
        If HotKeySet($sKey, "_HK_SwapDesktops") = 0 Then _Log_Warn("Hotkey failed: " & $sKey & " (swap desktops)")
    EndIf
    $sKey = _Cfg_GetHotkeyMoveDesktopNext()
    If $sKey <> "" Then
        If HotKeySet($sKey, "_HK_MoveDesktopNext") = 0 Then _Log_Warn("Hotkey failed: " & $sKey & " (move desktop next)")
    EndIf
    $sKey = _Cfg_GetHotkeyMoveDesktopPrev()
    If $sKey <> "" Then
        If HotKeySet($sKey, "_HK_MoveDesktopPrev") = 0 Then _Log_Warn("Hotkey failed: " & $sKey & " (move desktop prev)")
    EndIf
    $sKey = _Cfg_GetHotkeyGatherWindows()
    If $sKey <> "" Then
        If HotKeySet($sKey, "_HK_GatherWindows") = 0 Then _Log_Warn("Hotkey failed: " & $sKey & " (gather windows)")
    EndIf
    $sKey = _Cfg_GetHotkeyToggleSession()
    If $sKey <> "" Then
        If HotKeySet($sKey, "_HK_ToggleSession") = 0 Then _Log_Warn("Hotkey failed: " & $sKey & " (toggle session)")
    EndIf
    For $i = 1 To 9
        $sKey = _Cfg_GetHotkeyMoveToDesktop($i)
        If $sKey <> "" Then
            If HotKeySet($sKey, "_HK_MoveToDesktop" & $i) = 0 Then _Log_Warn("Hotkey failed: " & $sKey & " (move to desktop " & $i & ")")
        EndIf
    Next
EndFunc

; Name:        _UnregisterHotkeys
; Description: Unregisters all global hotkeys
Func _UnregisterHotkeys()
    Local $sKey, $i
    $sKey = _Cfg_GetHotkeyNext()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyPrev()
    If $sKey <> "" Then HotKeySet($sKey)
    For $i = 1 To 9
        $sKey = _Cfg_GetHotkeyDesktop($i)
        If $sKey <> "" Then HotKeySet($sKey)
    Next
    $sKey = _Cfg_GetHotkeyToggleList()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyToggleLast()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyMoveFollowNext()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyMoveFollowPrev()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyMoveNext()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyMovePrev()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeySendNewDesktop()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyPinWindow()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyToggleWindowList()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyOpenSettings()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyAddDesktop()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyDeleteDesktop()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyRenameDesktop()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyCloseWindow()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyMinimizeWindow()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyToggleSlideshow()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyTaskView()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyToggleRules()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyLoadNextProfile()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyLoadPrevProfile()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyToggleOsd()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyToggleWidget()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyMaximizeWindow()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyRestoreWindow()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeySwapDesktops()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyMoveDesktopNext()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyMoveDesktopPrev()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyGatherWindows()
    If $sKey <> "" Then HotKeySet($sKey)
    $sKey = _Cfg_GetHotkeyToggleSession()
    If $sKey <> "" Then HotKeySet($sKey)
    For $i = 1 To 9
        $sKey = _Cfg_GetHotkeyMoveToDesktop($i)
        If $sKey <> "" Then HotKeySet($sKey)
    Next
EndFunc

; Name:        _HK_Next
; Description: Hotkey callback to switch to next desktop (with wrap/auto-create)
Func _HK_Next()
    _Slideshow_Break("hotkey")
    Local $iCount = _VD_GetCount()
    Local $bAutoCreate = _Cfg_GetAutoCreateDesktop()
    ; Compute the target from the (optimistically-updated) index so rapid repeats chain.
    Local $iTarget = _Nav_NextTarget($iDesktop, $iCount, $bAutoCreate, _Cfg_GetWrapNavigation())
    If $iTarget = $iDesktop Then Return ; no move possible
    ; End-of-list autocreate: create first; a refused creation is a no-move.
    If $iDesktop >= $iCount And $bAutoCreate Then
        If _DoCreateDesktop() <= 0 Then Return
    EndIf
    _NavigateTo($iTarget)
EndFunc

; Name:        _HK_Prev
; Description: Hotkey callback to switch to previous desktop (with wrap)
Func _HK_Prev()
    _Slideshow_Break("hotkey")
    Local $iCount = _VD_GetCount()
    Local $iTarget = _Nav_PrevTarget($iDesktop, $iCount, _Cfg_GetWrapNavigation())
    If $iTarget = $iDesktop Then Return ; no move possible
    _NavigateTo($iTarget)
EndFunc

; Name:        __HK_GotoDesktop
; Description: Shared helper for direct desktop switching (1-9).
;              HotKeySet requires named function stubs, so each _HK_DesktopN
;              delegates here.
Func __HK_GotoDesktop($iNum)
    _Slideshow_Break("hotkey")
    If $iNum <= _VD_GetCount() Then
        _NavigateTo($iNum)
    EndIf
EndFunc

Func _HK_Desktop1()
    __HK_GotoDesktop(1)
EndFunc
Func _HK_Desktop2()
    __HK_GotoDesktop(2)
EndFunc
Func _HK_Desktop3()
    __HK_GotoDesktop(3)
EndFunc
Func _HK_Desktop4()
    __HK_GotoDesktop(4)
EndFunc
Func _HK_Desktop5()
    __HK_GotoDesktop(5)
EndFunc
Func _HK_Desktop6()
    __HK_GotoDesktop(6)
EndFunc
Func _HK_Desktop7()
    __HK_GotoDesktop(7)
EndFunc
Func _HK_Desktop8()
    __HK_GotoDesktop(8)
EndFunc
Func _HK_Desktop9()
    __HK_GotoDesktop(9)
EndFunc

; Name:        _HK_ToggleList
; Description: Hotkey callback to toggle the desktop list panel.
;              When pinned, this is a no-op (list stays open).
Func _HK_ToggleList()
    _Slideshow_Break("hotkey")
    _DL_Toggle($iTaskbarY, $iDesktop)
EndFunc

; Name:        _HK_OpenSettings
; Description: Global hotkey handler: opens the Settings dialog
Func _HK_OpenSettings()
    _Slideshow_Break("hotkey")
    If Not _CD_IsVisible() Then _CD_Show()
EndFunc

; Name:        _HK_ToggleLast
; Description: Hotkey callback to switch to the previously active desktop
Func _HK_ToggleLast()
    _Slideshow_Break("hotkey")
    If $iPrevDesktop > 0 And $iPrevDesktop <> $iDesktop And $iPrevDesktop <= _VD_GetCount() Then
        _Log_Debug("Hotkey: toggle last -> desktop " & $iPrevDesktop)
        _NavigateTo($iPrevDesktop)
    EndIf
EndFunc

Func __AppName()
    Return _i18n("Extra.app_name", "Desk Switcheroo")
EndFunc

Func __FormatDesktopName($iDesktop)
    Return _i18n_Format("Extra.desktop_name", "Desktop {1}", $iDesktop)
EndFunc

Func __FormatDesktopNameWithLabel($iDesktop, $sLabel)
    If $sLabel = "" Then Return __FormatDesktopName($iDesktop)
    Return _i18n_Format("Extra.desktop_name_with_label", "Desktop {1} ({2})", $iDesktop, $sLabel)
EndFunc

Func __FormatDesktopNameQuoted($iDesktop, $sLabel)
    If $sLabel = "" Then Return __FormatDesktopName($iDesktop)
    Return _i18n_Format("Extra.desktop_name_quoted", 'Desktop {1} ("{2}")', $iDesktop, $sLabel)
EndFunc

Func __FormatDesktopNameDash($iDesktop, $sLabel)
    If $sLabel = "" Then Return __FormatDesktopName($iDesktop)
    Return _i18n_Format("Extra.desktop_name_dash", "Desktop {1} — {2}", $iDesktop, $sLabel)
EndFunc

Func __GetWindowToastTitle($hWnd)
    Local $sTitle = WinGetTitle($hWnd)
    If $sTitle = "" Then $sTitle = _i18n("Extra.window_fallback", "Window")
    Return $sTitle
EndFunc

Func __ShowMovedWindowToast($hWnd, $iTargetDesktop)
    _Theme_Toast(_i18n_Format("Extra.window_move_toast", "{1} -> Desktop {2}", __GetWindowToastTitle($hWnd), $iTargetDesktop), _
        Default, Default, 1500, $TOAST_INFO)
EndFunc

; Name:        _HK_MoveFollowNext
; Description: Hotkey callback to move the active window to the next desktop and follow it
Func _HK_MoveFollowNext()
    _Slideshow_Break("hotkey")
    Local $hWnd = WinGetHandle("[ACTIVE]")
    If $hWnd = $gui Then Return
    Local $iCount = _VD_GetCount()
    Local $iTarget = $iDesktop + 1
    If $iTarget > $iCount Then
        If _Cfg_GetWrapNavigation() Then
            $iTarget = 1
        Else
            Return
        EndIf
    EndIf
    _Log_Debug("Hotkey: move+follow next -> window " & $hWnd & " to desktop " & $iTarget)
    _VD_MoveWindowToDesktop($hWnd, $iTarget)
    _NavigateTo($iTarget)
    If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyWindowMoved() Then
        __ShowMovedWindowToast($hWnd, $iTarget)
    EndIf
EndFunc

; Name:        _HK_MoveFollowPrev
; Description: Hotkey callback to move the active window to the previous desktop and follow it
Func _HK_MoveFollowPrev()
    _Slideshow_Break("hotkey")
    Local $hWnd = WinGetHandle("[ACTIVE]")
    If $hWnd = $gui Then Return
    Local $iCount = _VD_GetCount()
    Local $iTarget = $iDesktop - 1
    If $iTarget < 1 Then
        If _Cfg_GetWrapNavigation() Then
            $iTarget = $iCount
        Else
            Return
        EndIf
    EndIf
    _Log_Debug("Hotkey: move+follow prev -> window " & $hWnd & " to desktop " & $iTarget)
    _VD_MoveWindowToDesktop($hWnd, $iTarget)
    _NavigateTo($iTarget)
    If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyWindowMoved() Then
        __ShowMovedWindowToast($hWnd, $iTarget)
    EndIf
EndFunc

; Name:        _HK_MoveNext
; Description: Hotkey callback to move the active window to the next desktop (stay on current)
Func _HK_MoveNext()
    _Slideshow_Break("hotkey")
    Local $hWnd = WinGetHandle("[ACTIVE]")
    If $hWnd = $gui Then Return
    Local $iCount = _VD_GetCount()
    Local $iTarget = $iDesktop + 1
    If $iTarget > $iCount Then
        If _Cfg_GetWrapNavigation() Then
            $iTarget = 1
        Else
            Return
        EndIf
    EndIf
    _Log_Debug("Hotkey: move next -> window " & $hWnd & " to desktop " & $iTarget)
    _VD_MoveWindowToDesktop($hWnd, $iTarget)
    If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyWindowMoved() Then
        __ShowMovedWindowToast($hWnd, $iTarget)
    EndIf
EndFunc

; Name:        _HK_MovePrev
; Description: Hotkey callback to move the active window to the previous desktop (stay on current)
Func _HK_MovePrev()
    _Slideshow_Break("hotkey")
    Local $hWnd = WinGetHandle("[ACTIVE]")
    If $hWnd = $gui Then Return
    Local $iCount = _VD_GetCount()
    Local $iTarget = $iDesktop - 1
    If $iTarget < 1 Then
        If _Cfg_GetWrapNavigation() Then
            $iTarget = $iCount
        Else
            Return
        EndIf
    EndIf
    _Log_Debug("Hotkey: move prev -> window " & $hWnd & " to desktop " & $iTarget)
    _VD_MoveWindowToDesktop($hWnd, $iTarget)
    If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyWindowMoved() Then
        __ShowMovedWindowToast($hWnd, $iTarget)
    EndIf
EndFunc

; Name:        _HK_SendNewDesktop
; Description: Hotkey callback to create a new desktop and move the active window to it
Func _HK_SendNewDesktop()
    _Slideshow_Break("hotkey")
    Local $hWnd = WinGetHandle("[ACTIVE]")
    If $hWnd = $gui Then Return
    If _VD_GetCount() >= _GetDesktopLimit() Then
        _Theme_Toast(_i18n("Toasts.toast_desktop_limit", "Desktop limit reached"), Default, Default, 1500, $TOAST_WARNING)
        Return
    EndIf
    _Log_Debug("Hotkey: send to new desktop -> window " & $hWnd)
    _VD_CreateDesktop() ; count cache refreshed synchronously; the new desktop exists for the move below (R10)
    If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyDesktopCreated() Then
        _Theme_Toast(_i18n_Format("Toasts.toast_desktop_created", "Desktop {1} created", _VD_GetCount()), Default, Default, 1500, $TOAST_SUCCESS)
    EndIf
    Local $iNewDesk = _VD_GetCount()
    _VD_MoveWindowToDesktop($hWnd, $iNewDesk)
    _RefreshIndex()
    If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyWindowMoved() Then
        __ShowMovedWindowToast($hWnd, $iNewDesk)
    EndIf
EndFunc

; Name:        _HK_PinWindow
; Description: Hotkey callback to toggle pin state of the active window across all desktops
Func _HK_PinWindow()
    _Slideshow_Break("hotkey")
    If Not _Cfg_GetPinningEnabled() Then Return
    Local $hWnd = WinGetHandle("[ACTIVE]")
    If $hWnd = $gui Then Return
    _Log_Debug("Hotkey: toggle pin window -> " & $hWnd)
    Local $bPinned = _VD_TogglePinWindow($hWnd)
    If _Cfg_GetNotificationsEnabled() And $bPinned And _Cfg_GetNotifyWindowPinned() Then
        _Theme_Toast(_i18n("Toasts.toast_window_pinned", "Window pinned to all desktops"), Default, Default, 1500, $TOAST_INFO)
    ElseIf _Cfg_GetNotificationsEnabled() And Not $bPinned And _Cfg_GetNotifyWindowUnpinned() Then
        _Theme_Toast(_i18n("Toasts.toast_window_unpinned", "Window unpinned"), Default, Default, 1500, $TOAST_INFO)
    EndIf
EndFunc

; Name:        _HK_ToggleWindowList
; Description: Hotkey callback to toggle the window list panel
Func _HK_ToggleWindowList()
    _Slideshow_Break("hotkey")
    If Not _Cfg_GetWindowListEnabled() Then Return
    _Log_Debug("Hotkey: toggle window list")
    _WL_Toggle($iDesktop)
EndFunc

; Name:        _HK_TaskView
; Description: Hotkey callback to open Windows Task View (simulates Win+Tab)
Func _HK_TaskView()
    _Slideshow_Break("hotkey")
    _Log_Debug("Hotkey: task view")
    Send("#{TAB}")
EndFunc

Func _HK_ToggleRules()
    _Slideshow_Break("hotkey")
    _Log_Debug("Hotkey: toggle rules")
    _Cfg_SetRulesEnabled(Not _Cfg_GetRulesEnabled())
    ; Persist first so _WR_LoadRules reads current rule_N rows from disk, and _WR_Start's
    ; getter-based enabled/interval check sees the just-toggled in-memory state.
    _Cfg_Save()
    If _Cfg_GetRulesEnabled() Then
        _WR_Start()
        _Theme_Toast(_i18n("Extra.toast_rules_enabled", "Rules engine enabled"), Default, Default, 1500, $TOAST_SUCCESS)
    Else
        _WR_Stop()
        _Theme_Toast(_i18n("Extra.toast_rules_disabled", "Rules engine disabled"), Default, Default, 1500, $TOAST_INFO)
    EndIf
EndFunc

Func _HK_LoadNextProfile()
    _Slideshow_Break("hotkey")
    _Log_Debug("Hotkey: load next profile")
    Local $sList = _Prof_ListProfiles()
    If $sList = "" Then Return
    Local $aProfiles = StringSplit($sList, "|")
    ; Find current profile index and advance (wrap around)
    ; Simple: just load the next one in alphabetical order
    Static Local $s_iProfileIdx = 0
    $s_iProfileIdx += 1
    If $s_iProfileIdx > $aProfiles[0] Then $s_iProfileIdx = 1
    _Prof_LoadProfile($aProfiles[$s_iProfileIdx])
    _Theme_Toast(_i18n_Format("Extra.toast_profile_loaded", "Profile: {1}", $aProfiles[$s_iProfileIdx]), Default, Default, 1500, $TOAST_INFO)
    _RefreshIndex()
EndFunc

Func _HK_LoadPrevProfile()
    _Slideshow_Break("hotkey")
    _Log_Debug("Hotkey: load prev profile")
    Local $sList = _Prof_ListProfiles()
    If $sList = "" Then Return
    Local $aProfiles = StringSplit($sList, "|")
    Static Local $s_iProfileIdx2 = 0
    $s_iProfileIdx2 -= 1
    If $s_iProfileIdx2 < 1 Then $s_iProfileIdx2 = $aProfiles[0]
    _Prof_LoadProfile($aProfiles[$s_iProfileIdx2])
    _Theme_Toast(_i18n_Format("Extra.toast_profile_loaded", "Profile: {1}", $aProfiles[$s_iProfileIdx2]), Default, Default, 1500, $TOAST_INFO)
    _RefreshIndex()
EndFunc

Func _HK_ToggleOsd()
    _Slideshow_Break("hotkey")
    _Log_Debug("Hotkey: toggle OSD")
    _Cfg_SetOsdEnabled(Not _Cfg_GetOsdEnabled())
    If _Cfg_GetOsdEnabled() Then
        _Theme_Toast(_i18n("Extra.toast_osd_enabled", "OSD enabled"), Default, Default, 1500, $TOAST_SUCCESS)
    Else
        _Theme_Toast(_i18n("Extra.toast_osd_disabled", "OSD disabled"), Default, Default, 1500, $TOAST_INFO)
    EndIf
    _Cfg_Save()
EndFunc

Func _HK_ToggleWidget()
    _Slideshow_Break("hotkey")
    _Log_Debug("Hotkey: toggle widget")
    If BitAND(WinGetState($gui), 2) Then ; visible
        GUISetState(@SW_HIDE, $gui)
    Else
        GUISetState(@SW_SHOWNOACTIVATE, $gui)
        _ForceTopMost()
    EndIf
EndFunc

Func _HK_MaximizeWindow()
    _Slideshow_Break("hotkey")
    _Log_Debug("Hotkey: maximize window")
    Local $hFg = WinGetHandle("[ACTIVE]")
    If $hFg <> 0 Then WinSetState($hFg, "", @SW_MAXIMIZE)
EndFunc

Func _HK_RestoreWindow()
    _Slideshow_Break("hotkey")
    _Log_Debug("Hotkey: restore window")
    Local $hFg = WinGetHandle("[ACTIVE]")
    If $hFg <> 0 Then WinSetState($hFg, "", @SW_RESTORE)
EndFunc

Func _HK_SwapDesktops()
    _Slideshow_Break("hotkey")
    _Log_Debug("Hotkey: swap desktops (current <-> previous)")
    If $iPrevDesktop > 0 And $iPrevDesktop <= _VD_GetCount() Then
        If _Labels_IsSyncEnabled() Then _Labels_SyncFromOS()
        _VD_SwapDesktops($iDesktop, $iPrevDesktop)
        _Labels_Swap($iDesktop, $iPrevDesktop, True)
        _RequestDeferredRefresh()
    EndIf
EndFunc

Func __MoveCurrentDesktopBy($iDelta)
    Local $iCount = _VD_GetCount()
    Local $iTarget = $iDesktop + $iDelta
    If $iTarget < 1 Or $iTarget > $iCount Then Return

    If _Labels_IsSyncEnabled() Then _Labels_SyncFromOS()
    _Log_Debug("Hotkey: move current desktop " & $iDesktop & " -> position " & $iTarget)
    _VD_SwapDesktops($iDesktop, $iTarget)
    _Labels_Swap($iDesktop, $iTarget, True)
    _NavigateTo($iTarget)
EndFunc

Func _HK_MoveDesktopNext()
    _Slideshow_Break("hotkey")
    __MoveCurrentDesktopBy(1)
EndFunc

Func _HK_MoveDesktopPrev()
    _Slideshow_Break("hotkey")
    __MoveCurrentDesktopBy(-1)
EndFunc

Func __IsInternalDeskSwitcherooWindow($hWnd)
    If $hWnd = 0 Then Return False
    If $gui <> 0 And $hWnd = $gui Then Return True
    If _CM_IsVisible() And $hWnd = _CM_GetGUI() Then Return True
    If _DL_IsVisible() And $hWnd = _DL_GetGUI() Then Return True
    If _DL_CtxIsVisible() And $hWnd = _DL_CtxGetGUI() Then Return True
    If _DL_ColorPickerIsVisible() And $hWnd = _DL_ColorPickerGetGUI() Then Return True
    If _DL_MoveMenuIsVisible() And $hWnd = _DL_MoveMenuGetGUI() Then Return True
    If _DL_ThumbIsVisible() And $hWnd = _DL_ThumbGetGUI() Then Return True
    If _WL_IsVisible() And $hWnd = _WL_GetGUI() Then Return True
    If _WL_CtxIsVisible() And $hWnd = _WL_CtxGetGUI() Then Return True
    If _WL_SendToIsVisible() And $hWnd = _WL_SendToGetGUI() Then Return True
    If _RD_IsVisible() And $hWnd = _RD_GetGUI() Then Return True
    If _CD_IsVisible() And $hWnd = _CD_GetGUI() Then Return True
    Return False
EndFunc

Func _MoveTrackedWindowToDesktop($iTargetDesktop)
    If $iTargetDesktop < 1 Then Return False
    If $hMoveWindowTarget = 0 Then Return False

    Local $hTarget = $hMoveWindowTarget
    $hMoveWindowTarget = 0

    If __IsInternalDeskSwitcherooWindow($hTarget) Then Return False

    _Log_Debug("Move tracked window -> desktop " & $iTargetDesktop & " (hwnd=" & $hTarget & ")")
    Return _VD_MoveWindowToDesktop($hTarget, $iTargetDesktop)
EndFunc

Func _MoveCurrentDesktopWindowsToDesktop($iTargetDesktop)
    If $iTargetDesktop < 1 Then Return 0

    Local $iSourceDesktop = _VD_GetCurrent()
    If $iSourceDesktop < 1 Or $iSourceDesktop = $iTargetDesktop Then Return 0

    Local $aWins = _VD_EnumWindowsOnDesktop($iSourceDesktop)
    If Not IsArray($aWins) Or $aWins[0] < 1 Then Return 0

    Local $iMoved = 0
    Local $w
    For $w = 1 To $aWins[0]
        Local $hWnd = $aWins[$w]
        If $hWnd = 0 Or __IsInternalDeskSwitcherooWindow($hWnd) Then ContinueLoop
        If _VD_MoveWindowToDesktop($hWnd, $iTargetDesktop) Then $iMoved += 1
    Next

    _Log_Info("Move current desktop windows: moved=" & $iMoved & " from " & $iSourceDesktop & " to " & $iTargetDesktop)
    If _WL_IsVisible() Then _WL_Refresh($iDesktop)
    Return $iMoved
EndFunc

Func _GatherWindowsToCurrentDesktop()
    _Log_Debug("Gather: all windows to current desktop")
    Local $iCur = _VD_GetCurrent()
    If $iCur < 1 Then Return

    ; R13: one system enumeration total. _VD_EnumWindowsAllDesktops (t1-f4) does a single
    ; EnumWindows + one desktop-number pass, returning every top-level window pre-tagged with its
    ; desktop (child/owned windows and pinned/unknown already filtered out). The prior version
    ; called _VD_EnumWindowsOnDesktop() once PER desktop — each a full system EnumWindows — which
    ; froze the UI 0.5-2s with several populated desktops.
    Local $aAll = _VD_EnumWindowsAllDesktops()
    If Not IsArray($aAll) Then Return

    Local $iMoved = 0
    Local $i
    For $i = 1 To $aAll[0][0]
        Local $hWnd = $aAll[$i][0]
        If $hWnd = 0 Then ContinueLoop
        If $aAll[$i][1] = $iCur Then ContinueLoop ; already on the current desktop
        If __IsInternalDeskSwitcherooWindow($hWnd) Then ContinueLoop
        If _VD_MoveWindowToDesktop($hWnd, $iCur) Then $iMoved += 1
    Next

    _Log_Info("Gather: moved " & $iMoved & " windows to desktop " & $iCur)
    _Theme_Toast(_i18n("Extra.toast_windows_gathered", "All windows gathered"), Default, Default, 1500, $TOAST_SUCCESS)
    If _WL_IsVisible() Then _WL_Refresh($iCur)
EndFunc

Func _HK_GatherWindows()
    _Slideshow_Break("hotkey")
    _Log_Debug("Hotkey: gather all windows to current desktop")
    _GatherWindowsToCurrentDesktop()
EndFunc

Func _HK_ToggleSession()
    _Slideshow_Break("hotkey")
    _Log_Debug("Hotkey: toggle session restore")
    _Cfg_SetSessionRestoreEnabled(Not _Cfg_GetSessionRestoreEnabled())
    If _Cfg_GetSessionRestoreEnabled() Then
        _Theme_Toast(_i18n("Extra.toast_session_enabled", "Session restore enabled"), Default, Default, 1500, $TOAST_SUCCESS)
    Else
        _Theme_Toast(_i18n("Extra.toast_session_disabled", "Session restore disabled"), Default, Default, 1500, $TOAST_INFO)
    EndIf
    _Cfg_Save()
EndFunc

; Move-to-desktop hotkey stubs (1-9) — same pattern as HK_Desktop1-9
Func __HK_MoveToDesktop($iNum)
    _Slideshow_Break("hotkey")
    If $iNum <= _VD_GetCount() Then
        Local $hFg = WinGetHandle("[ACTIVE]")
        If $hFg <> 0 Then
            _VD_MoveWindowToDesktop($hFg, $iNum)
            If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyWindowMoved() Then
                _Theme_Toast(_i18n_Format("Toasts.toast_window_sent", "Window sent to Desktop {1}", $iNum), Default, Default, 1500, $TOAST_INFO)
            EndIf
            _Hooks_Fire("on_window_move", "desktop=" & $iNum & "|window_title=" & WinGetTitle($hFg) & "|window_process=")
        EndIf
    EndIf
EndFunc
Func _HK_MoveToDesktop1()
    __HK_MoveToDesktop(1)
EndFunc
Func _HK_MoveToDesktop2()
    __HK_MoveToDesktop(2)
EndFunc
Func _HK_MoveToDesktop3()
    __HK_MoveToDesktop(3)
EndFunc
Func _HK_MoveToDesktop4()
    __HK_MoveToDesktop(4)
EndFunc
Func _HK_MoveToDesktop5()
    __HK_MoveToDesktop(5)
EndFunc
Func _HK_MoveToDesktop6()
    __HK_MoveToDesktop(6)
EndFunc
Func _HK_MoveToDesktop7()
    __HK_MoveToDesktop(7)
EndFunc
Func _HK_MoveToDesktop8()
    __HK_MoveToDesktop(8)
EndFunc
Func _HK_MoveToDesktop9()
    __HK_MoveToDesktop(9)
EndFunc

; Name:        _HK_AddDesktop
; Description: Hotkey callback to create a new virtual desktop
Func _HK_AddDesktop()
    _Slideshow_Break("hotkey")
    If _VD_GetCount() >= _GetDesktopLimit() Then
        _Theme_Toast(_i18n("Toasts.toast_desktop_limit", "Desktop limit reached"), Default, Default, 1500, $TOAST_WARNING)
        Return
    EndIf
    _Log_Debug("Hotkey: add desktop")
    _VD_CreateDesktop() ; count cache refreshed synchronously — no blocking settle needed (R10)
    If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyDesktopCreated() Then
        _Theme_Toast(_i18n_Format("Toasts.toast_desktop_created", "Desktop {1} created", _VD_GetCount()), Default, Default, 1500, $TOAST_SUCCESS)
    EndIf
    _RequestDeferredRefresh()
EndFunc

; Name:        _HK_DeleteDesktop
; Description: Hotkey callback to delete the current virtual desktop
Func _HK_DeleteDesktop()
    _Slideshow_Break("hotkey")
    If _VD_GetCount() <= 1 Then
        _Theme_Confirm(_i18n("Dialogs.confirm_cannot_delete_title", "Cannot Delete"), _i18n("Dialogs.confirm_cannot_delete_msg", "This is the last desktop."))
        Return
    EndIf
    Local $sDelCurName = _Labels_Load($iDesktop)
    Local $sDelCurLabel = __FormatDesktopNameQuoted($iDesktop, $sDelCurName)
    If _Cfg_GetConfirmDelete() And Not _Theme_Confirm(_i18n_Format("Dialogs.confirm_delete_title", "Delete {1}?", $sDelCurLabel), _
            _i18n("Dialogs.confirm_delete_msg", "Windows will be moved to an adjacent desktop.")) Then Return
    _Log_Debug("Hotkey: delete desktop " & $iDesktop)
    Local $iOldCount = _VD_GetCount()
    Local $iRemoved = $iDesktop
    Local $aSnap = _Labels_SnapshotLabels($iOldCount)
    _VD_RemoveDesktop($iDesktop)
    ; Snapshot-based label shift is timing-independent; count cache refreshes synchronously (R10).
    _Labels_RemoveAndShift($iRemoved, $iOldCount, $aSnap)
    If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyDesktopDeleted() Then
        _Theme_Toast(_i18n("Toasts.toast_desktop_deleted", "Desktop deleted"), Default, Default, 1500, $TOAST_INFO)
    EndIf
    _RequestDeferredRefresh()
EndFunc

; Name:        _HK_RenameDesktop
; Description: Hotkey callback to open rename dialog for the current desktop
Func _HK_RenameDesktop()
    _Slideshow_Break("hotkey")
    _Log_Debug("Hotkey: rename desktop " & $iDesktop)
    $iRenameTarget = $iDesktop
    _RD_Show($iDesktop, $iTaskbarY)
EndFunc

; Name:        _HK_CloseWindow
; Description: Hotkey callback to close the active window
Func _HK_CloseWindow()
    _Slideshow_Break("hotkey")
    Local $hWnd = WinGetHandle("[ACTIVE]")
    If $hWnd = $gui Then Return
    _Log_Debug("Hotkey: close window -> " & $hWnd)
    WinClose($hWnd)
EndFunc

; Name:        _HK_MinimizeWindow
; Description: Hotkey callback to minimize the active window
Func _HK_MinimizeWindow()
    _Slideshow_Break("hotkey")
    Local $hWnd = WinGetHandle("[ACTIVE]")
    If $hWnd = $gui Then Return
    _Log_Debug("Hotkey: minimize window -> " & $hWnd)
    WinSetState($hWnd, "", @SW_MINIMIZE)
EndFunc

Func _HK_ToggleSlideshow()
    _Slideshow_Toggle()
EndFunc

; About dialog extracted to includes\AboutDialog.au3


; =============================================
; TRAY ICON MODE
; =============================================

; Name:        _InitTrayMode
; Description: Initialize system tray icon and menu, hide widget
Func _InitTrayMode()
    $__g_bTrayMode = True
    GUISetState(@SW_HIDE, $gui)
    Opt("TrayMenuMode", 3) ; no default menu items

    ; Reset item handles
    $__g_iTrayToggleList = 0
    $__g_iTrayEditLabel = 0
    $__g_iTrayAddDesktop = 0
    $__g_iTrayDelDesktop = 0
    $__g_iTraySlideshow = 0
    $__g_hTrayDesktopMenu = 0
    $__g_hTrayMoveMenu = 0
    $__g_iTrayDesktopSubCount = 0
    $__g_iTrayMoveSubCount = 0

    ; Build menu conditionally based on settings
    Local $bHasTopSection = False
    If _Cfg_GetTrayMenuShowList() Then
        $__g_iTrayToggleList = TrayCreateItem(_i18n("Tray.tray_show_list", "Show Desktop List"))
        $bHasTopSection = True
    EndIf
    If _Cfg_GetTrayMenuShowEdit() Then
        $__g_iTrayEditLabel = TrayCreateItem(_i18n("Tray.tray_edit_label", "Rename Desktop"))
        $bHasTopSection = True
    EndIf
    If $bHasTopSection Then TrayCreateItem("")

    Local $bHasMidSection = False
    If _Cfg_GetTrayMenuShowAdd() Then
        $__g_iTrayAddDesktop = TrayCreateItem(_i18n("Tray.tray_add_desktop", "Add Desktop"))
        $bHasMidSection = True
    EndIf
    If _Cfg_GetTrayMenuShowDelete() Then
        $__g_iTrayDelDesktop = TrayCreateItem(_i18n("Tray.tray_delete_desktop", "Delete Desktop"))
        $bHasMidSection = True
    EndIf

    ; Desktop quick-switch submenu
    If _Cfg_GetTrayMenuShowDesktopSub() Then
        $__g_hTrayDesktopMenu = TrayCreateMenu(_i18n("Tray.tray_desktop_submenu", "Switch to Desktop"))
        _UpdateTrayDesktopSubmenu()
        $bHasMidSection = True
    EndIf

    ; Move window submenu
    If _Cfg_GetTrayMenuShowMoveWindow() Then
        $__g_hTrayMoveMenu = TrayCreateMenu(_i18n("Tray.tray_move_submenu", "Move Window to"))
        _UpdateTrayMoveSubmenu()
        $bHasMidSection = True
    EndIf

    If $bHasMidSection Then TrayCreateItem("")

    If _Cfg_GetSlideshowEnabled() Then
        $__g_iTraySlideshow = TrayCreateItem(_i18n("Tray.tray_toggle_slideshow", "Toggle Slideshow"))
    EndIf
    $__g_iTraySettings = TrayCreateItem(_i18n("Tray.tray_settings", "Settings"))
    $__g_iTrayAbout = TrayCreateItem(_i18n("Tray.tray_about", "About"))
    TrayCreateItem("")
    $__g_iTrayQuit = TrayCreateItem(_i18n("Tray.tray_quit", "Quit"))

    ; Validate tray menu creation
    If $__g_iTraySettings = 0 Or $__g_iTrayQuit = 0 Then
        _Log_Error("Tray menu creation failed")
        $__g_bTrayMode = False
        GUISetState(@SW_SHOW, $gui)
        Return
    EndIf

    ; Configure which clicks show the context menu
    Local $iClickMask = 2 ; right-click always shows menu
    If _Cfg_GetTrayLeftClick() = "menu" Then $iClickMask = BitOR($iClickMask, 1)
    If _Cfg_GetTrayDoubleClick() = "menu" Then $iClickMask = BitOR($iClickMask, 4)
    TraySetClick($iClickMask)

    ; Set tooltip and icon
    _UpdateTrayTooltip()
    If FileExists(@ScriptDir & "\assets\desk_switcheroo.ico") Then
        TraySetIcon(@ScriptDir & "\assets\desk_switcheroo.ico")
    EndIf
    TraySetState(1)

    ; Register middle-click handler if needed
    If _Cfg_GetTrayMiddleClick() <> "nothing" Then
        GUIRegisterMsg(0x0401, "_WM_TrayNotify")
    EndIf
EndFunc

; Name:        _UpdateTrayTooltip
; Description: Builds and sets the tray tooltip with optional label and count
Func _UpdateTrayTooltip()
    If Not $__g_bTrayMode Then Return
    Local $sTip = _i18n_Format("Tray.tray_tooltip", "Desk Switcheroo - Desktop {1}", $iDesktop)
    If _Cfg_GetTrayTooltipShowLabel() Then
        Local $sLabel = _Labels_Load($iDesktop)
        If $sLabel <> "" Then $sTip &= " " & ChrW(0x2014) & " " & $sLabel
    EndIf
    If _Cfg_GetTrayTooltipShowCount() Then
        $sTip &= " (" & $iDesktop & "/" & _VD_GetCount() & ")"
    EndIf
    If StringLen($sTip) > 127 Then $sTip = StringLeft($sTip, 127)
    TraySetToolTip($sTip)
EndFunc

; Name:        _UpdateTrayDesktopSubmenu
; Description: Rebuilds the desktop quick-switch submenu items
Func _UpdateTrayDesktopSubmenu()
    If $__g_hTrayDesktopMenu = 0 Then Return
    Local $i
    For $i = 1 To $__g_iTrayDesktopSubCount
        TrayItemDelete($__g_aTrayDesktopItems[$i])
    Next
    Local $iCount = _VD_GetCount()
    If $iCount > 50 Then $iCount = 50
    $__g_iTrayDesktopSubCount = $iCount
    For $i = 1 To $iCount
        Local $sLabel = _Labels_Load($i)
        Local $sText = __FormatDesktopNameDash($i, $sLabel)
        $__g_aTrayDesktopItems[$i] = TrayCreateItem($sText, $__g_hTrayDesktopMenu)
        If $i = $iDesktop Then TrayItemSetState($__g_aTrayDesktopItems[$i], $TRAY_CHECKED)
    Next
EndFunc

; Name:        _UpdateTrayMoveSubmenu
; Description: Rebuilds the move-window-to submenu items
Func _UpdateTrayMoveSubmenu()
    If $__g_hTrayMoveMenu = 0 Then Return
    Local $i
    For $i = 1 To $__g_iTrayMoveSubCount
        TrayItemDelete($__g_aTrayMoveItems[$i])
    Next
    Local $iCount = _VD_GetCount()
    If $iCount > 50 Then $iCount = 50
    $__g_iTrayMoveSubCount = $iCount
    For $i = 1 To $iCount
        Local $sLabel = _Labels_Load($i)
        Local $sText = __FormatDesktopNameDash($i, $sLabel)
        $__g_aTrayMoveItems[$i] = TrayCreateItem($sText, $__g_hTrayMoveMenu)
    Next
EndFunc

; Name:        _DispatchTrayAction
; Description: Centralized action dispatcher for tray click actions
Func _DispatchTrayAction($sAction)
    Switch $sAction
        Case "toggle_list"
            _DL_Toggle($iTaskbarY, $iDesktop)
        Case "settings"
            _CD_Show()
        Case "next_desktop"
            Local $iCount = _VD_GetCount()
            Local $iTargetTray = _Nav_NextTarget($iDesktop, $iCount, False, _Cfg_GetWrapNavigation())
            If $iTargetTray <> $iDesktop Then _NavigateTo($iTargetTray)
        Case "add_desktop"
            If _VD_GetCount() < _GetDesktopLimit() Then
                _VD_CreateDesktop() ; count cache refreshed synchronously — no blocking settle (R10)
                If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyDesktopCreated() Then
                    _Theme_Toast(_i18n_Format("Toasts.toast_desktop_created", "Desktop {1} created", _VD_GetCount()), Default, Default, 1500, $TOAST_SUCCESS)
                EndIf
                _RequestDeferredRefresh()
            EndIf
        Case "toggle_slideshow"
            _Slideshow_Toggle()
    EndSwitch
EndFunc

; Name:        _WM_TrayNotify
; Description: Handles tray icon middle-click via Windows message callback
Func _WM_TrayNotify($hWnd, $iMsg, $wParam, $lParam)
    #forceref $hWnd, $iMsg, $wParam
    If $lParam = 0x0208 Then ; WM_MBUTTONUP
        _DispatchTrayAction(_Cfg_GetTrayMiddleClick())
    EndIf
    Return $GUI_RUNDEFMSG
EndFunc

; Name:        _CheckTraySubmenus
; Description: Handles clicks on dynamic tray submenu items
Func _CheckTraySubmenus($iTrayMsg)
    Local $i
    ; Desktop quick-switch submenu
    For $i = 1 To $__g_iTrayDesktopSubCount
        If $iTrayMsg = $__g_aTrayDesktopItems[$i] Then
            _NavigateTo($i)
            Return
        EndIf
    Next
    ; Move window submenu
    For $i = 1 To $__g_iTrayMoveSubCount
        If $iTrayMsg = $__g_aTrayMoveItems[$i] Then
            Local $hWin = WinGetHandle("[ACTIVE]")
            If $hWin <> 0 Then
                _VD_MoveWindowToDesktop($hWin, $i)
                If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyWindowMoved() Then
                    _Theme_Toast(_i18n_Format("Toasts.toast_window_sent", "Window sent to Desktop {1}", $i), Default, Default, 1500, $TOAST_INFO)
                EndIf
            EndIf
            Return
        EndIf
    Next
EndFunc

; Name:        _CheckTrayMessages
; Description: Poll tray menu for clicks and dispatch actions
Func _CheckTrayMessages()
    If Not $__g_bTrayMode Then Return

    ; Handle debounced left-click (fires after 200ms if no double-click followed)
    If $__g_bTrayClickPending And TimerDiff($__g_hTrayClickTimer) > 200 Then
        $__g_bTrayClickPending = False
        _DispatchTrayAction(_Cfg_GetTrayLeftClick())
    EndIf

    Local $iTrayMsg = TrayGetMsg()

    ; Handle tray event constants (click differentiation)
    Switch $iTrayMsg
        Case $TRAY_EVENT_PRIMARYDOUBLE
            ; Cancel pending single-click and dispatch double-click action
            $__g_bTrayClickPending = False
            Local $sDoubleAction = _Cfg_GetTrayDoubleClick()
            If $sDoubleAction <> "menu" Then _DispatchTrayAction($sDoubleAction)
            Return
        Case $TRAY_EVENT_PRIMARYUP
            Local $sLeftAction = _Cfg_GetTrayLeftClick()
            If $sLeftAction <> "menu" Then
                ; If double-click also has a non-menu action, debounce to avoid both firing
                If _Cfg_GetTrayDoubleClick() <> "menu" And _Cfg_GetTrayDoubleClick() <> "nothing" Then
                    $__g_bTrayClickPending = True
                    $__g_hTrayClickTimer = TimerInit()
                Else
                    _DispatchTrayAction($sLeftAction)
                EndIf
            EndIf
            Return
    EndSwitch

    ; Handle standard menu item clicks
    Switch $iTrayMsg
        Case 0
            Return
        Case $__g_iTrayToggleList
            If $__g_iTrayToggleList <> 0 Then _DL_Toggle($iTaskbarY, $iDesktop)
        Case $__g_iTrayEditLabel
            If $__g_iTrayEditLabel <> 0 Then
                $iRenameTarget = $iDesktop
                _RD_Show($iDesktop, $iTaskbarY)
            EndIf
        Case $__g_iTrayAddDesktop
            If $__g_iTrayAddDesktop <> 0 Then
                If _VD_GetCount() >= _GetDesktopLimit() Then
                    _Theme_Toast(_i18n("Toasts.toast_desktop_limit", "Desktop limit reached"), Default, Default, 1500, $TOAST_WARNING)
                Else
                    _VD_CreateDesktop() ; count cache refreshed synchronously — no blocking settle (R10)
                    If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyDesktopCreated() Then
                        _Theme_Toast(_i18n_Format("Toasts.toast_desktop_created", "Desktop {1} created", _VD_GetCount()), Default, Default, 1500, $TOAST_SUCCESS)
                    EndIf
                    _RequestDeferredRefresh()
                EndIf
            EndIf
        Case $__g_iTrayDelDesktop
            If $__g_iTrayDelDesktop <> 0 Then
                If _VD_GetCount() > 1 Then
                    If Not _Cfg_GetConfirmDelete() Or _Theme_Confirm(_i18n_Format("Dialogs.confirm_delete_title", "Delete {1}?", __FormatDesktopName($iDesktop)), _
                            _i18n("Dialogs.confirm_delete_msg", "Windows will be moved to an adjacent desktop.")) Then
                        Local $iOldCountTray = _VD_GetCount()
                        Local $iRemovedTray = $iDesktop
                        Local $aSnapTray = _Labels_SnapshotLabels($iOldCountTray)
                        _VD_RemoveDesktop($iDesktop)
                        ; Snapshot label shift is timing-independent; count cache refreshes synchronously (R10)
                        _Labels_RemoveAndShift($iRemovedTray, $iOldCountTray, $aSnapTray)
                        If _Cfg_GetNotificationsEnabled() And _Cfg_GetNotifyDesktopDeleted() Then
                            _Theme_Toast(_i18n("Toasts.toast_desktop_deleted", "Desktop deleted"), Default, Default, 1500, $TOAST_INFO)
                        EndIf
                        _RequestDeferredRefresh()
                    EndIf
                EndIf
            EndIf
        Case $__g_iTraySettings
            _CD_Show()
        Case $__g_iTrayAbout
            _ShowAbout()
        Case $__g_iTraySlideshow
            If $__g_iTraySlideshow <> 0 Then _Slideshow_Toggle()
        Case $__g_iTrayQuit
            $__g_bForceQuit = True
            _Shutdown()
        Case Else
            _CheckTraySubmenus($iTrayMsg)
    EndSwitch
EndFunc

; =============================================
; CONFIG FILE WATCHER
; =============================================

; Name:        _AdlibConfigWatcher
; Description: Watch config file for external changes and reload if modified
; Name:        _CheckDLLHealth
; Description: Verifies the VD DLL is still responding; logs error if not
Func _CheckDLLHealth()
    If Not _VD_IsReady() Then
        _Log_Error("VirtualDesktopAccessor DLL handle lost — attempting reload")
        _VD_Init()
    EndIf
EndFunc

Func _AdlibConfigWatcher()
    Local $sNewTime = FileGetTime(_Cfg_GetPath(), 0, 1)
    If @error Then Return
    If $sNewTime = $__g_sCfgFileTime Then Return
    $__g_sCfgFileTime = $sNewTime
    _Log_Info("Config file changed externally, reloading")
    _UnregisterHotkeys()
    _Cfg_Load()
    _Log_Info("Config reloaded from file watcher")
    _RegisterHotkeys()
    _ApplyDesktopChange()
    AdlibUnRegister("_ForceTopMost")
    AdlibRegister("_ForceTopMost", _Cfg_GetTopmostInterval())
EndFunc

; =============================================
; CLEANUP
; =============================================

; Name:        _OnExit
; Description: Exit callback registered with OnAutoItExitRegister
; Name:        __WriteCrashLog
; Description: Writes crash report IMMEDIATELY to file (bypasses Logger in case Logger crashed)
; Parameters:  $sReason - crash reason header
;              $sDetails - error details
; Name:        __TriggerTestCrash
; Description: Triggers a test crash — writes crash log first, then causes a COM error
;              which fires _OnAutoItError and shows the crash dialog
Func __TriggerTestCrash()
    Local $iW = 300, $iH = 230
    Local $hDlg = GUICreate(_i18n("Extra.err_trigger_crash_title", "Trigger Crash"), $iW, $iH, _
        (@DesktopWidth - $iW) / 2, (@DesktopHeight - $iH) / 2, $WS_POPUP, _
        BitOR($WS_EX_TOPMOST, $WS_EX_TOOLWINDOW))
    GUISetBkColor(0x1E1E1E)

    GUICtrlCreateLabel(ChrW(0x26A0) & "  " & _i18n("Errors.err_crash_select", "Select crash type:"), 14, 10, $iW - 28, 22)
    GUICtrlSetFont(-1, 10, 700, 0, "Segoe UI")
    GUICtrlSetColor(-1, 0xFF5555)
    GUICtrlSetBkColor(-1, 0x1E1E1E)

    Local $idCOM = GUICtrlCreateLabel("  " & _i18n("Errors.err_crash_com", "COM Error (shows crash dialog)"), 14, 42, $iW - 28, 28, BitOR($SS_CENTERIMAGE, $SS_NOTIFY))
    GUICtrlSetFont($idCOM, 8, 400, 0, "Segoe UI")
    GUICtrlSetColor($idCOM, 0xCCCCCC)
    GUICtrlSetBkColor($idCOM, 0x333333)
    GUICtrlSetCursor($idCOM, 0)

    Local $idArray = GUICtrlCreateLabel("  " & _i18n("Errors.err_crash_array", "Array bounds (fatal, writes log)"), 14, 76, $iW - 28, 28, BitOR($SS_CENTERIMAGE, $SS_NOTIFY))
    GUICtrlSetFont($idArray, 8, 400, 0, "Segoe UI")
    GUICtrlSetColor($idArray, 0xCCCCCC)
    GUICtrlSetBkColor($idArray, 0x333333)
    GUICtrlSetCursor($idArray, 0)

    Local $idDivZero = GUICtrlCreateLabel("  " & _i18n("Errors.err_crash_div", "Division by zero (fatal, writes log)"), 14, 110, $iW - 28, 28, BitOR($SS_CENTERIMAGE, $SS_NOTIFY))
    GUICtrlSetFont($idDivZero, 8, 400, 0, "Segoe UI")
    GUICtrlSetColor($idDivZero, 0xCCCCCC)
    GUICtrlSetBkColor($idDivZero, 0x333333)
    GUICtrlSetCursor($idDivZero, 0)

    Local $idExit = GUICtrlCreateLabel("  " & _i18n("Errors.err_crash_exit", "Forced Exit code 99 (writes log)"), 14, 144, $iW - 28, 28, BitOR($SS_CENTERIMAGE, $SS_NOTIFY))
    GUICtrlSetFont($idExit, 8, 400, 0, "Segoe UI")
    GUICtrlSetColor($idExit, 0xCCCCCC)
    GUICtrlSetBkColor($idExit, 0x333333)
    GUICtrlSetCursor($idExit, 0)

    Local $idCancel = GUICtrlCreateLabel(_i18n("General.btn_cancel", "Cancel"), ($iW - 80) / 2, $iH - 36, 80, 28, BitOR($SS_CENTER, $SS_CENTERIMAGE, $SS_NOTIFY))
    GUICtrlSetFont($idCancel, 9, 400, 0, "Segoe UI")
    GUICtrlSetColor($idCancel, 0xDDDDDD)
    GUICtrlSetBkColor($idCancel, 0x333333)
    GUICtrlSetCursor($idCancel, 0)

    GUISetState(@SW_SHOW, $hDlg)

    Local $iHovered = 0
    While 1
        Local $aMsg = GUIGetMsg(1)
        If $aMsg[1] = $hDlg Then
            Switch $aMsg[0]
                Case $GUI_EVENT_CLOSE, $idCancel
                    GUIDelete($hDlg)
                    Return
                Case $idCOM
                    GUIDelete($hDlg)
                    _Log_Warn("DEBUG: COM error crash triggered")
                    Local $oCrash = ObjCreate("__DeskSwitcheroo.IntentionalCrash")
                    $oCrash.CrashNow()
                    Return
                Case $idArray
                    GUIDelete($hDlg)
                    _Log_Warn("DEBUG: Array bounds crash triggered")
                    Local $aCrash[1]
                    $aCrash[999] = "crash"
                    Return
                Case $idDivZero
                    GUIDelete($hDlg)
                    _Log_Warn("DEBUG: Division by zero crash triggered")
                    Local $iZero = 0
                    Local $iCrash = 1 / $iZero
                    Return
                Case $idExit
                    GUIDelete($hDlg)
                    _Log_Warn("DEBUG: Forced exit crash triggered")
                    Exit 99
            EndSwitch
        EndIf
        ; Hover effects
        Local $aCur = GUIGetCursorInfo($hDlg)
        If Not @error Then
            Local $iF = 0
            If $aCur[4] = $idCOM Then $iF = $idCOM
            If $aCur[4] = $idArray Then $iF = $idArray
            If $aCur[4] = $idDivZero Then $iF = $idDivZero
            If $aCur[4] = $idExit Then $iF = $idExit
            If $aCur[4] = $idCancel Then $iF = $idCancel
            If $iF <> $iHovered Then
                If $iHovered <> 0 Then
                    GUICtrlSetColor($iHovered, 0xCCCCCC)
                    GUICtrlSetBkColor($iHovered, 0x333333)
                EndIf
                $iHovered = $iF
                If $iHovered <> 0 Then
                    GUICtrlSetColor($iHovered, 0xFFFFFF)
                    GUICtrlSetBkColor($iHovered, 0x484848)
                EndIf
            EndIf
        EndIf
        Sleep(10)
    WEnd
EndFunc

Func __WriteCrashLog($sReason, $sDetails)
    Local $sTimestamp = @YEAR & "-" & @MON & "-" & @MDAY & " " & @HOUR & ":" & @MIN & ":" & @SEC & "." & @MSEC
    ; Use @ScriptDir with fallback to @TempDir if script dir is unwritable
    Local $sCrashDir = @ScriptDir
    Local $hTest = FileOpen($sCrashDir & "\__write_test.tmp", 2)
    If $hTest = -1 Then
        $sCrashDir = @TempDir
    Else
        FileClose($hTest)
        FileDelete($sCrashDir & "\__write_test.tmp")
    EndIf
    Local $sCrashFile = $sCrashDir & "\crash_" & @YEAR & @MON & @MDAY & "_" & @HOUR & @MIN & @SEC & ".log"

    Local $sReport = "=== DESK SWITCHEROO CRASH REPORT ===" & @CRLF
    $sReport &= "Timestamp: " & $sTimestamp & @CRLF
    $sReport &= "Reason: " & $sReason & @CRLF
    $sReport &= @CRLF

    ; Error details
    $sReport &= "--- Error Details ---" & @CRLF
    $sReport &= $sDetails & @CRLF
    $sReport &= @CRLF

    ; App state snapshot
    $sReport &= "--- App State ---" & @CRLF
    $sReport &= "Version: " & $APP_VERSION & @CRLF
    $sReport &= "Current Desktop: " & $iDesktop & @CRLF
    $sReport &= "Crash Writer Line: " & @ScriptLineNumber & @CRLF
    $sReport &= "Shutting Down: " & $__g_bShuttingDown & @CRLF
    $sReport &= "Peek Active: " & _Peek_IsActive() & @CRLF
    $sReport &= "DL Visible: " & _DL_IsVisible() & @CRLF
    $sReport &= "CM Visible: " & _CM_IsVisible() & @CRLF
    $sReport &= "CD Visible: " & _CD_IsVisible() & @CRLF
    $sReport &= "RD Visible: " & _RD_IsVisible() & @CRLF
    $sReport &= "Tray Mode: " & $__g_bTrayMode & @CRLF
    $sReport &= "Dragging: " & _DL_IsDragging() & @CRLF
    $sReport &= @CRLF

    ; System info
    $sReport &= "--- System Info ---" & @CRLF
    $sReport &= "AutoIt: " & @AutoItVersion & " (" & (@AutoItX64 ? "64" : "32") & "-bit)" & @CRLF
    $sReport &= "OS: " & @OSVersion & " " & @OSArch & " (Build " & @OSBuild & ")" & @CRLF
    $sReport &= "User: " & @UserName & @CRLF
    $sReport &= "PID: " & @AutoItPID & @CRLF
    $sReport &= "Script: " & @ScriptFullPath & @CRLF
    $sReport &= "Working Dir: " & @WorkingDir & @CRLF
    $sReport &= @CRLF
    $sReport &= "=== END CRASH REPORT ===" & @CRLF

    ; Write immediately — don't use Logger (it might be the crash source)
    Local $hFile = FileOpen($sCrashFile, 2) ; 2 = overwrite
    If $hFile <> -1 Then
        FileWrite($hFile, $sReport)
        FileFlush($hFile)
        FileClose($hFile)
    EndIf

    ; Also try to log via Logger (may fail if Logger is broken)
    _Log_Error("CRASH: " & $sReason & " | " & StringReplace($sDetails, @CRLF, " | "))

    ; Show custom crash dialog (standalone — doesn't depend on any app state)
    __ShowCrashDialog($sReason, $sDetails, $sCrashFile)
EndFunc

; Name:        __ShowCrashDialog
; Description: Shows a standalone dark-themed crash dialog. Uses raw GUICreate
;              (not _Theme_CreatePopup) to avoid depending on Theme module state.
; Parameters:  $sReason - crash reason, $sDetails - details, $sCrashFile - log path
Func __ShowCrashDialog($sReason, $sDetails, $sCrashFile)
    Local $iW = 420, $iH = 280
    Local $hDlg = GUICreate(_i18n("Extra.err_crash_window_title", "Desk Switcheroo — Error"), $iW, $iH, _
        (@DesktopWidth - $iW) / 2, (@DesktopHeight - $iH) / 2, $WS_POPUP, _
        BitOR($WS_EX_TOPMOST, $WS_EX_TOOLWINDOW))
    GUISetBkColor(0x1E1E1E)

    ; Red warning icon + title
    GUICtrlCreateLabel(ChrW(0x26A0) & "  " & _i18n("Errors.err_crash_title", "Desk Switcheroo has crashed"), 14, 12, $iW - 28, 24)
    GUICtrlSetFont(-1, 11, 700, 0, "Segoe UI")
    GUICtrlSetColor(-1, 0xFF5555)
    GUICtrlSetBkColor(-1, 0x1E1E1E)

    ; Reason
    GUICtrlCreateLabel($sReason, 14, 42, $iW - 28, 18)
    GUICtrlSetFont(-1, 9, 400, 0, "Segoe UI")
    GUICtrlSetColor(-1, 0xE8E8E8)
    GUICtrlSetBkColor(-1, 0x1E1E1E)

    ; Details (scrollable-ish — just show first few lines)
    Local $sShort = $sDetails
    If StringLen($sShort) > 300 Then $sShort = StringLeft($sShort, 300) & "..."
    GUICtrlCreateLabel($sShort, 14, 66, $iW - 28, 90)
    GUICtrlSetFont(-1, 7, 400, 0, "Consolas")
    GUICtrlSetColor(-1, 0xCCCCCC)
    GUICtrlSetBkColor(-1, 0x2A2A2A)

    ; Crash log path
    GUICtrlCreateLabel(_i18n_Format("Errors.err_crash_log", "Crash log: {1}", $sCrashFile), 14, 164, $iW - 28, 14)
    GUICtrlSetFont(-1, 7, 400, 0, "Segoe UI")
    GUICtrlSetColor(-1, 0x888888)
    GUICtrlSetBkColor(-1, 0x1E1E1E)

    ; Buttons
    Local $iBtnY = $iH - 44
    Local $idCopy = GUICtrlCreateLabel(_i18n("Errors.err_copy_report", "Copy Report"), 14, $iBtnY, 100, 28, BitOR($SS_CENTER, $SS_CENTERIMAGE, $SS_NOTIFY))
    GUICtrlSetFont($idCopy, 9, 400, 0, "Segoe UI")
    GUICtrlSetColor($idCopy, 0xDDDDDD)
    GUICtrlSetBkColor($idCopy, 0x333333)
    GUICtrlSetCursor($idCopy, 0)

    Local $idOpen = GUICtrlCreateLabel(_i18n("Errors.err_open_log", "Open Log"), 124, $iBtnY, 100, 28, BitOR($SS_CENTER, $SS_CENTERIMAGE, $SS_NOTIFY))
    GUICtrlSetFont($idOpen, 9, 400, 0, "Segoe UI")
    GUICtrlSetColor($idOpen, 0x6699CC)
    GUICtrlSetBkColor($idOpen, 0x333333)
    GUICtrlSetCursor($idOpen, 0)

    Local $idRestart = GUICtrlCreateLabel(ChrW(0x21BB) & " " & _i18n("General.btn_restart", "Restart"), 234, $iBtnY, 80, 28, BitOR($SS_CENTER, $SS_CENTERIMAGE, $SS_NOTIFY))
    GUICtrlSetFont($idRestart, 9, 400, 0, "Segoe UI")
    GUICtrlSetColor($idRestart, 0x6699CC)
    GUICtrlSetBkColor($idRestart, 0x333333)
    GUICtrlSetCursor($idRestart, 0)

    Local $idClose = GUICtrlCreateLabel(_i18n("General.btn_close", "Close"), $iW - 84, $iBtnY, 70, 28, BitOR($SS_CENTER, $SS_CENTERIMAGE, $SS_NOTIFY))
    GUICtrlSetFont($idClose, 9, 400, 0, "Segoe UI")
    GUICtrlSetColor($idClose, 0xDDDDDD)
    GUICtrlSetBkColor($idClose, 0x333333)
    GUICtrlSetCursor($idClose, 0)

    GUISetState(@SW_SHOW, $hDlg)

    Local $iHov = 0
    While 1
        Local $aMsg = GUIGetMsg(1)
        If $aMsg[1] = $hDlg Then
            Switch $aMsg[0]
                Case $GUI_EVENT_CLOSE
                    ExitLoop
                Case $idClose
                    ExitLoop
                Case $idRestart
                    GUIDelete($hDlg)
                    Run(_Cfg_GetLaunchCommand())
                    Return
                Case $idCopy
                    If FileExists($sCrashFile) Then
                        Local $sContent = FileRead($sCrashFile)
                        If $sContent <> "" Then
                            ClipPut($sContent)
                            GUICtrlSetData($idCopy, _i18n("Errors.err_copied", "Copied!"))
                            GUICtrlSetColor($idCopy, 0x4AFF7E)
                        Else
                            GUICtrlSetData($idCopy, _i18n("Extra.err_log_empty", "Log empty"))
                            GUICtrlSetColor($idCopy, 0xFF6666)
                        EndIf
                    Else
                        GUICtrlSetData($idCopy, _i18n("Extra.err_log_missing", "Log missing"))
                        GUICtrlSetColor($idCopy, 0xFF6666)
                    EndIf
                Case $idOpen
                    ShellExecute($sCrashFile)
            EndSwitch
        EndIf
        ; Hover effects on buttons
        Local $aCur2 = GUIGetCursorInfo($hDlg)
        If Not @error Then
            Local $iF2 = 0
            If $aCur2[4] = $idCopy Then $iF2 = $idCopy
            If $aCur2[4] = $idOpen Then $iF2 = $idOpen
            If $aCur2[4] = $idRestart Then $iF2 = $idRestart
            If $aCur2[4] = $idClose Then $iF2 = $idClose
            If $iF2 <> $iHov Then
                If $iHov <> 0 Then
                    Local $iFgR = 0xDDDDDD
                    If $iHov = $idOpen Or $iHov = $idRestart Then $iFgR = 0x6699CC
                    GUICtrlSetColor($iHov, $iFgR)
                    GUICtrlSetBkColor($iHov, 0x333333)
                EndIf
                $iHov = $iF2
                If $iHov <> 0 Then
                    GUICtrlSetColor($iHov, 0xFFFFFF)
                    GUICtrlSetBkColor($iHov, 0x484848)
                EndIf
            EndIf
        EndIf
        Sleep(10)
    WEnd
    GUIDelete($hDlg)
EndFunc

; Name:        _OnAutoItError
; Description: COM/AutoIt error handler — writes crash report IMMEDIATELY
Func _OnAutoItError()
    Local $sDetails = "Error Number: 0x" & Hex($__g_oErrorHandler.number, 8) & @CRLF
    $sDetails &= "Description: " & $__g_oErrorHandler.description & @CRLF
    $sDetails &= "WinDescription: " & $__g_oErrorHandler.windescription & @CRLF
    $sDetails &= "Script Line: " & $__g_oErrorHandler.scriptline & @CRLF
    $sDetails &= "Source: " & $__g_oErrorHandler.source & @CRLF
    $sDetails &= "HelpFile: " & $__g_oErrorHandler.helpfile & @CRLF
    $sDetails &= "HelpContext: " & $__g_oErrorHandler.helpcontext & @CRLF
    $sDetails &= "LastDllError: " & $__g_oErrorHandler.lastdllerror & @CRLF
    $sDetails &= "RetCode: " & $__g_oErrorHandler.retcode

    __WriteCrashLog("COM/AutoIt Error", $sDetails)
EndFunc

; Name:        _OnExit
; Description: Exit callback — writes crash report if exit was unexpected
Func _OnExit()
    Local $iExitMethod = @exitMethod

    ; A native tray exit, user logoff, or Windows shutdown is not a crash. Keep this
    ; path deliberately tiny and non-interactive: exit callbacks run while Windows is
    ; tearing the session down, so dialogs, confirmation prompts, hooks, and fades can
    ; obstruct logoff/shutdown. The animation flush is the only essential OS-state fix.
    If Not _Lifecycle_ShouldReportCrash($__g_bShuttingDown, $iExitMethod) Then
        $__g_bShuttingDown = True
        __VD_FlushAnimRestore()
        Return
    EndIf

    If Not $__g_bShuttingDown Then
        ; Capture as much info as possible about why we're exiting
        Local $sDetails = "Exit Code: " & @exitCode & @CRLF
        $sDetails &= "Exit Method: " & $iExitMethod & @CRLF
        $sDetails &= "Exit Handler Line: " & @ScriptLineNumber & @CRLF
        $sDetails &= "Error Code: " & @error & @CRLF
        $sDetails &= "Extended: " & @extended & @CRLF

        ; Check if there's a COM error object with info
        If IsObj($__g_oErrorHandler) Then
            $sDetails &= "COM Error: 0x" & Hex($__g_oErrorHandler.number, 8) & @CRLF
            $sDetails &= "COM Desc: " & $__g_oErrorHandler.description & @CRLF
            $sDetails &= "COM Line: " & $__g_oErrorHandler.scriptline & @CRLF
            $sDetails &= "COM Source: " & $__g_oErrorHandler.source
        EndIf

        ; Write crash log immediately (bypasses Logger)
        __WriteCrashLog("Unexpected Exit / Fatal Error", $sDetails)
    EndIf
    ; Fatal exits must not enter the full interactive shutdown path. Restore the one
    ; Windows setting that a mid-switch exit could otherwise leave altered; process
    ; teardown releases the remaining handles after this callback returns.
    __VD_FlushAnimRestore()
EndFunc

; Name:        _Shutdown
; Description: Cleanup and exit with reentrancy guard
Func _Shutdown()
    If $__g_bShuttingDown Then Return
    ; Close-to-tray: minimize to tray instead of quitting
    If _Cfg_GetTrayCloseToTray() And _Cfg_GetTrayIconMode() And Not $__g_bForceQuit Then
        If Not $__g_bTrayMode Then _InitTrayMode()
        Return
    EndIf
    $__g_bForceQuit = False
    ; Quit confirmation (skip if already shutting down from OnExit)
    If _Cfg_GetConfirmQuit() Then
        If Not _Theme_Confirm(_i18n("Dialogs.confirm_quit_title", "Quit Desk Switcheroo?"), _i18n("Dialogs.confirm_quit_msg", "Are you sure you want to exit?")) Then Return
    EndIf
    $__g_bShuttingDown = True

    ; Fire shutdown hook before stopping services. Synchronous so the hooks run to completion
    ; instead of being killed by _Hooks_Shutdown() below (bounded by the configured hook timeout).
    _Hooks_Fire("on_shutdown", "desktop=" & $iDesktop & "|desktop_count=" & _VD_GetCount(), True)

    ; Save session state if enabled
    If _Cfg_GetSessionRestoreEnabled() Then
        Local $iSaved = _SR_SaveSession()
        _Log_Info("Session save: " & $iSaved & " windows saved")
    EndIf

    ; Stop all periodic tasks first (prevent interference during fade)
    _WR_Stop()
    _Hooks_Shutdown()
    _CLI_UnregisterIPC()
    _EM_Stop()
    _TAH_Stop()
    _UnregisterHotkeys()
    AdlibUnRegister("_ForceTopMost")
    AdlibUnRegister("_AdlibSyncNames")
    AdlibUnRegister("_AdlibConfigWatcher")
    AdlibUnRegister("_UC_AdlibCheck")
    AdlibUnRegister("_CheckDLLHealth")
    _SS_Stop() ; slideshow runs on the main-loop tick (no Adlib); just disarm state

    ; Gracefully close visible popups (no animation — just clean up)
    If _DL_CtxIsVisible() Then _DL_CtxDestroy()
    If _CM_IsVisible() Then _CM_Destroy()
    If _RD_IsVisible() Then _RD_Destroy()
    _Theme_ToastDestroy()

    ; Fade out window list and desktop list if visible
    If _WL_IsVisible() Then _WL_Destroy()
    If _DL_IsVisible() Then _DL_Destroy()

    ; Fade out main widget
    If $gui And Not $__g_bTrayMode Then
        If __Theme_ShouldAnimate("widget") Then
            Local $iAlpha = _Cfg_GetThemeAlphaMain()
            Local $iStep = _Cfg_GetFadeStep() * 2
            Local $iSleep = _Cfg_GetFadeSleepMs()
            Local $i
            For $i = $iAlpha To 0 Step -$iStep
                _WinAPI_SetLayeredWindowAttributes($gui, 0, $i, $LWA_ALPHA)
                Sleep($iSleep)
            Next
        EndIf
    EndIf

    ; Persist window state for next launch
    Local $sStateFile = @ScriptDir & "\desk_switcheroo_state.ini"
    IniWrite($sStateFile, "State", "last_desktop", $iDesktop)
    IniWrite($sStateFile, "State", "list_visible", False)
    IniWrite($sStateFile, "State", "scroll_offset", _DL_GetScrollOffset())

    ; Clean up resources
    If $gui Then _VD_UnregisterNotify($gui)
    _DL_ThumbClearCache()
    _RD_Shutdown()
    _VD_Shutdown()
    _Theme_UnloadFonts()
    _Log_Info("Shutdown complete — exiting gracefully")
    _Log_Shutdown()
    _WidgetArrow_NoCopyRemove()
    Exit
EndFunc

; Name:        _RunStartupChecks
; Description: Performs environment validation at startup. Shows errors and exits
;              if critical checks fail; logs results for all checks.
Func _RunStartupChecks()
    ; Check taskbar exists
    Local $hTaskbarChk = WinGetHandle("[CLASS:Shell_TrayWnd]")
    If $hTaskbarChk = 0 Then
        _Log_Error("Startup check failed: taskbar not found (Shell_TrayWnd)")
        MsgBox(16, __AppName(), _i18n("Extra.err_no_taskbar_full", "Cannot find the Windows taskbar." & @CRLF & _
            "Desk Switcheroo requires the taskbar to be running."))
        Exit 1
    EndIf
    _Log_Debug("Startup check: taskbar found")

    ; Check taskbar dimensions valid
    Local $aChkPos = WinGetPos($hTaskbarChk)
    If Not @error And IsArray($aChkPos) Then
        If $aChkPos[3] <= 10 Then
            _Log_Error("Startup check failed: taskbar height too small (" & $aChkPos[3] & "px)")
            MsgBox(16, __AppName(), _i18n_Format("Extra.err_taskbar_size_full", "Taskbar height is invalid ({1}px)." & @CRLF & _
                "Desk Switcheroo requires a visible taskbar.", $aChkPos[3]))
            Exit 1
        EndIf
        _Log_Debug("Startup check: taskbar dimensions valid (" & $aChkPos[2] & "x" & $aChkPos[3] & ")")
    EndIf

    ; Check config writable
    Local $sTestKey = "__startup_test__"
    IniWrite(_Cfg_GetPath(), "General", $sTestKey, "1")
    Local $sReadBack = IniRead(_Cfg_GetPath(), "General", $sTestKey, "")
    IniDelete(_Cfg_GetPath(), "General", $sTestKey)
    If $sReadBack <> "1" Then
        _Log_Error("Startup check failed: config file not writable at " & _Cfg_GetPath())
        MsgBox(16, __AppName(), _i18n_Format("Extra.err_config_write_full", "Cannot write to config file:" & @CRLF & "{1}" & @CRLF & _
            "Check file permissions.", _Cfg_GetPath()))
        Exit 1
    EndIf
    _Log_Debug("Startup check: config file writable")

    ; Check not running as SYSTEM user
    If @UserName = "SYSTEM" Then
        _Log_Error("Startup check failed: running as SYSTEM user")
        MsgBox(16, __AppName(), _i18n("Extra.err_system_user_full", "Desk Switcheroo should not run as the SYSTEM user." & @CRLF & _
            "Please run it as a normal user account."))
        Exit 1
    EndIf
    _Log_Debug("Startup check: running as user " & @UserName)

    _Log_Info("All startup checks passed")

    ; Restore session if enabled
    If _Cfg_GetSessionRestoreEnabled() Then
        Local $iRestored = _SR_RestoreSession()
        If $iRestored > 0 Then _Log_Info("Session restore: " & $iRestored & " windows restored to previous desktops")
    EndIf

    ; Fire startup hook
    _Hooks_Fire("on_startup", "desktop=" & _VD_GetCurrent() & "|desktop_count=" & _VD_GetCount())
EndFunc
