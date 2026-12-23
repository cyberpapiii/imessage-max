import Dispatch

/// Not a sleeping task: on this launchd-run service those have repeatedly
/// aborted in swift_task_dealloc when they wake.
///
/// Not asyncAfter: a cancelled work item stays enqueued, with everything it
/// captured, until its deadline. Every served request retained its 300 s
/// timer, and sustained load carried tens of MB of dead timers. Cancelling a
/// timer source releases it immediately.
enum DispatchDeadline {
    static func arm(_ duration: Duration, _ action: @escaping @Sendable () -> Void) -> any DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.setEventHandler(handler: action)
        timer.schedule(deadline: .now() + AsyncTimeout.dispatchInterval(for: duration))
        timer.resume()
        return timer
    }
}
