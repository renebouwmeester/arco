// Reading the Arco device's input: the loopback of what the Music app plays to its output, sample for sample. Delivered
// as 24-bit little-endian stereo (the format of the stream to Roon).
//
// A Core Audio IOProc on the device itself, not AVAudioEngine: the engine stops (silently) whenever the device's
// configuration changes — which happens the moment an app starts playing to Arco — and restarting it caused the next
// change (6 Oct 2026: a restart every 0.2 s, no buffer ever). An IOProc keeps running through such changes, and later
// through a change of sample rate per track. The IOProc only copies; the conversion and the writing happen on a queue
// of their own, so the device's cycle — the Music app's playback — never waits for Arco.
//
// The scale is 2^23: Core Audio turns a 24-bit sample into a float by dividing by exactly 2^23, so multiplying by 2^23
// gives the original integer back. (×8 388 607 would move the loudest samples by one step.)
import CoreAudio
import Foundation

final class Capture: @unchecked Sendable {
    /// Called on the capture queue with 24-bit stereo PCM, its frame count, and the first frame that is not silent (nil
    /// for a silent buffer) — where the music resumes after a pause.
    var onAudio: ((Data, Int, Int?) -> Void)?
    /// The device's sample rate; the bridge sets it again when the device changes rate.
    var rate: Double = 0
    /// The input is lost for good: the watchdog could not start it again for ten seconds (on the main queue).
    var onLost: ((String) -> Void)?
    /// Capture is meant to run (start … stop) — the watchdog keys on this, not on procID, which a failed restart leaves nil.
    private var wanted = false
    private var failedRestarts = 0

    private var device: AudioDeviceID = 0
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "arco.capture", qos: .userInteractive)
    private let lock = NSLock()
    private var lastCallback = Date()
    private var watchdog: Timer?
    private var buffers = 0
    private var soundSeen = false

    /// At rest (AR14, 26 Nov 2026): no IOProc on the input while nothing plays — macOS counts reading the Arco input as
    /// recording and shows the orange microphone dot for as long as it runs. The first output IO on the Arco device (the
    /// Music app or Spotify starting to play into it) wakes the capture again, before the player's own notification.
    private(set) var resting = false
    /// The device woke the capture, not a player (on the main queue): any app's sound does that — a browser, a chime. The
    /// bridge counts the thirty seconds again, or the dot would stay on until the Music app next said something.
    var onDeviceWoke: (() -> Void)?
    private var runningListener: AudioObjectPropertyListenerBlock?
    private var wokeAt: Date?
    private var wakeMark = 0   // the input count at waking (on the capture queue)

    /// Starts reading the device's input. Returns nil, or what went wrong.
    func start(device: AudioDeviceID) -> String? {
        stop()
        self.device = device
        buffers = 0; soundSeen = false
        rate = AudioDevices.sampleRate(of: device) ?? 44_100
        if let error = startProc() { return error }
        wanted = true; failedRestarts = 0
        // 1.0, 15 Nov 2026 (the code review): one failed restart (coreaudiod restarting, a stale device id, a rate change in
        // progress) left procID nil, and `procID != nil` stopped the watchdog for good — silence in Roon, the menu at playing.
        // Now it keeps trying while capture is wanted, finds the Arco device again by its UID, and after ten failed seconds
        // tells the bridge, which says so.
        watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, self.wanted, !self.resting else { return }
            self.lock.lock(); let quiet = Date().timeIntervalSince(self.lastCallback); self.lock.unlock()
            guard quiet > 1.5 || self.procID == nil else { self.failedRestarts = 0; return }
            Log.note("capture: no input for \(String(format: "%.1f", quiet)) s — starting again")
            self.stopProc()
            if let fresh = AudioDevices.arco { self.device = fresh }
            if let error = self.startProc() {
                self.failedRestarts += 1
                Log.note("capture: could not start again (\(self.failedRestarts)): \(error)")
                if self.failedRestarts == 10 { self.onLost?("Arco can't read its own input any more (\(error)) — turn Arco off and on") }
            } else { self.failedRestarts = 0 }
        }
        return nil
    }

    func stop() {
        wanted = false
        watchdog?.invalidate(); watchdog = nil
        unlisten()
        resting = false
        stopProc()
    }

    /// Nothing plays: let go of the input (the microphone dot goes out) and wait for the device to run again.
    func rest() {
        guard wanted, !resting else { return }
        resting = true
        stopProc()
        listen()
        Log.note("capture: at rest — nothing plays, the Arco input is let go")
    }

    /// Something plays (or is about to): read the input again. `why` is for the log.
    func wake(_ why: String) {
        guard wanted, resting else { return }
        resting = false
        unlisten()
        wokeAt = Date()
        queue.async { [weak self] in guard let self else { return }; self.wakeMark = self.buffers }
        if let error = startProc() { Log.note("capture: could not wake (\(error)) — the watchdog tries again") }
        else { Log.note("capture: awake — \(why)") }
    }

    private var runningAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                                                            mScope: kAudioObjectPropertyScopeGlobal,
                                                            mElement: kAudioObjectPropertyElementMain)

    private func listen() {
        guard runningListener == nil else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.resting else { return }
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            var address = self.runningAddress
            AudioObjectGetPropertyData(self.device, &address, 0, nil, &size, &running)
            if running != 0 { self.wake("the Arco device runs (a player starts)"); self.onDeviceWoke?() }
        }
        if AudioObjectAddPropertyListenerBlock(device, &runningAddress, .main, block) == noErr { runningListener = block }
    }

    private func unlisten() {
        guard let block = runningListener else { return }
        AudioObjectRemovePropertyListenerBlock(device, &runningAddress, .main, block)
        runningListener = nil
    }

    var isRunning: Bool { procID != nil }

    private func startProc() -> String? {
        var id: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&id, device, nil) { [weak self] _, input, _, _, _ in
            self?.copy(input)
        }
        guard status == noErr, let id else { return "could not read the Arco input (\(status))" }
        guard AudioDeviceStart(device, id) == noErr else {
            AudioDeviceDestroyIOProcID(device, id)
            return "could not start reading the Arco input"
        }
        procID = id
        lock.lock(); lastCallback = Date(); lock.unlock()
        return nil
    }

    private func stopProc() {
        guard let id = procID else { return }
        AudioDeviceStop(device, id)
        AudioDeviceDestroyIOProcID(device, id)
        procID = nil
    }

    /// On Core Audio's IO thread: copy the input (float32, interleaved stereo — the Arco format) and hand it over.
    private func copy(_ input: UnsafePointer<AudioBufferList>) {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let buffer = list.first, let data = buffer.mData, buffer.mDataByteSize > 0 else { return }
        let samples = Data(bytes: data, count: Int(buffer.mDataByteSize))
        let channels = max(1, Int(buffer.mNumberChannels))
        lock.lock(); lastCallback = Date(); lock.unlock()
        queue.async { [weak self] in self?.convert(samples, channels: channels) }
    }

    private func convert(_ samples: Data, channels: Int) {
        guard let onAudio else { return }
        let frames = samples.count / (4 * channels)
        guard frames > 0 else { return }
        buffers += 1
        if buffers == 1 { Log.note("capture: first input, \(frames) frames at \(Int(rate)) Hz") }
        var firstSound: Int? = nil
        var pcm = Data(count: frames * 6)
        samples.withUnsafeBytes { raw in
            let f = raw.bindMemory(to: Float32.self)
            pcm.withUnsafeMutableBytes { out in
                guard let p = out.bindMemory(to: UInt8.self).baseAddress else { return }
                var i = 0
                for frame in 0..<frames {
                    for c in 0..<2 {
                        let sample = f[frame * channels + min(c, channels - 1)]
                        let v = Int32(max(-8_388_608, min(8_388_607, (Double(sample) * 8_388_608).rounded())))
                        if v != 0, firstSound == nil { firstSound = frame }
                        p[i] = UInt8(truncatingIfNeeded: v); p[i + 1] = UInt8(truncatingIfNeeded: v >> 8); p[i + 2] = UInt8(truncatingIfNeeded: v >> 16)
                        i += 3
                    }
                }
            }
        }
        if firstSound != nil, !soundSeen { soundSeen = true; Log.note("capture: first sound after \(buffers) inputs") }
        if let woke = wokeAt, let at = firstSound {
            wokeAt = nil
            // Sound in the very first frame of the first input after waking: the start was already under way — some of it is lost.
            let cut = at == 0 && buffers == wakeMark + 1
            Log.note("capture: after waking, first sound \(String(format: "%.0f", Date().timeIntervalSince(woke) * 1000)) ms later, input \(buffers - wakeMark) frame \(at)\(cut ? " (sound from the first frame: the very start may be cut)" : " (silence before it: nothing lost)")")
        }
        if buffers == 2000, !soundSeen { Log.note("capture: 2000 inputs and only silence — is anything playing to Arco?") }
        onAudio(pcm, frames, firstSound)
    }
}
