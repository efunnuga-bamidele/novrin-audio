import AVFoundation

/// The speakers or headphones that are chosen in macOS.
public final class Speaker: SoundOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?, observer: (any NSObjectProtocol)?
    /// Called when there is no output any more.
    public var onLost: @Sendable (String) -> Void = { _ in }
    public init() {}

    public func start(rate: Int, pull: @escaping @Sendable (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>, Int, Double) -> Void) throws {
        stop()
        let engine = try Self.make(rate, pull)
        lock.withLock { self.engine = engine }
        // Headphones were plugged in or out: go on with what is there now
        let o = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.renew(engine, rate, pull) }
        }
        lock.withLock { observer = o }
    }
    private func renew(_ old: AVAudioEngine, _ rate: Int, _ pull: @escaping @Sendable (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>, Int, Double) -> Void) {
        guard lock.withLock({ engine === old }) else { return }
        do { try start(rate: rate, pull: pull) } catch { onLost(error.localizedDescription) }
    }
    private static func make(_ rate: Int, _ pull: @escaping @Sendable (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>, Int, Double) -> Void) throws -> AVAudioEngine {
        let engine = AVAudioEngine()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2), engine.outputNode.outputFormat(forBus: 0).channelCount > 0 else { throw Trouble(.gone, "No speakers or headphones were found.") }
        let late = Late()
        let node = AVAudioSourceNode(format: format, renderBlock: block(pull, late))
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.prepare()
        try engine.start()
        late.seconds = engine.outputNode.presentationLatency
        return engine
    }
    private final class Late: @unchecked Sendable { var seconds = 0.0 }
    /// Runs on the sound system's own thread, so it must not belong to anybody else.
    private static func block(_ pull: @escaping @Sendable (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>, Int, Double) -> Void, _ late: Late) -> AVAudioSourceNodeRenderBlock {
        { _, stamp, n, list in
            let b = UnsafeMutableAudioBufferListPointer(list)
            guard b.count == 2, let l = b[0].mData?.assumingMemoryBound(to: Float.self), let r = b[1].mData?.assumingMemoryBound(to: Float.self) else { return kAudioUnitErr_FormatNotSupported }
            let t = stamp.pointee, clock = t.mFlags.contains(.hostTimeValid) && t.mHostTime > 0 ? AVAudioTime.seconds(forHostTime: t.mHostTime) : Transport.clock
            pull(l, r, Int(n), clock + late.seconds)
            return noErr
        }
    }
    public func stop() {
        let (e, o) = lock.withLock { defer { engine = nil; observer = nil }; return (engine, observer) }
        if let o { NotificationCenter.default.removeObserver(o) }
        e?.stop()
    }
}
