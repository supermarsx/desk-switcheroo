#include-once
#include <WinAPISysWin.au3>

; #INDEX# =======================================================
; Title .........: WidgetArrow
; Description ...: Mouse-message guard for the main widget arrow labels
; ===============================================================

Global Const $__WIDGET_ARROW_GWL_WNDPROC = -4
Global Const $__WIDGET_ARROW_WM_NCLBUTTONDOWN = 0x00A1
Global Const $__WIDGET_ARROW_WM_NCLBUTTONDBLCLK = 0x00A3
Global Const $__WIDGET_ARROW_WM_LBUTTONDOWN = 0x0201
Global Const $__WIDGET_ARROW_WM_LBUTTONDBLCLK = 0x0203

Global $__g_WidgetArrow_hLeft = 0, $__g_WidgetArrow_hRight = 0
Global $__g_WidgetArrow_pLeftPrevProc = 0, $__g_WidgetArrow_pRightPrevProc = 0
Global $__g_WidgetArrow_hProcCallback = 0, $__g_WidgetArrow_pProcCallback = 0

; Name:        _WidgetArrow_NoCopyMessage
; Description: Maps a static-control double-click to a normal click. Windows otherwise
;              copies an SS_NOTIFY static control's caption to the clipboard.
; Return:      Message to forward to the original STATIC window procedure.
Func _WidgetArrow_NoCopyMessage($iMsg)
    Switch $iMsg
        Case $__WIDGET_ARROW_WM_LBUTTONDBLCLK
            Return $__WIDGET_ARROW_WM_LBUTTONDOWN
        Case $__WIDGET_ARROW_WM_NCLBUTTONDBLCLK
            Return $__WIDGET_ARROW_WM_NCLBUTTONDOWN
    EndSwitch
    Return $iMsg
EndFunc

; Name:        _WidgetArrow_NoCopyInstall
; Description: Subclasses the two SS_NOTIFY arrow labels so double-clicks remain clicks
;              and never invoke the native copy-caption behavior.
Func _WidgetArrow_NoCopyInstall($idLeft, $idRight)
    _WidgetArrow_NoCopyRemove()

    $__g_WidgetArrow_hLeft = GUICtrlGetHandle($idLeft)
    $__g_WidgetArrow_hRight = GUICtrlGetHandle($idRight)
    If Not IsHWnd($__g_WidgetArrow_hLeft) Or Not IsHWnd($__g_WidgetArrow_hRight) Then
        __WidgetArrow_NoCopyReset()
        Return False
    EndIf

    $__g_WidgetArrow_hProcCallback = DllCallbackRegister("__WidgetArrow_NoCopyWndProc", _
        "lresult", "hwnd;uint;wparam;lparam")
    If @error Or $__g_WidgetArrow_hProcCallback = 0 Then
        __WidgetArrow_NoCopyReset()
        Return False
    EndIf
    $__g_WidgetArrow_pProcCallback = DllCallbackGetPtr($__g_WidgetArrow_hProcCallback)
    If $__g_WidgetArrow_pProcCallback = 0 Then
        DllCallbackFree($__g_WidgetArrow_hProcCallback)
        __WidgetArrow_NoCopyReset()
        Return False
    EndIf

    $__g_WidgetArrow_pLeftPrevProc = _WinAPI_SetWindowLong($__g_WidgetArrow_hLeft, _
        $__WIDGET_ARROW_GWL_WNDPROC, $__g_WidgetArrow_pProcCallback)
    If $__g_WidgetArrow_pLeftPrevProc = 0 Then
        DllCallbackFree($__g_WidgetArrow_hProcCallback)
        __WidgetArrow_NoCopyReset()
        Return False
    EndIf

    $__g_WidgetArrow_pRightPrevProc = _WinAPI_SetWindowLong($__g_WidgetArrow_hRight, _
        $__WIDGET_ARROW_GWL_WNDPROC, $__g_WidgetArrow_pProcCallback)
    If $__g_WidgetArrow_pRightPrevProc = 0 Then
        _WinAPI_SetWindowLong($__g_WidgetArrow_hLeft, $__WIDGET_ARROW_GWL_WNDPROC, _
            $__g_WidgetArrow_pLeftPrevProc)
        DllCallbackFree($__g_WidgetArrow_hProcCallback)
        __WidgetArrow_NoCopyReset()
        Return False
    EndIf

    Return True
EndFunc

Func _WidgetArrow_NoCopyInstalled()
    Return $__g_WidgetArrow_hProcCallback <> 0 And $__g_WidgetArrow_pLeftPrevProc <> 0 And _
        $__g_WidgetArrow_pRightPrevProc <> 0
EndFunc

; Name:        _WidgetArrow_NoCopyRemove
; Description: Restores the two native STATIC procedures before freeing the callback.
Func _WidgetArrow_NoCopyRemove()
    If IsHWnd($__g_WidgetArrow_hLeft) And $__g_WidgetArrow_pLeftPrevProc <> 0 Then _
        _WinAPI_SetWindowLong($__g_WidgetArrow_hLeft, $__WIDGET_ARROW_GWL_WNDPROC, _
            $__g_WidgetArrow_pLeftPrevProc)
    If IsHWnd($__g_WidgetArrow_hRight) And $__g_WidgetArrow_pRightPrevProc <> 0 Then _
        _WinAPI_SetWindowLong($__g_WidgetArrow_hRight, $__WIDGET_ARROW_GWL_WNDPROC, _
            $__g_WidgetArrow_pRightPrevProc)
    If $__g_WidgetArrow_hProcCallback <> 0 Then DllCallbackFree($__g_WidgetArrow_hProcCallback)
    __WidgetArrow_NoCopyReset()
EndFunc

Func __WidgetArrow_NoCopyWndProc($hWnd, $iMsg, $wParam, $lParam)
    Local $pPrevProc = 0
    If $hWnd = $__g_WidgetArrow_hLeft Then
        $pPrevProc = $__g_WidgetArrow_pLeftPrevProc
    ElseIf $hWnd = $__g_WidgetArrow_hRight Then
        $pPrevProc = $__g_WidgetArrow_pRightPrevProc
    EndIf
    If $pPrevProc = 0 Then Return 0

    Return _WinAPI_CallWindowProc($pPrevProc, $hWnd, _WidgetArrow_NoCopyMessage($iMsg), _
        $wParam, $lParam)
EndFunc

Func __WidgetArrow_NoCopyReset()
    $__g_WidgetArrow_hLeft = 0
    $__g_WidgetArrow_hRight = 0
    $__g_WidgetArrow_pLeftPrevProc = 0
    $__g_WidgetArrow_pRightPrevProc = 0
    $__g_WidgetArrow_hProcCallback = 0
    $__g_WidgetArrow_pProcCallback = 0
EndFunc
