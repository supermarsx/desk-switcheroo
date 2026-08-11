#include-once
#include <AutoItConstants.au3>

; #INDEX# =======================================================
; Title .........: Lifecycle
; Description ...: Pure process-exit classification helpers
; ===============================================================

; Name:        _Lifecycle_ShouldReportCrash
; Description: Decides whether an OnAutoItExit callback represents an abnormal exit.
;              Native systray exit, user logoff, and Windows shutdown are intentional
;              lifecycle events and must never open the crash dialog. A guarded app
;              shutdown is also expected regardless of the AutoIt exit method.
; Parameters:  $bShuttingDown - app's graceful-shutdown guard
;              $iExitMethod   - @exitMethod captured by the exit callback
; Return:      True only when the exit should be reported as a crash
Func _Lifecycle_ShouldReportCrash($bShuttingDown, $iExitMethod)
    If $bShuttingDown Then Return False

    Switch $iExitMethod
        Case $EXITCLOSE_BYCLICK, $EXITCLOSE_BYLOGOFF, $EXITCLOSE_BYSHUTDOWN
            Return False
    EndSwitch

    Return True
EndFunc
