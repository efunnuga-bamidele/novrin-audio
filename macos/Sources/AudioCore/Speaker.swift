import AVFoundation
import os

/// The speakers or headphones that are chosen in macOS.
public final class Speaker: SoundOutput, @unchecked Sendable {
    private typealias Pull = @Sendable (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>, Int, Double) -> Void
    private let lock = NSLock()
    private var engine: AVAudioEngine?, observer: (any NSObjectProtocol)?
    /// Goes up with each start and stop. Only the newest may put its engine here.
    private var newest = 0
    /// Called when there is no output any more.
    public var onLost: @Sendable (String) -> Void = { _ in }
    public init() {}

    public func start(rate: Int, pull: @escaping @Sendable (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>, Int, Double) -> Void) throws {
        try begin(lock.withLock { newest += 1; return newest }, rate, pull)
    }
    private func begin(_ number: Int, _ rate: Int, _ pull: @escaping Pull) throws {
        clear(number)
        let engine = try Self.make(rate, pull)
        // Headphones were plugged in or out: go on with what is there now
        let o = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.renew(number, rate, pull) }
        }
        let isNewest = lock.withLock { guard newest == number else { return false }; self.engine = engine; observer = o; return true }
        if !isNewest { NotificationCenter.default.removeObserver(o); engine.stop() }
    }
    private func renew(_ old: Int, _ rate: Int, _ pull: @escaping Pull) {
        guard let number = lock.withLock({ () -> Int? in guard newest == old else { return nil }; newest += 1; return newest }) else { return }
        do { try begin(number, rate, pull) } catch { if lock.withLock({ newest == number }) { onLost(error.localizedDescription) } }
    }
    /// Stops what plays, unless something newer has begun.
    private func clear(_ number: Int) {
        let (e, o) = lock.withLock { () -> (AVAudioEngine?, (any NSObjectProtocol)?) in guard newest == number else { return (nil, nil) }; defer { engine = nil; observer = nil }; return (engine, observer) }
        if let o { NotificationCenter.default.removeObserver(o) }
        e?.stop()
    }
    public func stop() { clear(lock.withLock { newest += 1; return newest }) }
    private static func make(_ rate: Int, _ pull: @escaping @Sendable (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>, Int, Double) -> Void) throws -> AVAudioEngine {
        let engine = AVAudioEngine()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2), engine.outputNode.outputFormat(forBus: 0).channelCount > 0 else { throw Trouble(.gone, "No speakers or headphones were found.") }
        let late = Late()
        let node = AVAudioSourceNode(format: format, renderBlock: block(pull, late))
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.prepare()
        try engine.start()
        late.set(engine.outputNode.presentationLatency)
        return engine
    }
    /// How long the way to the ear takes. Known only when the engine runs.
    private final class Late: Sendable {
        private let seconds = OSAllocatedUnfairLock<Double?>(initialState: nil)
        func set(_ s: Double) { seconds.withLock { $0 = s } }
        func get() -> Double? { seconds.withLock { $0 } }
    }
    /// Runs on the sound system's own thread, so it must not belong to anybody else.
    private static func block(_ pull: @escaping @Sendable (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>, Int, Double) -> Void, _ late: Late) -> AVAudioSourceNodeRenderBlock {
        { _, stamp, n, list in
            let b = UnsafeMutableAudioBufferListPointer(list)
            guard b.count == 2, let l = b[0].mData?.assumingMemoryBound(to: Float.self), let r = b[1].mData?.assumingMemoryBound(to: Float.self) else { return kAudioUnitErr_FormatNotSupported }
            // Until then silence, so that no sound gets a wrong time
            guard let wait = late.get() else { l.update(repeating: 0, count: Int(n)); r.update(repeating: 0, count: Int(n)); return noErr }
            let t = stamp.pointee, clock = t.mFlags.contains(.hostTimeValid) && t.mHostTime > 0 ? AVAudioTime.seconds(forHostTime: t.mHostTime) : Transport.clock
            pull(l, r, Int(n), clock + wait)
            return noErr
        }
    }
}
