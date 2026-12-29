import Foundation
import NovrinKit

/// Gives up the internet for as long as the app runs. macOS refuses every connection from then on, whatever the code tries.
@MainActor enum NoInternet {
    private(set) static var isShut = false
    private static let marker = "internet-block.trying"

    /// Apple calls this function old, but it is what `sandbox-exec` and browsers use. If a future macOS ends the app here,
    /// the marker is still there at the next start, and this macOS is not asked again.
    static func shut(marksIn folder: AppFolder) {
        guard !isShut else { return }
        let system = ProcessInfo.processInfo.operatingSystemVersionString
        guard (try? String(contentsOf: folder.file(marker), encoding: .utf8)) != system else { return }
        try? folder.write(Data(system.utf8), to: marker)
        var why: UnsafeMutablePointer<CChar>?
        isShut = sandbox_init("(version 1)(allow default)(deny network*)", 0, &why) == 0
        try? FileManager.default.removeItem(at: folder.file(marker))
    }
}

@_silgen_name("sandbox_init") private func sandbox_init(_ profile: UnsafePointer<CChar>, _ flags: UInt64, _ error: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32
