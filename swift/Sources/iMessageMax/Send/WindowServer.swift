import AppKit
import ApplicationServices

/// The few private window-server calls that starting a group needs. macOS has
/// no public way to move another app to a desktop. Each is looked up by name
/// at run time, so on a macOS that dropped one `shared` is nil and nothing
/// is attempted.
struct WindowServer: @unchecked Sendable {
    struct Desktops: Equatable {
        /// The desktop or full-screen space each display shows now.
        var showing: Set<UInt64> = []
        /// Ordinary desktops, grouped by display, in Mission Control order.
        var byDisplay: [[UInt64]] = []
        /// The display of each group: its UUID, or "Main" when all displays
        /// share their desktops.
        var displays: [String] = []

        /// A desktop nobody is looking at. The last is the least likely to be
        /// one the user switches to next.
        var spare: UInt64? {
            byDisplay.lazy.compactMap { desktops in desktops.last { !showing.contains($0) } }.first
        }

        func bounds(ofDisplayWith desktop: UInt64) -> CGRect? {
            let active = Self.activeDisplays()
            let name = byDisplay.firstIndex { $0.contains(desktop) }.map { displays[$0] }
            let match = active.first { id in
                CGDisplayCreateUUIDFromDisplayID(id).map {
                    CFUUIDCreateString(nil, $0.takeRetainedValue()) as String == name
                } ?? false
            }
            // Shared desktops span the displays. The one furthest right has
            // no other beside its right edge.
            return match.map(CGDisplayBounds) ?? active.map(CGDisplayBounds).max { $0.maxX < $1.maxX }
        }

        /// Where a window shows only a sliver on the display of `desktop`.
        func corner(onDisplayWith desktop: UInt64) -> CGRect? {
            bounds(ofDisplayWith: desktop).map { Self.corner(on: $0, among: Self.activeDisplays().map(CGDisplayBounds)) }
        }

        /// The bottom right corner, or the bottom left when another display
        /// is to the right and would show the rest of the window.
        static func corner(on display: CGRect, among all: [CGRect]) -> CGRect {
            // macOS keeps this much of Messages on the screen.
            let titleBar: CGFloat = 52
            let size = CGSize(width: SavedPosition.copyWidth, height: min(display.height * 0.9, 1000).rounded())
            let corners = [display.maxX - 1, display.minX - size.width + 1].map {
                CGRect(origin: CGPoint(x: $0, y: display.maxY - titleBar), size: size)
            }
            func spill(_ corner: CGRect) -> CGFloat {
                all.filter { $0 != display }.map { $0.intersection(corner) }.reduce(0) { $0 + $1.width * $1.height }
            }
            return spill(corners[0]) <= spill(corners[1]) ? corners[0] : corners[1]
        }

        fileprivate static func activeDisplays() -> [CGDirectDisplayID] {
            var active = [CGDirectDisplayID](repeating: 0, count: 16)
            var count: UInt32 = 0
            CGGetActiveDisplayList(UInt32(active.count), &active, &count)
            return Array(active.prefix(Int(count)))
        }

        init() {}

        /// `CGSCopyManagedDisplaySpaces`' answer.
        init(displays: [[String: Any]]) {
            func id(_ space: [String: Any]?) -> UInt64? { (space?["id64"] as? NSNumber)?.uint64Value }
            showing = Set(displays.compactMap { id($0["Current Space"] as? [String: Any]) })
            self.displays = displays.map { $0["Display Identifier"] as? String ?? "" }
            byDisplay = displays.map { display in
                (display["Spaces"] as? [[String: Any]] ?? [])
                    .filter { ($0["type"] as? NSNumber)?.intValue == 0 }.compactMap(id)
            }
        }
    }

    private typealias Connection = @convention(c) () -> Int32
    private typealias CopyDisplays = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private typealias CopySpaces = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private typealias Assign = @convention(c) (Int32, pid_t, UInt64) -> Int32
    private typealias PostRecord = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Int32
    private typealias ProcessForPID = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Int32
    private typealias FrontProcess = @convention(c) (UnsafeMutableRawPointer) -> Int32
    private typealias WindowID = @convention(c) (AXUIElement, UnsafeMutablePointer<UInt32>) -> AXError

    static let shared = WindowServer()

    private let connection: Connection
    private let copyDisplays: CopyDisplays
    private let copySpaces: CopySpaces
    private let assignProcess: Assign
    private let postRecord: PostRecord
    private let processForPID: ProcessForPID
    private let frontProcess: FrontProcess
    private let windowID: WindowID

    private init?() {
        guard let library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY) else { return nil }
        let anywhere = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT
        func find<T>(_ name: String, _ type: T.Type) -> T? {
            guard let symbol = dlsym(library, name) ?? dlsym(anywhere, name) else {
                Log.warning("Starting a group is unavailable: this macOS has no \(name)")
                return nil
            }
            return unsafeBitCast(symbol, to: type)
        }
        guard let connection = find("CGSMainConnectionID", Connection.self),
              let copyDisplays = find("CGSCopyManagedDisplaySpaces", CopyDisplays.self),
              let copySpaces = find("CGSCopySpacesForWindows", CopySpaces.self),
              let assignProcess = find("SLSProcessAssignToSpace", Assign.self),
              let postRecord = find("SLPSPostEventRecordTo", PostRecord.self),
              let processForPID = find("GetProcessForPID", ProcessForPID.self),
              let frontProcess = find("_SLPSGetFrontProcess", FrontProcess.self),
              let windowID = find("_AXUIElementGetWindow", WindowID.self)
        else { return nil }
        self.connection = connection
        self.copyDisplays = copyDisplays
        self.copySpaces = copySpaces
        self.assignProcess = assignProcess
        self.postRecord = postRecord
        self.processForPID = processForPID
        self.frontProcess = frontProcess
        self.windowID = windowID
    }

    func desktops() -> Desktops {
        Desktops(displays: copyDisplays(connection())?.takeRetainedValue() as? [[String: Any]] ?? [])
    }

    func desktop(ofWindow window: UInt32) -> UInt64? {
        let all: Int32 = 7
        let spaces = copySpaces(connection(), all, [NSNumber(value: window)] as CFArray)?.takeRetainedValue()
        return (spaces as? [NSNumber])?.first?.uint64Value
    }

    /// The call behind the Dock's Options > Assign To. It moves the process's
    /// windows at once, and new ones open there too. 0 ends the assignment
    /// and leaves the windows where they are.
    func assign(_ pid: pid_t, to desktop: UInt64) {
        _ = assignProcess(connection(), pid, desktop)
    }

    /// Tells the app that this window has, or has lost, the keyboard, without
    /// raising it or touching the user's front app. The record's layout comes
    /// from yabai's focus-without-raise.
    func setKeyWindow(_ window: UInt32, of pid: pid_t, _ isKey: Bool) {
        var process: UInt64 = 0
        guard processForPID(pid, &process) == noErr else { return }
        var record = [UInt8](repeating: 0, count: 0xf8)
        record[0x04] = 0xf8
        record[0x08] = 0x0d
        record[0x8a] = isKey ? 1 : 2
        withUnsafeBytes(of: window) { record.replaceSubrange(0x3c..<0x40, with: $0) }
        _ = record.withUnsafeMutableBytes { postRecord(&process, $0.baseAddress!) }
    }

    /// Read from the window server, because `NSWorkspace` and
    /// `NSRunningApplication` go stale in a process with no AppKit run loop.
    func isFrontmost(_ pid: pid_t) -> Bool {
        var front: UInt64 = 0
        var process: UInt64 = 0
        return frontProcess(&front) == noErr && processForPID(pid, &process) == noErr && front == process
    }

    func windowNumber(_ window: AXUIElement) -> UInt32? {
        var number: UInt32 = 0
        return windowID(window, &number) == .success && number != 0 ? number : nil
    }

    func bounds(ofWindow window: UInt32) -> CGRect? {
        let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], window) as? [[String: Any]]
        guard let bounds = info?.first?[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bounds)
    }

    func showsMoreThanSliver(_ pid: pid_t) -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let displays = Desktops.activeDisplays().map(CGDisplayBounds)
        return windows.contains { window in
            guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue != 0,
                  let bounds = (window[kCGWindowBounds as String] as? NSDictionary).flatMap(CGRect.init(dictionaryRepresentation:))
            else { return false }
            return displays.contains { $0.intersection(bounds).width > 2 }
        }
    }
}
