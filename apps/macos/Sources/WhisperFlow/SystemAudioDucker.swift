import AudioToolbox
import CoreAudio
import Foundation

public protocol SystemAudioBackend: Sendable {
    func defaultOutputDeviceID() -> AudioDeviceID?
    func getVolume(deviceID: AudioDeviceID) -> Float32?
    func setVolume(deviceID: AudioDeviceID, volume: Float32) -> Bool
    func getMuted(deviceID: AudioDeviceID) -> Bool?
    func setMuted(deviceID: AudioDeviceID, muted: Bool) -> Bool
}

public struct CoreAudioSystemBackend: SystemAudioBackend {
    public init() {}

    public func defaultOutputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else {
            return nil
        }
        return deviceID
    }

    public func getVolume(deviceID: AudioDeviceID) -> Float32? {
        var volume: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else {
            return nil
        }
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &volume)
        return status == noErr ? volume : nil
    }

    public func setVolume(deviceID: AudioDeviceID, volume: Float32) -> Bool {
        var clamped = min(max(volume, 0.0), 1.0)
        let size = UInt32(MemoryLayout<Float32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        guard AudioObjectHasProperty(deviceID, &address),
              AudioObjectIsPropertySettable(deviceID, &address, &settable) == noErr,
              settable.boolValue
        else {
            return false
        }
        return AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &clamped) == noErr
    }

    public func getMuted(deviceID: AudioDeviceID) -> Bool? {
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else {
            return nil
        }
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &muted)
        return status == noErr ? (muted != 0) : nil
    }

    public func setMuted(deviceID: AudioDeviceID, muted: Bool) -> Bool {
        var value: UInt32 = muted ? 1 : 0
        let size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        guard AudioObjectHasProperty(deviceID, &address),
              AudioObjectIsPropertySettable(deviceID, &address, &settable) == noErr,
              settable.boolValue
        else {
            return false
        }
        return AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &value) == noErr
    }
}

public final class SystemAudioDucker: @unchecked Sendable {
    private enum SavedState {
        case volume(deviceID: AudioDeviceID, originalVolume: Float32)
        case muted(deviceID: AudioDeviceID)
    }

    private let backend: SystemAudioBackend
    private let fadeSteps: Int
    private let fadeStepDelayMicros: useconds_t
    private let workQueue = DispatchQueue(label: "com.whisperflow.system-audio-ducker", qos: .userInteractive)
    private let lock = NSLock()

    private var generation: UInt64 = 0
    private var savedState: SavedState?

    public init(
        backend: SystemAudioBackend = CoreAudioSystemBackend(),
        fadeSteps: Int = 6,
        fadeStepDelayMs: UInt32 = 10
    ) {
        self.backend = backend
        self.fadeSteps = max(1, fadeSteps)
        self.fadeStepDelayMicros = fadeStepDelayMs * 1000
    }

    deinit {
        restoreImmediately()
    }

    public func beginDucking(
        mode: AudioDuckingMode,
        duckingLevel: Double,
        delayMs: UInt32 = 0
    ) {
        guard mode != .off else { return }

        lock.lock()
        guard savedState == nil else {
            lock.unlock()
            return
        }
        generation &+= 1
        let myGen = generation
        lock.unlock()

        let targetCap = Float32(min(max(duckingLevel, 0.0), 0.5))
        let backend = self.backend
        let steps = self.fadeSteps
        let stepDelay = self.fadeStepDelayMicros

        workQueue.async { [weak self] in
            guard let self else { return }
            if delayMs > 0 {
                usleep(delayMs * 1000)
            }
            guard self.isCurrentGeneration(myGen) else { return }
            guard let deviceID = backend.defaultOutputDeviceID() else { return }

            // If user already muted the device, do not touch anything.
            if backend.getMuted(deviceID: deviceID) == true {
                return
            }

            switch mode {
            case .off:
                return

            case .duck:
                if let original = backend.getVolume(deviceID: deviceID) {
                    let target = min(original, targetCap)
                    guard target < original else { return }
                    self.storeSavedState(.volume(deviceID: deviceID, originalVolume: original), expectedGen: myGen)
                    self.rampVolume(
                        deviceID: deviceID,
                        from: original,
                        to: target,
                        steps: steps,
                        stepDelayMicros: stepDelay,
                        expectedGen: myGen
                    )
                } else if backend.setMuted(deviceID: deviceID, muted: true) {
                    self.storeSavedState(.muted(deviceID: deviceID), expectedGen: myGen)
                }

            case .mute:
                if let original = backend.getVolume(deviceID: deviceID), original > 0.001 {
                    self.storeSavedState(.volume(deviceID: deviceID, originalVolume: original), expectedGen: myGen)
                    self.rampVolume(
                        deviceID: deviceID,
                        from: original,
                        to: 0.0,
                        steps: steps,
                        stepDelayMicros: stepDelay,
                        expectedGen: myGen
                    )
                } else if backend.setMuted(deviceID: deviceID, muted: true) {
                    self.storeSavedState(.muted(deviceID: deviceID), expectedGen: myGen)
                }
            }
        }
    }

    public func endDucking() {
        lock.lock()
        generation &+= 1
        let myGen = generation
        let state = savedState
        savedState = nil
        lock.unlock()

        guard let state else { return }

        let backend = self.backend
        let steps = self.fadeSteps
        let stepDelay = self.fadeStepDelayMicros

        workQueue.async { [weak self] in
            guard let self else { return }
            switch state {
            case .volume(let deviceID, let originalVolume):
                let current = backend.getVolume(deviceID: deviceID) ?? 0.0
                self.rampVolume(
                    deviceID: deviceID,
                    from: current,
                    to: originalVolume,
                    steps: steps,
                    stepDelayMicros: stepDelay,
                    expectedGen: myGen
                )
            case .muted(let deviceID):
                _ = backend.setMuted(deviceID: deviceID, muted: false)
            }
        }
    }

    public func restoreImmediately() {
        lock.lock()
        generation &+= 1
        let state = savedState
        savedState = nil
        lock.unlock()

        guard let state else { return }
        switch state {
        case .volume(let deviceID, let originalVolume):
            _ = backend.setVolume(deviceID: deviceID, volume: originalVolume)
        case .muted(let deviceID):
            _ = backend.setMuted(deviceID: deviceID, muted: false)
        }
    }

    private func isCurrentGeneration(_ expected: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == expected
    }

    private func storeSavedState(_ state: SavedState, expectedGen: UInt64) {
        lock.lock()
        if generation == expectedGen {
            savedState = state
        }
        lock.unlock()
    }

    private func rampVolume(
        deviceID: AudioDeviceID,
        from start: Float32,
        to end: Float32,
        steps: Int,
        stepDelayMicros: useconds_t,
        expectedGen: UInt64
    ) {
        for step in 1...steps {
            guard isCurrentGeneration(expectedGen) else { return }
            let progress = Float32(step) / Float32(steps)
            let value = start + (end - start) * progress
            _ = backend.setVolume(deviceID: deviceID, volume: value)
            if step < steps && stepDelayMicros > 0 {
                usleep(stepDelayMicros)
            }
        }
    }
}
