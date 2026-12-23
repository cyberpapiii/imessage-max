import Dispatch

enum DispatchDeadline {
    static func arm(_ duration: Duration, _ action: @escaping @Sendable () -> Void) -> any DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.setEventHandler(handler: action)
        timer.schedule(deadline: .now() + AsyncTimeout.dispatchInterval(for: duration))
        timer.resume()
        return timer
    }
}
