#include-once

; ===============================================================
; Tests for includes\WidgetArrow.au3
; ===============================================================

Func _RunTest_WidgetArrow()
    _Test_Suite("Widget arrow clipboard guard")

    _Test_AssertEqual("Ordinary left-down remains unchanged", _
        _WidgetArrow_NoCopyMessage($__WIDGET_ARROW_WM_LBUTTONDOWN), $__WIDGET_ARROW_WM_LBUTTONDOWN)
    _Test_AssertEqual("Client double-click becomes an ordinary click", _
        _WidgetArrow_NoCopyMessage($__WIDGET_ARROW_WM_LBUTTONDBLCLK), $__WIDGET_ARROW_WM_LBUTTONDOWN)
    _Test_AssertEqual("Non-client double-click becomes an ordinary click", _
        _WidgetArrow_NoCopyMessage($__WIDGET_ARROW_WM_NCLBUTTONDBLCLK), $__WIDGET_ARROW_WM_NCLBUTTONDOWN)
    _Test_AssertEqual("Unrelated messages remain unchanged", _WidgetArrow_NoCopyMessage(0x0200), 0x0200)

    ; Exercise the real subclass installation without opening or modifying the clipboard.
    Local $hGui = GUICreate("Widget arrow no-copy test", 120, 40)
    Local $idLeft = GUICtrlCreateLabel(ChrW(9664), 0, 0, 40, 40, $SS_NOTIFY)
    Local $idRight = GUICtrlCreateLabel(ChrW(9654), 80, 0, 40, 40, $SS_NOTIFY)
    _Test_AssertTrue("Arrow STATIC controls accept the no-copy subclass", _
        _WidgetArrow_NoCopyInstall($idLeft, $idRight))
    _Test_AssertTrue("No-copy subclass reports installed", _WidgetArrow_NoCopyInstalled())
    _WidgetArrow_NoCopyRemove()
    _Test_AssertFalse("No-copy subclass is removable", _WidgetArrow_NoCopyInstalled())
    GUIDelete($hGui)
EndFunc
