import Foundation

/// A line in the debug server's `/log` (Debug builds); for following focus
/// and remote input on a real Apple TV.
func debugTrace(_ message: @autoclosure () -> String) {
    #if DEBUG
    let line = String(format: "%.3f tv %@", Date().timeIntervalSince1970, message())
    Task { @MainActor in DebugServer.shared.append(line) }
    #endif
}
