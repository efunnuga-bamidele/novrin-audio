import AVFoundation
import CoreAudio

/// The real microphone. The engine is made when a recording begins and thrown away when it stops: this is the only place in the app that can listen.
@MainActor public final class Microphone: SoundInput {
    private var engine: AVAudioEngine?, observer: (any NSObjectProtocol)?
    public init() {}

    public var permission: Permission {
        switch AVCaptureDevice.authorizationStatus(for: .audio) { case .authorized: .given; case .notDetermined: .notAsked; default: .refused }
    }
    public func askPermission() async -> Bool { await AVCaptureDevice.requestAccess(for: .audio) }

    // MARK: The list

    private static func numbers(_ object: AudioObjectID, _ what: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [UInt32] {
        var a = AudioObjectPropertyAddress(mSelector: what, mScope: scope, mElement: kAudioObjectPropertyElementMain), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size) == noErr, size >= 4 else { return [] }
        var all = [UInt32](repeating: 0, count: Int(size) / 4)
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &all) == noErr else { return [] }
        return Array(all.prefix(Int(size) / 4))
    }
    private static func text(_ object: AudioObjectID, _ what: AudioObjectPropertySelector) -> String? {
        var a = AudioObjectPropertyAddress(mSelector: what, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain), size = UInt32(MemoryLayout<CFString?>.size), s: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &s) == noErr else { return nil }
        return s?.takeRetainedValue() as String?
    }
    private static func channels(_ device: AudioObjectID) -> Int {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &a, 0, nil, &size) == noErr, size >= MemoryLayout<AudioBufferList>.size else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &a, 0, nil, &size, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
    }
    private static func all() -> [(AudioObjectID, InputDevice)] {
        numbers(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).compactMap { d in
            let n = channels(d)
            guard n > 0, let id = text(d, kAudioDevicePropertyDeviceUID) else { return nil }
            return (d, InputDevice(id: id, name: text(d, kAudioObjectPropertyName) ?? "Microphone", channels: n))
        }
    }
    public func devices() -> [InputDevice] { Self.all().map(\.1) }

    // MARK: Listening

    public func start(_ choice: InputChoice, piece: @escaping @Sendable (Piece) -> Void, ended: @escaping @MainActor @Sendable () -> Void) throws {
        stop()
        let engine = AVAudioEngine()
        if let id = choice.device {
            guard let d = Self.all().first(where: { $0.1.id == id }), let unit = engine.inputNode.audioUnit else { throw Trouble(.gone, "The chosen microphone is not connected.") }
            var number = d.0
            guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &number, 4) == noErr else { throw Trouble(.gone, "The chosen microphone cannot be used.") }
        } else { guard AVCaptureDevice.default(for: .audio) != nil else { throw Trouble(.gone, "No microphone was found. Choose one in System Settings, Sound, Input.") } }
        self.engine = engine
        // The engine has stopped by itself. Bluetooth headphones do this whenever their microphone is opened, so it goes on
        // with the new format; when that fails or happens again and again, the microphone is gone.
        var again: [Date] = []
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.engine === engine else { return }
                again = again.filter { $0.timeIntervalSinceNow > -10 } + [Date()]
                let isThere = choice.device.map { id in Self.all().contains { $0.1.id == id } } ?? true
                do { if again.count > 3 || !isThere { throw Trouble(.gone, "") }; try Self.listen(engine, choice, piece) } catch { self.stop(); ended() }
            }
        }
        do { try Self.listen(engine, choice, piece) } catch { stop(); throw error }
    }
    private static func listen(_ engine: AVAudioEngine, _ choice: InputChoice, _ piece: @escaping @Sendable (Piece) -> Void) throws {
        engine.inputNode.removeTap(onBus: 0)
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate >= 1000, format.channelCount > 0 else { throw Trouble(.gone, "The microphone gives no sound.") }
        // No format of our own: when it changed in between, installTap would end the app
        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: nil, block: tap(choice, engine.inputNode.presentationLatency, piece))
        engine.prepare()
        try engine.start()
    }
    /// Runs on the sound system's own thread, so it must not belong to the main actor.
    private nonisolated static func tap(_ choice: InputChoice, _ late: Double, _ piece: @escaping @Sendable (Piece) -> Void) -> AVAudioNodeTapBlock {
        { b, when in
            guard let c = b.floatChannelData, b.frameLength > 0 else { return }
            let n = Int(b.frameLength), all = Int(b.format.channelCount), rate = Int(b.format.sampleRate.rounded())
            // A device with fewer channels than chosen: the last one it has
            let from = (0..<choice.channels).map { min(choice.first + $0, all - 1) }
            var s = [Float](repeating: 0, count: n * choice.channels)
            for (k, source) in from.enumerated() { for i in 0..<n { s[i * choice.channels + k] = c[source][i * b.stride] } }
            let clock = when.isHostTimeValid ? AVAudioTime.seconds(forHostTime: when.hostTime) : Transport.clock - Double(n) / Double(rate)
            piece(Piece(samples: s, channels: choice.channels, rate: rate, clock: clock - late))
        }
    }
    public func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }
}
