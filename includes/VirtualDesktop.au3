#include-once
#include "Config.au3"
#include "Logger.au3"
#include <WinAPISysWin.au3>

; #INDEX# =======================================================
; Title .........: VirtualDesktop
; Description ....: Wrapper for VirtualDesktopAccessor.dll by Jari Pennanen (Ciantic)
; Author .........: Mariana
; Dependency .....: VirtualDesktopAccessor.dll (https://github.com/Ciantic/VirtualDesktopAccessor)
; ===============================================================

; #INTERNAL GLOBALS# ============================================
Global $__g_VD_hDLL = -1
Global $__g_VD_bNameSupport = False
Global $__g_VD_iCachedCount = 0
Global $__g_VD_aEnumBuf[4096] ; pre-allocated buffer for EnumWindows callback
Global Const $__g_VD_ENUM_MAX = 16384 ; hard cap on enumerated windows
Global $__g_VD_hEnumCB = 0   ; persistent DllCallback handle (registered once, reused)
Global $__g_VD_pEnumCB = 0   ; callback function pointer

; SystemParametersInfo actions for the client-area animation flag. Windows 11's
; native desktop-switch OSD (the "N: Name" pill) is gated by this setting — see the
; native-OSD suppression note on _VD_GoTo below.
Global Const $__g_VD_SPI_GETCLIENTAREAANIMATION = 0x1042
Global Const $__g_VD_SPI_SETCLIENTAREAANIMATION = 0x1043

; Deferred native-OSD-suppression restore (see _VD_GoTo). When suppression applies and
; the client-area animation was ON before the switch, the flag is left OFF and restored
; by a one-shot Adlib ~250 ms later — the shell reads the flag ASYNC after the switch,
; so an immediate restore lets the native OSD slip through. Rapid switches re-arm the
; timer so the flag is restored exactly once, after switching settles.
Global Const $__g_VD_ANIM_RESTORE_DELAY = 250
Global $__g_VD_bAnimRestorePending = False

; #INTERNAL HELPERS# ============================================

; Name:        __VD_Call
; Description: Centralized DLL call wrapper with error handling and debug logging.
;              All VirtualDesktopAccessor DLL calls should go through this.
; Parameters:  $sFunc - DLL function name
;              $sRetType - return type (e.g. "int", "handle")
;              $aArgs - array of [type, value] pairs for DLL parameters (empty array for no args)
; Return:      DllCall result array on success, or empty array on failure
Func __VD_Call($sFunc, $sRetType, $aArgs = Default)
    If $__g_VD_hDLL = -1 Then
        _Log_Error("VD_Call: DLL not loaded, cannot call " & $sFunc)
        Local $aEmpty[1] = [0]
        Return SetError(1, 0, $aEmpty)
    EndIf

    Local $aResult
    Switch UBound($aArgs)
        Case 0
            $aResult = DllCall($__g_VD_hDLL, $sRetType, $sFunc)
        Case 2
            $aResult = DllCall($__g_VD_hDLL, $sRetType, $sFunc, $aArgs[0], $aArgs[1])
        Case 4
            $aResult = DllCall($__g_VD_hDLL, $sRetType, $sFunc, $aArgs[0], $aArgs[1], $aArgs[2], $aArgs[3])
        Case 6
            $aResult = DllCall($__g_VD_hDLL, $sRetType, $sFunc, $aArgs[0], $aArgs[1], $aArgs[2], $aArgs[3], $aArgs[4], $aArgs[5])
        Case Else
            _Log_Error("VD_Call: unsupported arg count " & UBound($aArgs) & " for " & $sFunc)
            Local $aEmpty2[1] = [0]
            Return SetError(2, 0, $aEmpty2)
    EndSwitch

    If @error Then
        _Log_Error("VD_Call: DllCall failed for " & $sFunc & " (error=" & @error & ")")
        Local $aEmpty3[1] = [0]
        Return SetError(3, 0, $aEmpty3)
    EndIf

    If Not IsArray($aResult) Then
        _Log_Error("VD_Call: DllCall returned non-array for " & $sFunc)
        Local $aEmpty4[1] = [0]
        Return SetError(4, 0, $aEmpty4)
    EndIf

    _Log_Debug("VD_Call: " & $sFunc & " returned " & $aResult[0])
    Return $aResult
EndFunc

; Name:        __VD_ShouldSuppressNativeOsd
; Description: Single source of truth for the native-OSD suppression policy. The
;              native Windows desktop-switch OSD is suppressed when the user enabled
;              the explicit toggle ([Behavior] disable_native_osd) OR whenever the
;              app's own custom OSD ([Notifications] osd_enabled) is active — so the
;              two never show at once. Pure/side-effect-free so it is unit-testable.
; Return:      True if the native OSD should be suppressed, False otherwise
Func __VD_ShouldSuppressNativeOsd()
    Return (_Cfg_GetDisableNativeOsd() Or _Cfg_GetOsdEnabled())
EndFunc

; Name:        __VD_GetClientAreaAnimation
; Description: Reads the Windows client-area animation flag via SystemParametersInfo.
; Return:      1 if enabled, 0 if disabled, -1 on failure
Func __VD_GetClientAreaAnimation()
    Local $tB = DllStructCreate("int")
    Local $a = DllCall("user32.dll", "bool", "SystemParametersInfoW", _
        "uint", $__g_VD_SPI_GETCLIENTAREAANIMATION, "uint", 0, "ptr", DllStructGetPtr($tB), "uint", 0)
    If @error Or Not IsArray($a) Or $a[0] = 0 Then Return -1
    Return DllStructGetData($tB, 1)
EndFunc

; Name:        __VD_SetClientAreaAnimation
; Description: Sets the client-area animation flag IN MEMORY ONLY (fWinIni = 0: no
;              registry write, no WM_SETTINGCHANGE broadcast) so other apps are not
;              disturbed. Always paired with a restore of the prior value.
; Parameters:  $bOn - True to enable animations, False to disable
Func __VD_SetClientAreaAnimation($bOn)
    DllCall("user32.dll", "bool", "SystemParametersInfoW", _
        "uint", $__g_VD_SPI_SETCLIENTAREAANIMATION, "uint", 0, "ptr", ($bOn ? 1 : 0), "uint", 0)
EndFunc

; #FUNCTIONS# ===================================================

; Name:        _VD_IsReady
; Description: Returns whether the DLL is loaded and ready for calls
; Return:      True/False
Func _VD_IsReady()
    Return ($__g_VD_hDLL <> -1)
EndFunc

; Name:        _VD_Init
; Description: Opens the VirtualDesktopAccessor DLL and validates core exports
; Parameters:  $sDllPath - full path to DLL (default: @ScriptDir & "\VirtualDesktopAccessor.dll")
; Return:      True on success, False on failure
Func _VD_Init($sDllPath = Default)
    If $sDllPath = Default Then $sDllPath = @ScriptDir & "\VirtualDesktopAccessor.dll"
    If $__g_VD_hDLL <> -1 Then DllClose($__g_VD_hDLL)
    $__g_VD_hDLL = DllOpen($sDllPath)
    If $__g_VD_hDLL = -1 Then Return False

    ; Validate core DLL exports by test-calling GetDesktopCount
    Local $aTest = DllCall($__g_VD_hDLL, "int", "GetDesktopCount")
    If @error Or Not IsArray($aTest) Or $aTest[0] < 1 Then
        _Log_Error("VD_Init: DLL loaded but GetDesktopCount failed — incompatible DLL version?")
        DllClose($__g_VD_hDLL)
        $__g_VD_hDLL = -1
        Return False
    EndIf

    ; Validate GoToDesktopNumber export exists
    DllCall($__g_VD_hDLL, "int", "GetCurrentDesktopNumber")
    If @error Then
        _Log_Error("VD_Init: GetCurrentDesktopNumber export missing — incompatible DLL version?")
        DllClose($__g_VD_hDLL)
        $__g_VD_hDLL = -1
        Return False
    EndIf

    ; Detect desktop name support (Windows 11+)
    Local $tBuf = DllStructCreate("char[1024]")
    DllCall($__g_VD_hDLL, "int", "GetDesktopName", "int", 0, "ptr", DllStructGetPtr($tBuf), "uint_ptr", 1024)
    $__g_VD_bNameSupport = (@error = 0)
    Return True
EndFunc

; Name:        _VD_GetCount
; Description: Returns the number of virtual desktops
; Return:      Integer >= 1
Func _VD_GetCount()
    ; Return cached value — refreshed by _VD_InvalidateCountCache (event-driven)
    ; Only queries DLL if cache is empty (startup or explicit invalidation)
    If $__g_VD_iCachedCount > 0 Then Return $__g_VD_iCachedCount
    Local $aResult = __VD_Call("GetDesktopCount", "int")
    If @error Or $aResult[0] < 1 Then Return 1
    $__g_VD_iCachedCount = $aResult[0]
    Return $aResult[0]
EndFunc

; Name:        _VD_InvalidateCountCache
; Description: Refreshes the cached desktop count immediately from the DLL.
;              Called from desktop change notifications — no polling needed.
Func _VD_InvalidateCountCache()
    Local $aResult = __VD_Call("GetDesktopCount", "int")
    If Not @error And $aResult[0] >= 1 Then
        $__g_VD_iCachedCount = $aResult[0]
    Else
        $__g_VD_iCachedCount = 0 ; force re-query on next GetCount call
    EndIf
EndFunc

; Name:        _VD_GetCurrent
; Description: Returns the current virtual desktop index (1-based)
; Return:      Integer >= 1
Func _VD_GetCurrent()
    Local $aResult = __VD_Call("GetCurrentDesktopNumber", "int")
    If @error Or $aResult[0] < 0 Then Return 1
    Return $aResult[0] + 1
EndFunc

; =============================================================
; Relative-navigation target math — pure (no DLL, no globals).
; Extracted from the nav handlers in desktop_switcher.au3 so the
; optimistic-index navigation logic is unit-testable.
; Regression 2026-07-03: rapid relative next/prev must not collapse.
; The handlers advance an eagerly-updated index (the "optimistic" value)
; through these functions so back-to-back inputs chain off a fresh index
; instead of the stale one the deferred refresh only writes ~50ms later.
; =============================================================

; Name:        _Nav_NextTarget
; Description: Target desktop for one "next" step. PURE.
; Parameters:  $iCur        - current (or optimistic) 1-based index
;              $iCount      - desktop count
;              $bAutoCreate - True if a new desktop will be created at the end
;              $bWrap       - True to wrap from last back to first
; Return:      Target index, or $iCur when no move is possible.
;              At the end with autocreate, returns $iCur+1 (the to-be-created
;              desktop); the caller performs the actual creation and treats a
;              creation failure as "no move".
Func _Nav_NextTarget($iCur, $iCount, $bAutoCreate, $bWrap)
    If $iCur < $iCount Then Return $iCur + 1
    If $bAutoCreate Then Return $iCur + 1
    If $bWrap Then Return 1
    Return $iCur
EndFunc

; Name:        _Nav_PrevTarget
; Description: Target desktop for one "prev" step. PURE.
; Parameters:  $iCur   - current (or optimistic) 1-based index
;              $iCount - desktop count
;              $bWrap  - True to wrap from first back to last
; Return:      Target index, or $iCur when no move is possible.
Func _Nav_PrevTarget($iCur, $iCount, $bWrap)
    If $iCur > 1 Then Return $iCur - 1
    If $bWrap Then Return $iCount
    Return $iCur
EndFunc

; Name:        _Nav_ArrowRepeatDue
; Description: Pure timing decision for widget-arrow press-and-hold repetition.
; Parameters:  $bEnabled      - feature setting
;              $bButtonDown   - left mouse button is still held
;              $bOverArrow    - cursor remains over the arrow that armed the hold
;              $bHasRepeated  - at least one repeat has already fired
;              $iHeldMs       - elapsed time since the arrow press
;              $iSinceLastMs  - elapsed time since the last repeated step
;              $iDelayMs      - delay before the first repeated step
;              $iIntervalMs   - delay between later repeated steps
; Return:      True when one repeated navigation step should fire now
Func _Nav_ArrowRepeatDue($bEnabled, $bButtonDown, $bOverArrow, $bHasRepeated, $iHeldMs, $iSinceLastMs, $iDelayMs, $iIntervalMs)
    If Not $bEnabled Or Not $bButtonDown Or Not $bOverArrow Then Return False
    If Not $bHasRepeated Then Return $iHeldMs >= $iDelayMs
    Return $iSinceLastMs >= $iIntervalMs
EndFunc

; Name:        _Nav_Reconcile
; Description: Fold an OS ground-truth reading back onto the optimistic index.
;              PURE. Ground truth always wins, so a denied/failed/external switch
;              corrects the optimistic value and it can never permanently drift.
; Parameters:  $iOptimistic  - the eagerly-advanced index (ignored)
;              $iGroundTruth - the OS-confirmed current desktop
; Return:      $iGroundTruth
Func _Nav_Reconcile($iOptimistic, $iGroundTruth)
    Return $iGroundTruth
EndFunc

; Name:        _VD_GoTo
; Description: Switches to a virtual desktop by index (1-based).
;              Native-OSD suppression: when __VD_ShouldSuppressNativeOsd() is True the
;              switch is wrapped in a client-area-animation guard (disable -> switch ->
;              restore the prior value on ALL exit paths, so the system setting is never
;              left altered). Empirically (Windows 11 26200) the native desktop-switch
;              OSD is gated by this setting: it appears only when animations are ON. On
;              machines where animations are already OFF the native OSD never shows and
;              this guard is a no-op — so suppression is satisfied by construction there.
;              Non-blocking: no Sleep, no broadcast (fWinIni = 0).
; Parameters:  $iDesktop - target desktop index (1-based)
Func _VD_GoTo($iDesktop)
    ; Disable the client-area animation that gates the native OSD, remembering the
    ; prior value so it can be restored below. When a deferred restore is already
    ; pending the flag is currently held OFF but its "real" value is ON, so treat the
    ; effective prior value as ON without re-reading it.
    Local $iPrevAnim = -1
    If __VD_ShouldSuppressNativeOsd() Then
        If $__g_VD_bAnimRestorePending Then
            $iPrevAnim = 1
        Else
            $iPrevAnim = __VD_GetClientAreaAnimation()
        EndIf
        If $iPrevAnim = 1 Then __VD_SetClientAreaAnimation(False)
    EndIf

    ; Taskbar focus trick for reliable switching
    If _Cfg_GetTaskbarFocusTrick() Then
        Local $hTray = WinGetHandle("[CLASS:Shell_TrayWnd]")
        If $hTray <> 0 Then DllCall("user32.dll", "bool", "SetForegroundWindow", "hwnd", $hTray)
    EndIf
    Local $aArgs[2] = ["int", $iDesktop - 1]
    __VD_Call("GoToDesktopNumber", "int", $aArgs)

    ; The shell reads the client-area-animation flag ASYNC after the switch, so an
    ; immediate restore can let the native OSD slip through when animations are ON.
    ; Defer the restore via a one-shot Adlib, re-armed on every switch, so rapid
    ; switching keeps the OSD suppressed and the flag is restored exactly once, after
    ; switching settles. Nothing to defer when animations were already OFF.
    If $iPrevAnim = 1 Then __VD_ScheduleAnimRestore()
EndFunc

; Name:        __VD_ScheduleAnimRestore
; Description: Arms (or re-arms) the one-shot Adlib that restores the client-area
;              animation flag after a suppressed switch settles. Re-arming resets the
;              countdown so a burst of switches restores only once, at the end.
Func __VD_ScheduleAnimRestore()
    $__g_VD_bAnimRestorePending = True
    AdlibRegister("__VD_AnimRestoreTick", $__g_VD_ANIM_RESTORE_DELAY)
EndFunc

; Name:        __VD_AnimRestoreTick
; Description: One-shot Adlib handler — unregisters itself then restores the flag.
;              Kept tiny (one unregister + one SPI call) per Adlib-reentrancy rules.
Func __VD_AnimRestoreTick()
    AdlibUnRegister("__VD_AnimRestoreTick")
    __VD_RestorePendingAnim()
EndFunc

; Name:        __VD_RestorePendingAnim
; Description: Restores the client-area animation flag to ON if a deferred restore is
;              pending, clearing the pending flag. Idempotent.
Func __VD_RestorePendingAnim()
    If Not $__g_VD_bAnimRestorePending Then Return
    $__g_VD_bAnimRestorePending = False
    __VD_SetClientAreaAnimation(True)
EndFunc

; Name:        __VD_FlushAnimRestore
; Description: Shutdown/error-safe flush — cancels the pending one-shot Adlib and
;              performs any pending restore immediately, so the flag is never left OFF.
Func __VD_FlushAnimRestore()
    AdlibUnRegister("__VD_AnimRestoreTick")
    __VD_RestorePendingAnim()
EndFunc

; Name:        __VD_AnimRestorePending
; Description: Test/inspection accessor — True while a deferred restore is armed.
; Return:      True/False
Func __VD_AnimRestorePending()
    Return $__g_VD_bAnimRestorePending
EndFunc

; Name:        _VD_HasNameSupport
; Description: Returns whether the DLL supports desktop name get/set (Windows 11+)
; Return:      True/False
Func _VD_HasNameSupport()
    Return $__g_VD_bNameSupport
EndFunc

; Name:        _VD_GetName
; Description: Gets the OS-level name of a virtual desktop (Windows 11+)
; Parameters:  $iDesktop - desktop index (1-based)
; Return:      Name string, or "" if unavailable
Func _VD_GetName($iDesktop)
    If Not $__g_VD_bNameSupport Or $__g_VD_hDLL = -1 Then Return ""
    ; Use char buffer — DllStructGetData returns a string up to the first null
    Local $tBuf = DllStructCreate("char[1024]")
    DllCall($__g_VD_hDLL, "int", "GetDesktopName", "int", $iDesktop - 1, _
        "ptr", DllStructGetPtr($tBuf), "uint_ptr", 1024)
    If @error Then Return ""
    Local $sRaw = DllStructGetData($tBuf, 1)
    If $sRaw = "" Then Return ""
    ; DLL returns UTF-8 bytes — decode via binary round-trip
    Return BinaryToString(StringToBinary($sRaw, 1), 4)
EndFunc

; Name:        _VD_SetName
; Description: Sets the OS-level name of a virtual desktop (Windows 11+)
; Parameters:  $iDesktop - desktop index (1-based)
;              $sName - new name string
; Return:      True on success, False on failure
Func _VD_SetName($iDesktop, $sName)
    If Not $__g_VD_bNameSupport Or $__g_VD_hDLL = -1 Then Return False
    ; Convert to UTF-8 null-terminated byte buffer
    Local $bUtf8 = StringToBinary($sName, 4)
    Local $iLen = BinaryLen($bUtf8)
    Local $tBuf = DllStructCreate("byte[" & ($iLen + 1) & "]")
    If @error Then Return False
    DllStructSetData($tBuf, 1, $bUtf8)
    If @error Then Return False
    DllStructSetData($tBuf, 1, 0, $iLen + 1)
    Local $aResult = DllCall($__g_VD_hDLL, "int", "SetDesktopName", "int", $iDesktop - 1, _
        "ptr", DllStructGetPtr($tBuf))
    If @error Then Return False
    Return True
EndFunc

; Name:        _VD_GetWindowDesktopNumber
; Description: Returns which virtual desktop a window is on (1-based)
; Parameters:  $hWnd - window handle
; Return:      Desktop index (1-based), or 0 if error/pinned
Func _VD_GetWindowDesktopNumber($hWnd)
    Local $aArgs[2] = ["hwnd", $hWnd]
    Local $aResult = __VD_Call("GetWindowDesktopNumber", "int", $aArgs)
    If @error Or $aResult[0] < 0 Then Return 0
    Return $aResult[0] + 1
EndFunc

; Name:        _VD_MoveWindowToDesktop
; Description: Moves a window to a virtual desktop
; Parameters:  $hWnd - window handle
;              $iDesktop - target desktop index (1-based)
; Return:      True on success, False on failure
Func _VD_MoveWindowToDesktop($hWnd, $iDesktop)
    If $__g_VD_hDLL = -1 Then Return False
    ; Verify window still exists (handle may be stale from enumeration)
    Local $aIsWnd = DllCall("user32.dll", "bool", "IsWindow", "hwnd", $hWnd)
    If Not @error And IsArray($aIsWnd) And $aIsWnd[0] = 0 Then Return False
    Local $aResult = DllCall($__g_VD_hDLL, "int", "MoveWindowToDesktopNumber", "hwnd", $hWnd, "int", $iDesktop - 1)
    If @error Then
        _Log_Debug("MoveWindow DllCall FAILED: hwnd=" & $hWnd & " to desktop=" & $iDesktop & " err=" & @error)
        Return False
    EndIf
    If Not IsArray($aResult) Then
        _Log_Debug("MoveWindow non-array result: hwnd=" & $hWnd)
        Return False
    EndIf
    _Log_Debug("MoveWindow: hwnd=" & $hWnd & " to desktop=" & $iDesktop & " ret=" & $aResult[0])
    Return True
EndFunc

; Name:        __VD_EnumWindowsCB
; Description: Callback for Win32 EnumWindows — collects all HWNDs into $__g_VD_aEnumBuf
Func __VD_EnumWindowsCB($hWnd, $lParam)
    #forceref $lParam
    If $__g_VD_aEnumBuf[0] >= $__g_VD_ENUM_MAX Then Return 0 ; stop enumeration at hard cap
    If $__g_VD_aEnumBuf[0] >= UBound($__g_VD_aEnumBuf) - 1 Then
        ReDim $__g_VD_aEnumBuf[UBound($__g_VD_aEnumBuf) * 2]
    EndIf
    $__g_VD_aEnumBuf[0] += 1
    $__g_VD_aEnumBuf[$__g_VD_aEnumBuf[0]] = $hWnd
    Return 1
EndFunc

; Name:        __VD_EnumAllWindows
; Description: Calls Win32 EnumWindows directly to get ALL top-level windows
;              system-wide, bypassing AutoIt's WinList which is virtual-desktop-scoped.
; Return:      Array where [0] = count, [1..N] = HWNDs
Func __VD_EnumAllWindows()
    If UBound($__g_VD_aEnumBuf) < 4096 Then ReDim $__g_VD_aEnumBuf[4096]
    $__g_VD_aEnumBuf[0] = 0
    ; Register callback once and reuse (avoid alloc/free per call)
    If $__g_VD_hEnumCB = 0 Then
        $__g_VD_hEnumCB = DllCallbackRegister("__VD_EnumWindowsCB", "bool", "hwnd;lparam")
        If $__g_VD_hEnumCB = 0 Then
            _Log_Error("EnumAllWindows: DllCallbackRegister failed")
            Local $aEmpty[1] = [0]
            Return $aEmpty
        EndIf
        $__g_VD_pEnumCB = DllCallbackGetPtr($__g_VD_hEnumCB)
    EndIf
    DllCall("user32.dll", "bool", "EnumWindows", "ptr", $__g_VD_pEnumCB, "lparam", 0)
    ReDim $__g_VD_aEnumBuf[$__g_VD_aEnumBuf[0] + 1]
    Return $__g_VD_aEnumBuf
EndFunc

; Name:        _VD_EnumWindowsAllDesktops
; Description: Single-enumeration variant for multi-desktop callers. Does ONE system
;              EnumWindows + ONE desktop-number pass, tagging every top-level window
;              with its desktop, so callers that need several desktops (swap, gather,
;              all-desktops window list) enumerate once instead of once per desktop.
; Return:      2D array: [0][0] = count N; [i][0] = hWnd, [i][1] = desktop (1-based)
Func _VD_EnumWindowsAllDesktops()
    Local $aAll = __VD_EnumAllWindows()
    Local $aResult[$aAll[0] + 1][2]
    $aResult[0][0] = 0
    Local $i
    For $i = 1 To $aAll[0]
        Local $hWnd = $aAll[$i]
        If $hWnd = 0 Then ContinueLoop
        ; Pre-filter: skip child windows (have an owner/parent)
        If _WinAPI_GetParent($hWnd) <> 0 Then ContinueLoop
        ; Direct DllCall instead of wrapper to avoid function-call overhead in tight loop
        Local $aDesk = DllCall($__g_VD_hDLL, "int", "GetWindowDesktopNumber", "hwnd", $hWnd)
        If @error Or Not IsArray($aDesk) Or $aDesk[0] < 0 Then ContinueLoop
        $aResult[0][0] += 1
        Local $idx = $aResult[0][0]
        $aResult[$idx][0] = $hWnd
        $aResult[$idx][1] = $aDesk[0] + 1
    Next
    ReDim $aResult[$aResult[0][0] + 1][2]
    Return $aResult
EndFunc

; Name:        _VD_EnumWindowsOnDesktop
; Description: Returns an array of window handles on a given desktop
; Parameters:  $iDesktop - desktop index (1-based)
; Return:      Array where [0] = count, [1..N] = HWNDs
Func _VD_EnumWindowsOnDesktop($iDesktop)
    Local $aAll = _VD_EnumWindowsAllDesktops()
    Local $aResult[$aAll[0][0] + 1]
    $aResult[0] = 0
    Local $i
    For $i = 1 To $aAll[0][0]
        If $aAll[$i][1] = $iDesktop Then
            $aResult[0] += 1
            $aResult[$aResult[0]] = $aAll[$i][0]
        EndIf
    Next
    ReDim $aResult[$aResult[0] + 1]
    Return $aResult
EndFunc

; Name:        _VD_SwapDesktops
; Description: Swaps all windows between two desktops (does NOT swap labels)
; Parameters:  $iA, $iB - desktop indices (1-based)
; Return:      True on success
Func _VD_SwapDesktops($iA, $iB)
    _Log_Debug("SwapDesktops: swapping desktop " & $iA & " <-> " & $iB)

    ; Enumerate every window once (tagged with its desktop) and bucket the two
    ; desktops of interest — a swap does a single system enumeration, not one per
    ; desktop. EnumWindows returns ALL top-level windows system-wide (AutoIt's
    ; WinList("") is virtual-desktop-scoped on Win10/11).
    Local $aAll = _VD_EnumWindowsAllDesktops()
    Local $aWinA[$aAll[0][0] + 1], $aWinB[$aAll[0][0] + 1]
    $aWinA[0] = 0
    $aWinB[0] = 0
    Local $i
    For $i = 1 To $aAll[0][0]
        Local $hWnd = $aAll[$i][0]
        Local $iDesk = $aAll[$i][1]
        If $iDesk = $iA Then
            $aWinA[0] += 1
            $aWinA[$aWinA[0]] = $hWnd
        ElseIf $iDesk = $iB Then
            $aWinB[0] += 1
            $aWinB[$aWinB[0]] = $hWnd
        EndIf
    Next
    ReDim $aWinA[$aWinA[0] + 1]
    ReDim $aWinB[$aWinB[0] + 1]

    _Log_Debug("SwapDesktops: enumerated deskA=" & $aWinA[0] & " deskB=" & $aWinB[0])

    ; Move A's windows to B (small delay between each to avoid COM threading issues)
    Local $iMoved = 0, $iFailed = 0
    For $i = 1 To $aWinA[0]
        If _VD_MoveWindowToDesktop($aWinA[$i], $iB) Then
            $iMoved += 1
        Else
            $iFailed += 1
        EndIf
        If $i < $aWinA[0] Then Sleep(20)
    Next
    ; Delay between the two batches
    If $aWinA[0] > 0 And $aWinB[0] > 0 Then Sleep(50)
    ; Move B's windows to A
    For $i = 1 To $aWinB[0]
        If _VD_MoveWindowToDesktop($aWinB[$i], $iA) Then
            $iMoved += 1
        Else
            $iFailed += 1
        EndIf
        If $i < $aWinB[0] Then Sleep(20)
    Next

    _Log_Debug("SwapDesktops: moved=" & $iMoved & " failed=" & $iFailed)

    ; Allow Windows to process all moves before verification
    If $iMoved > 0 Then Sleep(150)

    ; Verify moves actually worked by spot-checking first window from each set
    Local $bVerified = True
    If $aWinA[0] > 0 Then
        Local $iCheckA = _VD_GetWindowDesktopNumber($aWinA[1])
        _Log_Debug("SwapDesktops VERIFY: A hwnd=" & $aWinA[1] & " should be on " & $iB & ", actually on " & $iCheckA)
        If $iCheckA <> $iB And $iCheckA > 0 Then $bVerified = False
    EndIf
    If $aWinB[0] > 0 Then
        Local $iCheckB = _VD_GetWindowDesktopNumber($aWinB[1])
        _Log_Debug("SwapDesktops VERIFY: B hwnd=" & $aWinB[1] & " should be on " & $iA & ", actually on " & $iCheckB)
        If $iCheckB <> $iA And $iCheckB > 0 Then $bVerified = False
    EndIf

    If Not $bVerified Then
        _Log_Error("SwapDesktops: WINDOW MOVES DID NOT TAKE EFFECT")
    EndIf

    ; Swap OS desktop names
    If _VD_HasNameSupport() Then
        Local $sNameA = _VD_GetName($iA)
        Local $sNameB = _VD_GetName($iB)
        _VD_SetName($iA, $sNameB)
        _VD_SetName($iB, $sNameA)
    EndIf

    ; Swap desktop colors
    Local $iColorA = _Cfg_GetDesktopColor($iA)
    Local $iColorB = _Cfg_GetDesktopColor($iB)
    If $iColorA <> $iColorB Then
        _Cfg_SetDesktopColor($iA, $iColorB)
        _Cfg_SetDesktopColor($iB, $iColorA)
    EndIf

    _Log_Debug("SwapDesktops: complete — moved=" & $iMoved & " failed=" & $iFailed & " verified=" & $bVerified)
    Return $bVerified
EndFunc

; Name:        _VD_RegisterNotify
; Description: Registers a window to receive a message when the virtual desktop changes.
;              The DLL posts the message to the given window via PostMessage.
; Parameters:  $hWnd - window handle to receive the notification
;              $iMsg - custom message ID (e.g. $WM_USER + 200)
; Return:      True on success, False if unsupported
Func _VD_RegisterNotify($hWnd, $iMsg)
    If $__g_VD_hDLL = -1 Then Return False
    DllCall($__g_VD_hDLL, "int", "RegisterPostMessageHook", "hwnd", $hWnd, "uint", $iMsg)
    If @error Then Return False
    Return True
EndFunc

; Name:        _VD_UnregisterNotify
; Description: Unregisters the desktop change notification hook
; Parameters:  $hWnd - the window handle that was registered
Func _VD_UnregisterNotify($hWnd)
    If $__g_VD_hDLL = -1 Then Return
    DllCall($__g_VD_hDLL, "int", "UnregisterPostMessageHook", "hwnd", $hWnd)
EndFunc

; Name:        _VD_CreateDesktop
; Description: Creates a new virtual desktop
; Return:      True on success, False on failure or unsupported
Func _VD_CreateDesktop()
    __VD_Call("CreateDesktop", "int")
    If @error Then Return False
    _VD_InvalidateCountCache()
    Return True
EndFunc

; Name:        _VD_RemoveDesktop
; Description: Removes a virtual desktop. Windows on the removed desktop are
;              moved to the fallback desktop.
; Parameters:  $iDesktop - desktop index to remove (1-based)
;              $iFallback - desktop to move windows to (1-based, default: adjacent)
; Return:      True on success, False on failure or unsupported
Func _VD_RemoveDesktop($iDesktop, $iFallback = Default)
    Local $iOldCount = _VD_GetCount()
    If $iFallback = Default Then
        If $iDesktop > 1 Then
            $iFallback = $iDesktop - 1
        Else
            $iFallback = 2
        EndIf
    EndIf
    Local $aArgs[4] = ["int", $iDesktop - 1, "int", $iFallback - 1]
    Local $aResult = __VD_Call("RemoveDesktop", "int", $aArgs)
    If @error Then Return False
    _VD_InvalidateCountCache()
    _Cfg_RemoveDesktopColorAndShift($iDesktop, $iOldCount)
    Return True
EndFunc

; Name:        _VD_PinWindow
; Description: Pins a window to appear on all virtual desktops
; Parameters:  $hWnd - window handle
; Return:      True on success, False on failure
Func _VD_PinWindow($hWnd)
    If $__g_VD_hDLL = -1 Then Return False
    Local $aResult = DllCall($__g_VD_hDLL, "int", "PinWindow", "hwnd", $hWnd)
    If @error Then
        _Log_Debug("PinWindow DllCall FAILED: hwnd=" & $hWnd & " err=" & @error)
        Return False
    EndIf
    If Not IsArray($aResult) Then
        _Log_Debug("PinWindow non-array result: hwnd=" & $hWnd)
        Return False
    EndIf
    _Log_Debug("PinWindow: hwnd=" & $hWnd & " ret=" & $aResult[0])
    Return True
EndFunc

; Name:        _VD_UnpinWindow
; Description: Unpins a window from all virtual desktops
; Parameters:  $hWnd - window handle
; Return:      True on success, False on failure
Func _VD_UnpinWindow($hWnd)
    If $__g_VD_hDLL = -1 Then Return False
    Local $aResult = DllCall($__g_VD_hDLL, "int", "UnPinWindow", "hwnd", $hWnd)
    If @error Then
        _Log_Debug("UnpinWindow DllCall FAILED: hwnd=" & $hWnd & " err=" & @error)
        Return False
    EndIf
    If Not IsArray($aResult) Then
        _Log_Debug("UnpinWindow non-array result: hwnd=" & $hWnd)
        Return False
    EndIf
    _Log_Debug("UnpinWindow: hwnd=" & $hWnd & " ret=" & $aResult[0])
    Return True
EndFunc

; Name:        _VD_IsPinnedWindow
; Description: Checks if a window is pinned to all virtual desktops
; Parameters:  $hWnd - window handle
; Return:      True if pinned, False otherwise
Func _VD_IsPinnedWindow($hWnd)
    If $__g_VD_hDLL = -1 Then Return False
    Local $aResult = DllCall($__g_VD_hDLL, "int", "IsPinnedWindow", "hwnd", $hWnd)
    If @error Then
        _Log_Debug("IsPinnedWindow DllCall FAILED: hwnd=" & $hWnd & " err=" & @error)
        Return False
    EndIf
    If Not IsArray($aResult) Then
        _Log_Debug("IsPinnedWindow non-array result: hwnd=" & $hWnd)
        Return False
    EndIf
    _Log_Debug("IsPinnedWindow: hwnd=" & $hWnd & " ret=" & $aResult[0])
    Return ($aResult[0] = 1)
EndFunc

; Name:        _VD_PinApp
; Description: Pins all windows of an app to appear on all virtual desktops
; Parameters:  $hWnd - window handle (identifies the app)
; Return:      True on success, False on failure
Func _VD_PinApp($hWnd)
    If $__g_VD_hDLL = -1 Then Return False
    Local $aResult = DllCall($__g_VD_hDLL, "int", "PinApp", "hwnd", $hWnd)
    If @error Then
        _Log_Debug("PinApp DllCall FAILED: hwnd=" & $hWnd & " err=" & @error)
        Return False
    EndIf
    If Not IsArray($aResult) Then
        _Log_Debug("PinApp non-array result: hwnd=" & $hWnd)
        Return False
    EndIf
    _Log_Debug("PinApp: hwnd=" & $hWnd & " ret=" & $aResult[0])
    Return True
EndFunc

; Name:        _VD_UnpinApp
; Description: Unpins all windows of an app from all virtual desktops
; Parameters:  $hWnd - window handle (identifies the app)
; Return:      True on success, False on failure
Func _VD_UnpinApp($hWnd)
    If $__g_VD_hDLL = -1 Then Return False
    Local $aResult = DllCall($__g_VD_hDLL, "int", "UnPinApp", "hwnd", $hWnd)
    If @error Then
        _Log_Debug("UnpinApp DllCall FAILED: hwnd=" & $hWnd & " err=" & @error)
        Return False
    EndIf
    If Not IsArray($aResult) Then
        _Log_Debug("UnpinApp non-array result: hwnd=" & $hWnd)
        Return False
    EndIf
    _Log_Debug("UnpinApp: hwnd=" & $hWnd & " ret=" & $aResult[0])
    Return True
EndFunc

; Name:        _VD_IsPinnedApp
; Description: Checks if an app is pinned to all virtual desktops
; Parameters:  $hWnd - window handle (identifies the app)
; Return:      True if pinned, False otherwise
Func _VD_IsPinnedApp($hWnd)
    If $__g_VD_hDLL = -1 Then Return False
    Local $aResult = DllCall($__g_VD_hDLL, "int", "IsPinnedApp", "hwnd", $hWnd)
    If @error Then
        _Log_Debug("IsPinnedApp DllCall FAILED: hwnd=" & $hWnd & " err=" & @error)
        Return False
    EndIf
    If Not IsArray($aResult) Then
        _Log_Debug("IsPinnedApp non-array result: hwnd=" & $hWnd)
        Return False
    EndIf
    _Log_Debug("IsPinnedApp: hwnd=" & $hWnd & " ret=" & $aResult[0])
    Return ($aResult[0] = 1)
EndFunc

; Name:        _VD_TogglePinWindow
; Description: Toggles the pin state of a window on all virtual desktops
; Parameters:  $hWnd - window handle
; Return:      True if now pinned, False if now unpinned
Func _VD_TogglePinWindow($hWnd)
    If _VD_IsPinnedWindow($hWnd) Then
        _VD_UnpinWindow($hWnd)
        Return False
    Else
        _VD_PinWindow($hWnd)
        Return True
    EndIf
EndFunc

; Name:        _VD_Shutdown
; Description: Closes the DLL handle
Func _VD_Shutdown()
    ; Flush any pending deferred native-OSD-suppression restore so the client-area
    ; animation flag is never left OFF when the app exits.
    __VD_FlushAnimRestore()
    If $__g_VD_hEnumCB <> 0 Then
        DllCallbackFree($__g_VD_hEnumCB)
        $__g_VD_hEnumCB = 0
        $__g_VD_pEnumCB = 0
    EndIf
    If $__g_VD_hDLL <> -1 Then
        DllClose($__g_VD_hDLL)
        $__g_VD_hDLL = -1
    EndIf
EndFunc
