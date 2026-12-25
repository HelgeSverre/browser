/// The strictness of the running code and the script or module it comes from. The evaluator
/// saves and replaces this for each body it runs. A compiled function links its own frame instead.
struct JSRunningCode {
    fileprivate let strict: Bool
    fileprivate let referrer: JSDynamicImportReferrer?
    /// The innermost compiled function when the evaluator started the body.
    fileprivate let frame: JSFramePointer?
}

extension JSInterpreter {
    private var runningCode: JSRunningCode {
        @inline(__always) get {
            let state = executionState
            return JSRunningCode(
                strict: state.pointee.strict,
                referrer: state.pointee.referrer,
                frame: state.pointee.referrerFrame
            )
        }
        @inline(__always) set {
            let state = executionState
            state.pointee.strict = newValue.strict
            state.pointee.referrer = newValue.referrer
            state.pointee.referrerFrame = newValue.frame
        }
    }

    /// Starts a body for the evaluator. The caller passes the result to `endCode` afterwards.
    /// Code without a script or module of its own leaves the one around it active.
    @inline(__always)
    func beginCode(strict: Bool, referrer: JSDynamicImportReferrer?) -> JSRunningCode {
        let saved = runningCode
        runningCode = JSRunningCode(
            strict: strict,
            referrer: referrer ?? activeReferrer,
            frame: executionState.pointee.frame
        )
        return saved
    }

    @inline(__always)
    func endCode(_ saved: JSRunningCode) { runningCode = saved }

    /// ECMA-262 §9.4.1 GetActiveScriptOrModule.
    var activeReferrer: JSDynamicImportReferrer? {
        let state = executionState
        var frame = state.pointee.frame
        while let current = frame, current != state.pointee.referrerFrame {
            if let referrer = current.pointee.function.takeUnretainedValue().referrer { return referrer }
            frame = current.pointee.caller
        }
        return state.pointee.referrer
    }
}
