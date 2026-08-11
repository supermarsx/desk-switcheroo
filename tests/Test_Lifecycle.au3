#include-once

; ===============================================================
; Tests for includes\Lifecycle.au3
; Pure unit tests — no GUI or process exit is triggered
; ===============================================================

Func _RunTest_Lifecycle()
    _Test_Suite("Lifecycle")

    _Test_AssertFalse("Graceful shutdown never reports a crash", _Lifecycle_ShouldReportCrash(True, $EXITCLOSE_BYEXIT))
    _Test_AssertFalse("Native systray exit is expected", _Lifecycle_ShouldReportCrash(False, $EXITCLOSE_BYCLICK))
    _Test_AssertFalse("User logoff is expected", _Lifecycle_ShouldReportCrash(False, $EXITCLOSE_BYLOGOFF))
    _Test_AssertFalse("Windows shutdown is expected", _Lifecycle_ShouldReportCrash(False, $EXITCLOSE_BYSHUTDOWN))
    _Test_AssertTrue("Unguarded natural exit remains reportable", _Lifecycle_ShouldReportCrash(False, $EXITCLOSE_NORMAL))
    _Test_AssertTrue("Unguarded Exit call remains reportable for forced-exit diagnostics", _Lifecycle_ShouldReportCrash(False, $EXITCLOSE_BYEXIT))
EndFunc
