import Foundation
import AppKit
import AVFoundation
import AudioToolbox
import CoreAudio

/// Persistent microphone capture.
///
/// Capture runs on an AUHAL (`kAudioUnitSubType_HALOutput`) input unit that
/// this class owns outright — *not* on `AVAudioEngine.inputNode`. The engine
/// route was abandoned because pinning a device on the engine's input unit
/// fights the engine's own default-device aggregate: a system-default change
/// while pinned sent coreaudiod into a minutes-long 100 % CPU storm and left
/// the engine wedged inside AVFAudio (`inputFormat(forBus:)` blocked on the
/// engine's internal queue) with no audio until the process was restarted.
/// A bare AUHAL creates no aggregate device, and switching its device is a
/// cheap stop → set → start on our own queue.
///
/// The unit is started once and kept running for the process lifetime —
/// CoreAudio's open latency (~100-300 ms) would otherwise swallow the first
/// words of every dictation. Between sessions the input callback is a cheap
/// no-op.
///
/// Threading model:
///  - `engineQueue` owns every touch of the audio unit (stop, device
///    selection, start). Nothing unit-related ever runs on the main thread,
///    so a CoreAudio stall degrades to "mic unavailable" instead of a frozen
///    UI.
///  - `queue` guards the small state shared with the input callback and the
///    watchdog (`sessionActive`, `lastBufferAt`, `systemAsleep`, …).
///
/// Restarts are coalesced and delayed (`deviceSettleDelay`) because a dock
/// (re)connect fires a burst of HAL device arrivals. The watchdog uses a
/// clock that does not advance while the machine sleeps, so an overnight
/// sleep is not a "stall", and it stays quiet during dark wakes (display
/// asleep) and while a restart is already in progress.
final class AudioCapture {
    /// Called on an internal queue with (24 kHz mono Int16 PCM, smoothed 0..1 mic level).
    var onAudio: ((Data, Double) -> Void)?

    /// Shared-state queue (input callback hand-off, watchdog, session flags).
    private let queue = DispatchQueue(label: "com.timurvalishev.mactyper.audio")
    /// Unit-surgery queue: the only place the audio unit is created/stopped/started.
    private let engineQueue = DispatchQueue(label: "com.timurvalishev.mactyper.audio.engine")
    /// Wire format for the transcription API: OpenAI Realtime transcription
    /// accepts only 24 kHz mono 16-bit LE PCM.
    static let wireSampleRate = 24000.0
    static let wireBytesPerSecond = 48000.0
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: AudioCapture.wireSampleRate,
                                          channels: 1, interleaved: true)!

    /// What the HAL input callback needs, frozen for the lifetime of one unit.
    final class RenderContext {
        let unit: AudioUnit
        let format: AVAudioFormat
        unowned let owner: AudioCapture
        init(unit: AudioUnit, format: AVAudioFormat, owner: AudioCapture) {
            self.unit = unit; self.format = format; self.owner = owner
        }
    }

    // engineQueue only.
    private var unit: AudioUnit?
    private var renderContext: RenderContext?
    private var deviceObservation: AudioDevices.Observation?
    private var restartWork: DispatchWorkItem?

    // Guarded by `queue`.
    private var converter: AVAudioConverter?
    private var levelStats = InputLevelStats()
    private var unitRunning = false
    private var sessionActive = false
    private var lastBufferAt = AudioCapture.uptime()
    private var restartPending = false
    private var systemAsleep = false
    private var restartStartedAt: TimeInterval? = nil  // non-nil while restart() is mid-flight
    private var lastRestartFinishedAt: TimeInterval = 0
    private var stuckReported = false
    private var renderErrorReported = false
    private var callbacksSinceTick = 0
    private var framesSinceTick = 0
    private var lastTickAt = AudioCapture.uptime()
    private var watchdog: DispatchSourceTimer?

    /// How long to let the HAL settle after the last device event before
    /// touching the unit. A dock reconnect spreads its arrivals over ~3 s.
    private let deviceSettleDelay: TimeInterval = 3.0
    /// A user picking a mic in Settings should hear the effect immediately.
    private let userSelectionDelay: TimeInterval = 0.2
    /// Minimum spacing between watchdog-initiated restarts.
    private let restartBackoff: TimeInterval = 10.0
    /// A restart still in flight after this long is considered wedged.
    private let stuckThreshold: TimeInterval = 15.0
    private let stallThreshold: TimeInterval = 55.0
    /// Requested HAL I/O buffer (clamped to the device's range). Every I/O
    /// cycle costs coreaudiod CPU for as long as the mic is open, and
    /// dictation is chunked at ~100 ms anyway, so ~85 ms at 48 kHz is plenty.
    private let preferredIOBufferFrames: UInt32 = 4096

    /// Seconds of *awake* time since boot — does not advance during sleep.
    static func uptime() -> TimeInterval {
        Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
    }

    func start() {
        // Device list changes (plug/unplug — the pinned mic may have come
        // back) and system-default changes (we follow it when nothing is
        // pinned). `restart(force: false)` turns the irrelevant ones into
        // no-ops once the HAL has settled.
        AudioDevices.addDevicesChangedListener { [weak self] in
            guard let self else { return }
            Log.audio.info("input device list / system default changed — re-resolving capture device after settle")
            self.requestRestart(after: self.deviceSettleDelay, force: false)
        }
        let wsnc = NSWorkspace.shared.notificationCenter
        wsnc.addObserver(self, selector: #selector(systemWillSleep),
                         name: NSWorkspace.willSleepNotification, object: nil)
        wsnc.addObserver(self, selector: #selector(systemDidWake),
                         name: NSWorkspace.didWakeNotification, object: nil)

        engineQueue.async { [weak self] in self?.startEngine() }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 60, repeating: 60, leeway: .seconds(5))
        timer.setEventHandler { [weak self] in self?.watchdogTick() }
        timer.resume()
        watchdog = timer
    }

    // MARK: - Unit surgery (engineQueue only)

    private struct HALError: Error {
        let step: String
        let status: OSStatus
    }

    private func check(_ status: OSStatus, _ step: String) throws {
        if status != noErr { throw HALError(step: step, status: status) }
    }

    /// The device capture should be on right now: the pinned mic if it is
    /// connected, otherwise the system default input.
    private func resolveTargetDevice() -> AudioDeviceID? {
        let uid = AppSettings.shared.microphoneUID
        if !uid.isEmpty {
            if let pinned = AudioDevices.deviceID(forUID: uid) { return pinned }
            Log.audio.warning("selected mic \(uid, privacy: .public) not connected — falling back to system default")
        }
        return AudioDevices.defaultInputDeviceID()
    }

    private func currentDevice(of unit: AudioUnit) -> AudioDeviceID? {
        var current = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let err = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                       kAudioUnitScope_Global, 0, &current, &size)
        return err == noErr && current != kAudioObjectUnknown ? current : nil
    }

    /// Build an input-only AUHAL on `device`. The client format keeps the
    /// device's sample rate and channel count (AUHAL does no rate conversion
    /// on input); `convertToWireFormat` takes it to 24 kHz mono from there.
    private func makeInputUnit(device: AudioDeviceID) throws -> (AudioUnit, AVAudioFormat) {
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                             componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple,
                                             componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else {
            throw HALError(step: "find AUHAL", status: -1)
        }
        var instance: AudioUnit?
        try check(AudioComponentInstanceNew(component, &instance), "instantiate AUHAL")
        guard let unit = instance else { throw HALError(step: "instantiate AUHAL", status: -1) }
        do {
            var enable: UInt32 = 1, disable: UInt32 = 0
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                           &enable, UInt32(MemoryLayout<UInt32>.size)), "enable input")
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                                           &disable, UInt32(MemoryLayout<UInt32>.size)), "disable output")
            var deviceID = device
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                           &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size)), "set device")
            var ioBuffer = AudioDevices.clampBufferFrameSize(preferredIOBufferFrames, for: device)
            try check(AudioUnitSetProperty(unit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0,
                                           &ioBuffer, UInt32(MemoryLayout<UInt32>.size)), "set io buffer size")
            var hardware = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1,
                                           &hardware, &size), "read hardware format")
            guard hardware.mSampleRate > 0, hardware.mChannelsPerFrame > 0,
                  let client = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hardware.mSampleRate,
                                             channels: hardware.mChannelsPerFrame, interleaved: false) else {
                throw HALError(step: "usable hardware format", status: -1)
            }
            var clientASBD = client.streamDescription.pointee
            try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                           &clientASBD, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)),
                      "set client format")
            return (unit, client)
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
    }

    private func startEngine() {
        dispatchPrecondition(condition: .onQueue(engineQueue))
        stopEngine()
        guard let device = resolveTargetDevice() else {
            Log.audio.error("no input device available — will retry on device change / watchdog")
            return
        }
        let newUnit: AudioUnit
        let format: AVAudioFormat
        do {
            (newUnit, format) = try makeInputUnit(device: device)
        } catch let error as HALError {
            Log.audio.error("cannot open capture device \(device): \(error.step, privacy: .public) failed (err \(error.status))")
            return
        } catch {
            return
        }

        let context = RenderContext(unit: newUnit, format: format, owner: self)
        var callback = AURenderCallbackStruct(inputProc: audioInputCallback,
                                              inputProcRefCon: Unmanaged.passUnretained(context).toOpaque())
        do {
            try check(AudioUnitSetProperty(newUnit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                           &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)),
                      "install input callback")
            try check(AudioUnitInitialize(newUnit), "initialize")
            try check(AudioOutputUnitStart(newUnit), "start")
        } catch let error as HALError {
            Log.audio.error("capture unit \(error.step, privacy: .public) failed (err \(error.status))")
            AudioUnitUninitialize(newUnit)
            AudioComponentInstanceDispose(newUnit)
            return
        } catch {
            return
        }

        let newConverter = AVAudioConverter(from: format, to: outFormat)
        if let newConverter {
            // Speech recognition only ever sees these 24 kHz samples — spend
            // the (negligible) CPU on the cleanest decimation available.
            newConverter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            newConverter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
        } else {
            Log.audio.error("cannot build converter from \(format) to \(self.outFormat) — audio will be dropped")
        }
        unit = newUnit
        renderContext = context
        queue.sync {
            converter = newConverter
            unitRunning = true
            renderErrorReported = false
            lastBufferAt = Self.uptime()   // give the new unit a full window
        }
        // The device itself can change under us (sample-rate switch in
        // Audio MIDI Setup, unplug): rebuild, don't limp along.
        deviceObservation = AudioDevices.observe(
            device,
            selectors: [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyDeviceIsAlive],
            inputSelectors: [kAudioDevicePropertyStreamConfiguration],
            on: engineQueue
        ) { [weak self] in
            guard let self else { return }
            Log.audio.info("capture device configuration changed — rebuilding after settle")
            self.requestRestart(after: self.deviceSettleDelay, force: true)
        }
        var ioBuffer: UInt32 = 0
        var ioBufferSize = UInt32(MemoryLayout<UInt32>.size)
        AudioUnitGetProperty(newUnit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &ioBuffer, &ioBufferSize)
        Log.audio.info("capture started (in: \(format.sampleRate) Hz \(format.channelCount) ch, io buffer \(ioBuffer) frames, device \(device) '\(AudioDevices.name(for: device) ?? "?", privacy: .public)', selected '\(AppSettings.shared.microphoneUID, privacy: .public)')")
    }

    private func stopEngine() {
        dispatchPrecondition(condition: .onQueue(engineQueue))
        deviceObservation?.cancel()
        deviceObservation = nil
        guard let running = unit else { return }
        unit = nil
        queue.sync { unitRunning = false }
        AudioOutputUnitStop(running)
        AudioUnitUninitialize(running)
        AudioComponentInstanceDispose(running)   // no callbacks after this
        renderContext = nil
    }

    /// True when the unit is not on the device it should be on (pinned mic
    /// reconnected, or the system default moved while we follow it).
    private func deviceDrifted() -> Bool {
        dispatchPrecondition(condition: .onQueue(engineQueue))
        guard let unit, let current = currentDevice(of: unit) else { return false }
        return current != resolveTargetDevice()
    }

    /// Coalesce restart requests and let CoreAudio settle first (see the
    /// class comment). Only ever called on `engineQueue`.
    private func scheduleRestart(after delay: TimeInterval, force: Bool) {
        dispatchPrecondition(condition: .onQueue(engineQueue))
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.restart(force: force) }
        restartWork = work
        engineQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Tear down and rebuild the capture unit. With `force == false` a
    /// healthy unit already on the right device is left alone.
    private func restart(ignoringSession: Bool = false, force: Bool = true) {
        dispatchPrecondition(condition: .onQueue(engineQueue))
        restartWork?.cancel()
        restartWork = nil
        if !force, unit != nil, !deviceDrifted() {
            Log.audio.info("capture device unchanged — no restart needed")
            return
        }
        let deferReason: String? = queue.sync {
            if systemAsleep { return "system asleep" }
            if sessionActive && !ignoringSession { restartPending = true; return "session active" }
            restartStartedAt = Self.uptime()
            return nil
        }
        if let deferReason {
            Log.audio.info("capture restart deferred (\(deferReason, privacy: .public))")
            return
        }
        startEngine()
        queue.sync {
            restartStartedAt = nil
            lastRestartFinishedAt = Self.uptime()
            stuckReported = false
        }
    }

    // MARK: - Triggers

    /// Called when the mic selection changes in Settings.
    func preferredDeviceChanged() {
        requestRestart(after: userSelectionDelay, force: false)
    }

    @objc private func systemWillSleep(_ note: Notification) {
        Log.audio.info("system going to sleep — suspending capture restarts")
        queue.async { [weak self] in self?.systemAsleep = true }
        engineQueue.async { [weak self] in
            self?.restartWork?.cancel()
            self?.restartWork = nil
        }
    }

    @objc private func systemDidWake(_ note: Notification) {
        Log.audio.info("system woke — health-checking capture after HAL settles")
        queue.async { [weak self] in
            guard let self else { return }
            self.systemAsleep = false
            self.lastBufferAt = Self.uptime()   // sleep is not a stall
        }
        engineQueue.async { [weak self] in
            guard let self else { return }
            self.scheduleRestart(after: max(5.0, self.deviceSettleDelay), force: true)
        }
    }

    private func requestRestart(after delay: TimeInterval, force: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.sessionActive {
                // Never yank the stream out from under an in-flight
                // dictation; retry when the session ends or on watchdog.
                Log.audio.warning("restart requested mid-session — deferring")
                self.restartPending = true
                return
            }
            self.engineQueue.async { self.scheduleRestart(after: delay, force: force) }
        }
    }

    // MARK: - Watchdog (runs on `queue`)

    private func watchdogTick() {
        dispatchPrecondition(condition: .onQueue(queue))
        let now = Self.uptime()
        let elapsed = max(now - lastTickAt, 1)
        Log.audio.debug("capture rate: \(Double(self.callbacksSinceTick) / elapsed, format: .fixed(precision: 1)) callbacks/s, \(Double(self.framesSinceTick) / elapsed, format: .fixed(precision: 0)) frames/s")
        callbacksSinceTick = 0
        framesSinceTick = 0
        lastTickAt = now
        guard !sessionActive, !systemAsleep else { return }

        if let startedAt = restartStartedAt {
            // A restart is mid-flight on engineQueue. If it has been there
            // for ages, CoreAudio has wedged us — say so once, and don't
            // pile more work behind it.
            if now - startedAt > stuckThreshold, !stuckReported {
                stuckReported = true
                Log.audio.error("capture restart has been in flight for \(Int(now - startedAt)) s — CoreAudio appears wedged; mic unavailable until it returns")
            }
            return
        }
        // Dark wake / display asleep: nobody is dictating and the HAL may be
        // half-initialised. Leave the unit alone.
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return }
        if now - lastRestartFinishedAt < restartBackoff { return }

        let stalled = now - lastBufferAt > stallThreshold
        let running = unitRunning
        if restartPending || !running || stalled {
            Log.audio.warning("watchdog: capture unhealthy (running=\(running) stalled=\(stalled) pending=\(self.restartPending)) — restarting")
            restartPending = false
            engineQueue.async { [weak self] in self?.restart() }
            return
        }
        // Healthy, but are we still on the right device?
        engineQueue.async { [weak self] in
            guard let self, self.deviceDrifted() else { return }
            Log.audio.warning("watchdog: capture unit drifted off the selected mic — re-pinning")
            self.restart()
        }
    }

    // MARK: - Session gating

    func beginSession() {
        // Health-check like the Python session-start path: if capture died
        // since the last session, restart it now — on the engine queue,
        // never on the caller's (main) thread — and only then raise the
        // session flag so the restart cannot defer itself.
        engineQueue.async { [weak self] in
            guard let self else { return }
            if self.unit == nil {
                Log.audio.warning("session start: capture not running — restarting")
                self.restart(ignoringSession: true)
            }
            if let unit = self.unit, let device = self.currentDevice(of: unit) {
                self.maximizeInputVolume(device)
            }
            self.queue.async {
                self.sessionActive = true
                self.micLevelSmoothed = 0
                self.levelStats = InputLevelStats()
            }
        }
    }

    /// Every dictation starts at full input gain, whatever lowered it since.
    private func maximizeInputVolume(_ device: AudioDeviceID) {
        dispatchPrecondition(condition: .onQueue(engineQueue))
        let changed = AudioDevices.maximizeInputVolume(device)
        guard !changed.isEmpty else { return }
        let before = changed.sorted { $0.key < $1.key }
            .map { "el\($0.key) \(Int(($0.value * 100).rounded()))%" }
            .joined(separator: ", ")
        Log.audio.notice("input volume of '\(AudioDevices.name(for: device) ?? "?", privacy: .public)' raised to 100% (was \(before, privacy: .public))")
    }

    func endSession() {
        queue.async { [weak self] in
            guard let self else { return }
            if self.sessionActive { self.logSessionLevels() }
            self.sessionActive = false
            if self.restartPending {
                self.restartPending = false
                self.engineQueue.async { self.scheduleRestart(after: self.deviceSettleDelay, force: true) }
            }
        }
    }

    /// One line per dictation: what the model actually received. Logged at
    /// notice level so it persists for `log show`.
    private func logSessionLevels() {
        guard levelStats.chunks > 0 else { return }
        Log.audio.notice("levels: \(self.levelStats.summary, privacy: .public)")
    }

    // MARK: - Buffer path

    // Smoothed mic level: fast attack / slow release, noise floor subtracted,
    // sqrt for a perceptual response (port of `_emit_mic_level`).
    private var micLevelSmoothed: Double = 0
    private let levelFloor = 0.004
    private let levelAttack = 0.6
    private let levelRelease = 0.3
    private let levelRef = 0.12

    /// Convert one input buffer to 24 kHz mono Int16 PCM. Static and pure
    /// (converter carries the resampler state between calls) so it's unit-
    /// testable without a live microphone.
    static func convertToWireFormat(_ buffer: AVAudioPCMBuffer,
                                    using converter: AVAudioConverter,
                                    outFormat: AVAudioFormat) -> Data? {
        let ratio = outFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, outStatus in
            if fed {
                outStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return buffer
        }
        if let error {
            Log.audio.error("convert failed: \(error.localizedDescription)")
            return nil
        }
        guard out.frameLength > 0, let int16 = out.int16ChannelData?[0] else { return nil }
        return Data(bytes: int16, count: Int(out.frameLength) * MemoryLayout<Int16>.size)
    }

    /// Called from the HAL I/O thread with a freshly rendered buffer.
    fileprivate func handleBuffer(_ buffer: AVAudioPCMBuffer) {
        queue.async { [weak self] in
            guard let self else { return }
            self.lastBufferAt = Self.uptime()
            self.callbacksSinceTick += 1
            self.framesSinceTick += Int(buffer.frameLength)
            guard self.sessionActive, let converter = self.converter else { return }

            // RMS on the raw float buffer for the level meter.
            var rms = 0.0
            if let ch = buffer.floatChannelData?[0] {
                let n = Int(buffer.frameLength)
                if n > 0 {
                    var sum: Double = 0
                    for i in 0..<n { let v = Double(ch[i]); sum += v * v }
                    rms = (sum / Double(n)).squareRoot()
                }
            }
            let eff = max(0, rms - self.levelFloor)
            let target = self.levelRef > 0 ? min(1.0, (eff / self.levelRef).squareRoot()) : 0
            let coeff = target > self.micLevelSmoothed ? self.levelAttack : self.levelRelease
            self.micLevelSmoothed += coeff * (target - self.micLevelSmoothed)

            // Convert to 24 kHz mono Int16 — the transcription wire format.
            guard let data = Self.convertToWireFormat(buffer, using: converter, outFormat: self.outFormat),
                  !data.isEmpty else {
                Log.audio.error("conversion produced no data (in: \(buffer.format.sampleRate) Hz, \(buffer.frameLength) frames)")
                return
            }
            self.levelStats.add(data)
            self.onAudio?(data, self.micLevelSmoothed)
        }
    }

    /// Called from the HAL I/O thread when `AudioUnitRender` fails.
    fileprivate func renderFailed(_ status: OSStatus) {
        queue.async { [weak self] in
            guard let self, !self.renderErrorReported else { return }
            self.renderErrorReported = true
            Log.audio.error("AudioUnitRender failed (err \(status)) — watchdog will rebuild capture if it keeps stalling")
        }
    }
}

/// AUHAL input callback: pull the rendered frames into a fresh buffer and
/// hand them to the owner. Runs on CoreAudio's I/O thread.
private func audioInputCallback(_ refCon: UnsafeMutableRawPointer,
                                _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                                _ timestamp: UnsafePointer<AudioTimeStamp>,
                                _ bus: UInt32,
                                _ frames: UInt32,
                                _ data: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    let context = Unmanaged<AudioCapture.RenderContext>.fromOpaque(refCon).takeUnretainedValue()
    guard let buffer = AVAudioPCMBuffer(pcmFormat: context.format, frameCapacity: frames) else { return noErr }
    buffer.frameLength = frames   // sizes the buffer list before rendering into it
    let status = AudioUnitRender(context.unit, flags, timestamp, bus, frames, buffer.mutableAudioBufferList)
    guard status == noErr else {
        context.owner.renderFailed(status)
        return status
    }
    context.owner.handleBuffer(buffer)
    return noErr
}
