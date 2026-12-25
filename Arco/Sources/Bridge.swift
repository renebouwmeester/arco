// The bridge: the Music app → the Arco output → its loopback → a slice per track → Roon's audio input on the chosen zone.
//
// On: the system output becomes Arco (the previous one is remembered, also across a crash), the loopback is read, and as
// soon as Music plays a session begins on the zone. The current track becomes the first slice, in Roon's play slot.
//
// Runs (see SliceStore): tracks at the same rate run on in one stream, gapless; each track's title, artist, album and
// cover go to Roon (update_track_info) when Roon's own position reaches it. Roon plays a few seconds behind:
// - A natural transition (the current track within two seconds of its end): the run simply goes on; a mark.
// - A skip (next, previous, another track or album, or more than two seconds left): a new run, into the play slot at once.
// - A change of rate (the Music app sets the device to each track's own rate, with Lossless on): the run is frozen where
//   the rate changed, and the new run goes into the play slot just as Roon reaches that point — nothing of the old run
//   is lost, and the seam falls where Music itself paused to change the clock.
//
// Pause and resume work both ways: Music paused → the slices wait for sound at once, and Roon pauses when it lasts 0.6 s;
// Roon's pause or play button → Music. Events that Arco caused itself are ignored for a few seconds. Roon's next and
// previous go to Music.
//
// Off, quit, or the zone taken over in Roon: the session ends and the previous output comes back.
import AppKit
import ArcoRoon
import AVFoundation
import CoreAudio
import Foundation

@MainActor
final class Bridge: ObservableObject {
    enum Phase: Equatable {
        case off
        /// Between the click and "ready": pausing the source, switching the output, starting the capture (1–2 s). The
        /// switch shows on at once — before, it stayed off that long and invited a second click (22:52, three tries).
        case switchingOn
        case waitingForMusic
        case starting
        case playing
        case paused
        case failed(String)
    }

    @Published private(set) var phase: Phase = .off
    private var attempt = 0
    @Published private(set) var zoneName: String?
    /// The rate of the Arco device while sending: what Music set for this track (with Lossless on), 44.1 kHz for Spotify.
    @Published private(set) var rate: Double?
    /// The Music app's volume while Arco sends it (0.4.0): below 100 the music isn't bit-perfect — the menu says so.
    @Published private(set) var musicVolume: Int?
    func setMusicVolumeTo100() { music.setVolume(100); musicVolume = 100; Log.note("music: volume set to 100 (bit-perfect)") }
    /// What Roon plays from Arco now — set when Roon starts a run or reaches the next track in it. The menu shows this for
    /// Arco's zone: Roon's own "now playing" of an audio-input session lags behind (Apple's title stayed long after
    /// Spotify had taken over).
    @Published private(set) var nowPlaying: (title: String, artist: String)?

    private let connection: RoonConnection
    private let server = StreamServer()
    private let capture = Capture()
    private let music = MusicWatcher()
    private let spotify = SpotifyWatcher()
    /// The source Arco follows: the app that plays (one voice — when the other one starts, it becomes the source and the
    /// first one is paused).
    private var source: PlayerSource
    /// Roon's audio input on a zone, or a UPnP renderer (see Output).
    private var session: Output?
    private var store: SliceStore?
    private var target: Target?
    /// The output plays to a UPnP renderer (experimental, see UPnP.swift).
    /// The target of a turnOn that hasn't set `target` yet (AR3, 16 Nov 2026): the Roon connection dropping while switching on to
    /// a UPnP renderer read `target` as nil, called that "not UPnP" and turned the bridge off.
    private var pendingTarget: Target?
    var isUPnP: Bool { if case .upnp = target ?? pendingTarget { return true }; return false }
    /// Who plays the runs, for the log: Roon, or a UPnP renderer.
    private var peer: String { isUPnP ? "the renderer" : "Roon" }
    /// "This Mac" (21 Oct 2026, René: "kunnen we Arco ook naar een local device laten afspelen? Voordeel zou dan de
    /// autoclocker moeten zijn"): the Music app plays straight to a DAC of this Mac, and Arco only sets the DAC's clock per
    /// track — from the label, at the boundary, never in the middle of a track. No capture, no Roon, no Arco driver.
    /// Experimental: `defaults write nl.renebouwmeester.arco ThisMac -bool true`.
    var isLocal: Bool { if case .local = target ?? pendingTarget { return true }; return false }
    static var localEnabled: Bool { UserDefaults.standard.object(forKey: "ThisMac") as? Bool ?? true }   // on since 0.5.0b1 (the beta)
    /// The bit depth of the track that plays, from the Music app's label (nil: the label didn't say).
    var bits: Int? { source === music ? music.track.flatMap { formats.label(for: $0.title)?.bits } : nil }
    /// What kind of target Arco plays to, for the menu's line: "Roon", "Local" or "UPnP".
    var targetKind: String? {
        switch target {
        case .roon?: return "Roon"
        case .local?: return "Local"
        case .upnp?: return "UPnP"
        case nil: return nil
        }
    }
    func turnOn(local: AudioDevices.LocalOutput) async { await turnOn(.local(local)) }
    private var address: String?
    /// The run Roon plays; where it is in it (from its Time events, about once a second) and since when.
    private var roonSlice = 0
    private var roonTimeAt = Date.distantPast
    /// Track starts inside runs, for Roon's track information when Roon gets there: (run, ms, info).
    private var marks: [(number: Int, ms: Int, info: JSON)] = []
    /// Until when Roon's pause / play events are our own doing.
    private var ownUntil = Date.distantPast
    /// Until when Roon's "playing" or "unpaused" answers a play Arco asked for itself. Apart from ownUntil, which a pause from Roon
    /// also sets: a Play within three seconds of it was taken for Arco's own (GitHub #3).
    private var ownPlayUntil = Date.distantPast
    /// The window of ownUntil that a Play in Roon opened: as long as Arco has asked for nothing since, a pause in it is the
    /// listener's (25 Dec 2026: a pause 1.5–2 s after Play never reached the Music app, which played on).
    private var listenerPlayUntil = Date.distantPast
    /// The clock per track (0.3.0): the Music app never changes the rate itself — Arco does (see TrackClock).
    private let clock = TrackClock()
    /// The Music app's own log of the formats it sets up (0.3.3, see FormatLog) — first source of a track's rate.
    private let formats = FormatLog()
    /// One line per change of track: how it went (0.4.0, see TransitionMeter).
    private let meter = TransitionMeter()
    private var lastChangeAt: Date?
    /// Until when a lossless line may still correct the clock of this track (9 Oct): not once its rate came from a
    /// lossless line — later lines are the next track's, loaded ahead (20:06:53: after a restart mid-track, the next
    /// track's 44.1 line was taken for a correction, and a 96 track went on at 44.1); 3 s after a natural change that
    /// had no line (Traces of a Song: 1.8 s); 20 s when AppleScript had to answer for a skip or a start (Moon River: 13 s).
    private var correctable: (trackID: String, until: Date)?
    private var lastClockChange: (id: String, at: Date)?
    private var coverNumber = 0
    private static let coverRun = String(UInt64.random(in: 0...UInt64.max), radix: 36)
    private var pendingPause: Task<Void, Never>?
    /// The watch after a pause of the Music app around a change of clock (see clockPauseWatch).
    private var clockPauseTask: Task<Void, Never>?
    private var termSource: DispatchSourceSignal?
    private var roonPositionMs = 0
    private var rateWatch: AudioObjectPropertyListenerBlock?
    /// AR14: thirty seconds without a playing source and the capture rests (the microphone dot goes out).
    private var restTimer: Timer?
    private var arcoDevice: AudioDeviceID?
    private var heartbeat: Timer?
    private static let previousOutputKey = "PreviousOutputUID"
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("arco", isDirectory: true)

    init(connection: RoonConnection) {
        self.connection = connection
        source = music
        try? FileManager.default.removeItem(at: directory)   // leftovers of an earlier run
        for s in [music, spotify] as [PlayerSource] {
            s.onChange = { [weak self, weak s] state, track, changed in
                guard let self, let s else { return }
                self.sourceChanged(s, state, track, changed)
            }
        }
        formats.onLossless = { [weak self] at, rate in self?.lateLossless(at: at, rate: rate) }
        formats.onLabel = { [weak self] label in self?.labelArrived(label) }
        formats.onNext = { [weak self] _ in self?.declareNext() }
        // The Music app's pause at once, from its log: the notification can come seconds late (Apple's slot limit, 23:04:59 →
        // 23:05:05), and meanwhile the slice filled with silence — 6 s too early full, the next track in the wrong slice.
        formats.onPause = { [weak self] reason in
            guard let self, self.isOn, self.source === self.music, self.phase == .playing, Date() > self.ownUntil else { return }
            Log.note("music: pauses (its own log: \(reason)) — no more writing")
            self.store?.pauseWriting()
        }
        meter.rate = { [weak self] in self?.rate }
        // The Music app's volume, every fifteen seconds while Arco sends it (0.4.0).
        Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(15))
                guard let self else { return }
                let v = self.isOn && self.source === self.music ? self.music.volume() : nil
                if v != self.musicVolume {
                    if let v, v < 100 { Log.note("music: volume \(v) — not bit-perfect") }
                    self.musicVolume = v
                }
            }
        }
        // A seek within a Spotify track (AR18), every two seconds while Spotify plays into a session.
        Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(2))
                guard let self else { return }
                // No answer: Spotify is stuck, and each question can hold the main thread for seconds — half a minute's rest.
                if await self.seekCheck() == false { try? await Task.sleep(for: .seconds(30)) }
            }
        }
        formats.deviceRate = { [weak self] in Int(self?.capture.rate ?? 0) }
        let holder = storeHolder, capture = capture
        capture.onAudio = { pcm, frames, firstSound in holder.write(pcm, frames, firstSound, rate: capture.rate) }
        capture.onLost = { [weak self] why in Task { @MainActor in self?.fail(why) } }
        capture.onDeviceWoke = { [weak self] in MainActor.assumeIsolated { self?.restCheck() } }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.turnOff() }
        }
        // A plain kill (SIGTERM — an update, a restart) skips willTerminate: end the session in Roon and give the Mac its
        // output back anyway, then quit. (Without this Roon kept fetching the old address for minutes.)
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.turnOff() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { exit(0) }
        }
        term.resume()
        termSource = term
        restoreOutput()   // Arco quit unexpectedly with the output on Arco: give the Mac its own back
    }

    /// On while it sends or is about to; after a failure the switch is off again (the message stays).
    var isOn: Bool {
        switch phase {
        case .off, .failed: return false
        default: return true
        }
    }
    static var driverInstalled: Bool { AudioDevices.arco != nil }
    /// A session in Roon, playing or paused: the menu bar shows the rate then.
    var isSending: Bool {
        switch phase {
        case .starting, .playing, .paused: return true
        default: return false
        }
    }
    /// Spotify as a source: off since 8 Oct (René: Arco is Apple Music in Roon), on by default again since 0.5.0 (René, 7 Nov
    /// 2026: "getest en werkend — van mij mag hij standaard aan"). Off: `defaults write nl.renebouwmeester.arco SpotifySource -bool false`.
    static var spotifyEnabled: Bool { UserDefaults.standard.object(forKey: "SpotifySource") as? Bool ?? true }
    /// A fixed rate per zone (0.3.7, René: "an optional 96 cap that makes for a smoother, continuous stream, as with
    /// Spotify"): the Arco device stays at 96 kHz for the Music app, so there's never a change of rate — no run frozen and
    /// started again, no DAC locking on to a new rate, no seam in Roon. The price: the Music app resamples whatever isn't
    /// 96 kHz. Off by default (bit-perfect, the device follows each track); remembered by zone name — Roon gives a zone a
    /// new id when it's grouped.
    static let fixedRate: Double = 96_000
    private static let fixedKey = "FixedRateZones"
    @Published private(set) var fixedZones = Set(UserDefaults.standard.stringArray(forKey: "FixedRateZones") ?? [])
    func isFixed(_ zoneName: String) -> Bool { fixedZones.contains(zoneName) }
    /// The zone Arco plays to now has the fixed rate, and the Music app is the source.
    private var fixedNow: Bool { source === music && zoneName.map(isFixed) == true }
    func setFixed(_ on: Bool, for zoneName: String) {
        if on { fixedZones.insert(zoneName) } else { fixedZones.remove(zoneName) }
        UserDefaults.standard.set(fixedZones.sorted(), forKey: Self.fixedKey)
        Log.note("rate: \(zoneName) — \(on ? "fixed at 96 kHz" : "follows each track")")
        guard isOn, zoneName == self.zoneName, source === music else { return }
        if on { holdFixedRate(why: "chosen in the menu") }
        else { Log.note("rate: the device follows the tracks again from the next one") }
    }
    /// The Arco device to 96 kHz now — the way of a change of clock (pause, set, play) when the Music app plays.
    private func holdFixedRate(why: String) {
        guard let arco = arcoDevice else { return }
        let target = AudioDevices.bestRate(Self.fixedRate, of: arco)
        guard AudioDevices.sampleRate(of: arco) != target else { return }
        Log.note("rate: back to \(Int(target)) Hz, fixed (\(why))")
        if let track = music.track, music.state == .playing {
            Task { @MainActor [weak self] in await self?.setClock(Int(target), for: track, how: "fixed", fromStart: false) }
        } else {
            AudioDevices.setSampleRate(target, of: arco)
        }
    }

    // MARK: - On and off

    func turnOn(zone: RoonZone) async { await turnOn(.roon(zone)) }
    func turnOn(renderer: UPnPRenderer) async { await turnOn(.upnp(renderer)) }

    func turnOn(_ target: Target) async {
        turnOff()
        attempt += 1
        let mine = attempt
        /// Still this attempt after an await: no turnOff (a second click) or a newer turnOn came in between.
        func current() -> Bool { attempt == mine && phase == .switchingOn }
        phase = .switchingOn
        zoneName = target.name
        pendingTarget = target
        defer { if attempt == mine { pendingTarget = nil } }
        if case .local(let out) = target { return await turnOnLocal(out, current: current) }
        if case .roon = target { guard case .paired = connection.state else { return fail("Roon is not connected") } }
        guard let arco = AudioDevices.arco else { return fail("Install the Arco audio driver first") }
        // Reading an audio input needs the microphone permission — also for Arco's own loopback. Without it macOS
        // delivers silence, without an error.
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .audio) else { return fail(Self.microphoneHint) }
            guard current() else { return }
        default:
            return fail(Self.microphoneHint)
        }
        Log.note("on: \(isUPnPTarget(target) ? "UPnP renderer" : "zone") \(target.name)")
        guard await server.start() != nil else { return fail("Could not open the stream port") }
        guard current() else { return }
        let host: String?
        switch target {
        case .roon: host = connection.coreHost
        case .upnp(let r): host = r.host
        case .local: host = nil   // never here: turnOnLocal
        }
        guard let host, let address = Discovery.localAddress(toward: host) else {
            return fail(isUPnPTarget(target) ? "Can't reach \(target.name) from this Mac" : "Can't reach the Roon Core from this Mac")
        }
        self.address = address
        self.target = target
        // The source: the app that plays now (Music when neither does).
        music.refresh()
        if Self.spotifyEnabled {
            spotify.refresh()
            source = spotify.state == .playing && music.state != .playing ? spotify : music
            if source !== spotify, spotify.state == .playing { spotify.pause() }
        } else {
            source = music
        }
        // The format log first: switching the output makes the Music app set up a new queue, and that line names the rate of
        // the track that plays (see FormatLog).
        formats.start()
        // Basso's lesson for a change of output or clock: pause, change, resume. Switching the output under a playing
        // Music app makes it stumble (20:27:58: paused and on again 42 ms later — a hiccup in the music itself).
        let wasPlaying = source.state == .playing
        if wasPlaying {
            source.pause()
            try? await Task.sleep(for: .milliseconds(300))
            // A second click within these 300 ms (AR4, 16 Nov 2026): this attempt paused the source, the next one sees it paused
            // and wouldn't play it again — so give the music back before stepping aside.
            guard current() else { source.play(); return }
        }
        if let current = AudioDevices.defaultOutput, current != arco, let uid = AudioDevices.uid(of: current) {
            UserDefaults.standard.set(uid, forKey: Self.previousOutputKey)
        }
        tellDriver()   // before the output changes: another app is never in it (AR9)
        AudioDevices.setDefaultOutput(arco)
        // The rate: Spotify plays 44.1; for the Music app it follows each track once the session runs (TrackClock).
        if let rate = source.preferredRate { AudioDevices.setSampleRate(rate, of: arco) }
        else if fixedNow { AudioDevices.setSampleRate(AudioDevices.bestRate(Self.fixedRate, of: arco), of: arco) }
        Log.note("device: Arco at \(Int(AudioDevices.sampleRate(of: arco) ?? 0)) Hz; source \(source.name)\(fixedNow ? " — fixed at 96 kHz for this zone" : "")")
        let s = SliceStore(directory: directory)
        // A slice per track for a UPnP renderer (see Slices.swift) — unless it refused SetNext before: then the runs, one stream
        // per rate that it simply plays on (22 Oct 2026: HQPlayer answers SetNext with a 400). OpenHome always per track.
        s.perTrack = perTrackNow
        if case .upnp(let r) = target, !s.perTrack {
            Log.note("upnp: \(r.name) \(Self.runsOnly.contains(r.id) ? "refused SetNext before — the runs, one stream per rate" : "gets Spotify as one stream (chosen in the menu)")")
        }
        // Spotify as one stream, now or after a change of source: a run stays below 2 GB (see SliceStore.runBytes). Not for the runs a
        // renderer without SetNext gets: those play as they are, at 192 kHz too (2 GB is half an hour there).
        if case .upnp(let r) = target, !Self.runsOnly.contains(r.id) { s.runBytes = SliceStore.signedLimit }
        if case .upnp(let r) = target { s.maxRate = r.maxRate; s.peer = "the renderer" }
        // OpenHome: WAV without a length while a slice grows (9 Nov 2026, a tester's Linn) — see SliceStore.zonderLengte.
        if case .upnp(let r) = target, r.openHome != nil {
            s.zonderLengte = true
            s.onAskedFromEnd = { [weak self] n in MainActor.assumeIsolated { self?.vanEindGevraagd(n) } }
        }
        s.onSliceStarted = { [weak self] slice in self?.sliceStarted(slice) }
        s.onOverflow = { [weak self] in self?.overflowed() }
        store = s
        storeHolder.set(s)
        server.setStore(s)
        if let error = capture.start(device: arco) { return fail(error) }
        Log.note("capture: reading the Arco input at \(Int(capture.rate)) Hz")
        rate = capture.rate
        rateWatch = AudioDevices.watchSampleRate(of: arco) { [weak self] rate in
            MainActor.assumeIsolated { self?.deviceRateChanged(rate) }
        }
        arcoDevice = arco
        phase = .waitingForMusic
        restCheck()
        connection.setStatus("Playing to \(target.name)")
        // The source starts again on Arco; its "playing" begins the session.
        if wasPlaying { source.play() }
    }

    func turnOff() {
        // Its own line, as "on:" has one (a tester's log, 14 Nov 2026: switching off showed only as "output: back to").
        if phase != .off { Log.note("off: \(target?.name ?? "no target yet")") }
        attempt += 1   // an attempt to turn on that is still under way stops at its next step
        pendingTarget = nil
        formats.stop()
        lastChangeAt = nil
        if let rateWatch, let arcoDevice { AudioDevices.stopWatchingSampleRate(of: arcoDevice, rateWatch) }
        rateWatch = nil
        heartbeat?.invalidate(); heartbeat = nil
        restTimer?.invalidate(); restTimer = nil
        pendingPause?.cancel(); pendingPause = nil
        roonPositionMs = 0
        roonSlice = 0
        nextSent = 0
        // A new session's slices are numbered from 1 again (a new SliceStore): what was counted in slices goes back too (ronde 0
        // of the review, 14 Nov 2026 — a second session on a Linn never pressed Next again, its slices stayed below geduwdNa).
        geduwdNa = 0; ingevoegdTot = 0; roonDoneRun = nil
        catchUp = CatchUp()
        nieuweRunNaPauze = false; skipPauseUntil = .distantPast
        marks = []
        session?.onEvent = nil   // its late answers are no longer ours (1.0, the code review)
        session?.end()
        session = nil
        capture.stop()
        server.setStore(nil)
        storeHolder.set(nil)
        store?.closeAll()
        store = nil
        target = nil
        restoreOutput()
        nowPlaying = nil
        rate = nil
        meter.end()
        if phase != .off { connection.setStatus("Ready") }
        phase = .off
    }

    /// This Mac: the DAC becomes the system's output, and its clock follows each track (see isLocal).
    private func turnOnLocal(_ out: AudioDevices.LocalOutput, current: () -> Bool) async {
        guard let dac = AudioDevices.device(uid: out.id) else { return fail("\(out.name) isn't connected") }
        Log.note("on: this Mac — \(out.name), the clock per track")
        target = .local(out)
        music.refresh()
        source = music
        formats.start()
        // Basso's lesson for a change of output: pause, change, resume.
        let wasPlaying = music.state == .playing
        if wasPlaying {
            music.pause()
            try? await Task.sleep(for: .milliseconds(300))
            guard current() else { return }
        }
        AudioDevices.setDefaultOutput(dac)
        arcoDevice = dac
        let now = AudioDevices.sampleRate(of: dac) ?? 0
        capture.rate = now
        rate = now
        Log.note("device: \(out.name) at \(Int(now)) Hz (rates \(AudioDevices.availableRates(of: dac).map { String(Int($0)) }.joined(separator: ", ")))")
        rateWatch = AudioDevices.watchSampleRate(of: dac) { [weak self] rate in
            MainActor.assumeIsolated { self?.deviceRateChanged(rate) }
        }
        phase = .waitingForMusic
        if wasPlaying { music.play() }
    }

    /// This Mac: the Music app's changes — the clock at each new track, the phase with play and pause.
    private func localSourceChanged(_ state: SourceState, _ track: SourceTrack?, _ changed: Bool) {
        if let t = track ?? music.track { nowPlaying = (t.title, t.artist) }   // the menu shows what plays, as for a zone
        switch phase {
        case .waitingForMusic:
            guard state == .playing, let t = track ?? music.track else { return }
            phase = .playing
            meter.begin(t.title, kind: .start)
            followClock(t, kind: .start)
        case .playing, .paused, .starting:
            if changed, let track {
                // The Music app's own word, or it named this track as the next one: a natural change. Else a jump.
                let natural = formats.transition(to: track.title) ?? (formats.named(track.title) != nil)
                meter.begin(track.title, kind: natural ? .natural : .skip)
                Log.note("next track: \(track.title) — \(natural ? "a natural change" : "a jump")")
                if state == .playing { followClock(track, kind: natural ? .natural : .skip) }
            }
            if state == .playing { phase = .playing } else { phase = .paused }
        default:
            break
        }
    }

    private func isUPnPTarget(_ t: Target) -> Bool { if case .upnp = t { return true }; return false }

    private static let microphoneHint = "Allow Arco to read its audio output: System Settings › Privacy & Security › Microphone"

    private func fail(_ message: String) {
        Log.note("failed: \(message)")
        turnOff()
        phase = .failed(message)
    }

    // MARK: - The session in Roon

    private func startSession() async {
        // Once: two reasons to start while waiting (a "playing" and a change of track, or another source) were two Tasks, and
        // the second began a second session while the first waited for Roon's answer (ronde 0 of the review).
        guard phase == .waitingForMusic, let target, let address, let store else { return }
        phase = .starting
        let s: Output
        switch target {
        case .roon(let zone): s = RoonOutput(connection: connection, zone: zone)
        case .upnp(let renderer):
            // OpenHome first when the renderer speaks it (its own playlist, gapless — Linn's way); otherwise UPnP AV.
            if let oh = renderer.openHome { s = OpenHomeOutput(renderer: renderer, openHome: oh) } else { s = UPnPOutput(renderer: renderer) }
        case .local: return       // no session: the Music app plays to the DAC itself
        }
        // Only events of the session that is ours now (1.0, 15 Nov 2026 — the code review: an ended session's late answers —
        // a SessionEnded, a Time of run 7 — reached the next session and turned it off, or skewed its run count).
        // This attempt, and nothing else: while Roon (or a renderer, up to 5 s) answers, the user can turn Arco off or pick
        // another zone. Then a late success is ended at once, and a late failure turns nothing off (1.0, the code review).
        let mine = attempt
        s.onEvent = { [weak self] event in guard let self, self.attempt == mine else { return }; self.roonEvent(event) }
        // ?v=: Roon keeps a source's icon by its URL — bump it when the icon changes
        let began = await s.begin(displayName: "Arco", iconURL: "http://\(address):\(server.port)/icon.png?v=5")
        guard attempt == mine, phase == .starting else {
            if began { s.end() }
            Log.note("session: the answer came after Arco was turned off or moved — \(began ? "ended at once" : "dropped")")
            return
        }
        guard began else {
            return fail(isUPnPTarget(target) ? "\(target.name) doesn't answer" : "Roon didn't start a session on this zone")
        }
        session = s
        Log.note("session: began on the zone; slices at http://\(address):\(server.port)")
        if let t = source.track { meter.begin(t.title, kind: .start) }
        // The first run: the current track, from where the source is now. No track known (AR2, 16 Nov 2026): the check below
        // still runs — a return here left the menu at "Starting…" forever.
        if let track = source.track {
            let left = Self.left(of: track, at: source.position())
            store.startTrack(.init(info: makeInfo(track), durationMs: left), newRun: true)
            if !lastInfoHadCover { lateCover(track) }   // also the first track of a session (16:08:13, after a restart)
            followClock(track, kind: .start)
        }
        // No sound within five seconds: say so instead of waiting for nothing.
        try? await Task.sleep(for: .seconds(5))
        if session === s, phase == .starting, store.status == nil {
            fail("No sound reaches Arco — is \(source.name) playing, to the output Arco?")
        }
    }

    /// A run began (its first sound arrived): into Roon's play slot — at once (the start, a skip), or just as Roon reaches
    /// the point where the run before it was frozen (a change of rate).
    private func sliceStarted(_ slice: SliceStore.Slice) {
        guard let s = session, let address else { return }
        let url = "http://\(address):\(server.port)\(slice.path)"
        Task { @MainActor in
            // Follows a run Roon never got (cut 0.2 s into a start, when the rate changed at once): nothing to wait for.
            // Per track it can follow one the renderer has as its next and doesn't play yet (the last 2 s of a track, 4 Nov
            // 2026, 18:32): as good as playing — a new start would cut it off.
            let ahead = slice.follows.map { self.store?.perTrack == true && $0.number > self.roonSlice && $0.number <= self.nextSent } ?? false
            if let follows = slice.follows, self.roonSlice == follows.number || ahead {
                if self.source === self.spotify, self.store?.perTrack == true {
                    let late = await self.setLateNext(slice, url: url, on: s)
                    // The end of the slice before it, held back until now (Slice.holdTail): the renderer has its next — or won't.
                    self.store?.releaseTail(follows.number)
                    if late { return }
                    Log.note("run \(slice.number): not declared ahead in time — the renderer stops in between")
                }
                // Not in it yet: first until it is (at most 30 s).
                for _ in 0..<300 where self.session === s && self.roonSlice < follows.number && self.store?.isCurrent(slice) == true {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                // Wait until Roon is a quarter of a second before the point of the change (at most the time it still has
                // to play there, plus some slack).
                let deadline = Date().addingTimeInterval(Double(max(0, follows.atMs - self.roonPositionNow())) / 1000 + 15)
                // A UPnP renderer that ran dry at the frozen point (it knows its position only to the second): at once.
                while Date() < deadline, self.session === s, self.roonSlice == follows.number,
                      self.roonPositionNow() < follows.atMs - 250, !(self.session?.isStarved ?? false),
                      self.roonDoneRun != follows.number {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                Log.note("run \(slice.number): \(self.peer) at \(self.roonPositionNow()) ms of run \(follows.number) (frozen at \(follows.atMs))")
                // And the new run's own supply: the seam in Roon is then as long as Music's own pause to change the clock.
                await self.waitForSupply()
            } else {
                // The first run of a session: four seconds at one rate first (at most six) — the Music app starts at the
                // device's old rate and switches to the track's own 0.2–5.5 s later (7 Oct 21:53: four); a switch before
                // Roon has the header is converted in place. A skip within a session keeps its half second (7 Oct 22:12, on
                // the Ellipse: four seconds more after every "next" was too slow); a change of rate after it is caught by
                // freezing the run, as between two tracks.
                // A UPnP renderer: its own lead (UPnP.swift — the Ellipse and the Mu-so want 3 s, plus what Arco holds back).
                let settle = s.lead ?? (self.roonSlice == 0 ? 4.0 : 0.5)
                for _ in 0..<60 where self.store?.isSettled(slice, seconds: settle) != true { try? await Task.sleep(for: .milliseconds(100)) }
            }
            guard self.session === s else { return }
            // Replaced in the meantime (a skip right after): the newer run goes to Roon, not this one.
            guard self.store?.isCurrent(slice) == true else { Log.note("run \(slice.number) superseded before it reached \(self.peer)"); return }
            // The run before it (frozen, or cut) goes now: its waiting downloader in Roon would hold the zone's bandwidth.
            self.store?.forget(before: slice.number)
            self.ownUntil = Date().addingTimeInterval(3)
            self.ownPlayUntil = self.ownUntil
            // Per track, a slice that goes on from the one before it gets here only when the renderer couldn't go on in it by
            // itself: a new start, never gapless — said for the transition meter (4 Nov 2026, 18:52:30: the Klimax buffered
            // 2 s between its polls, and the verdict said seamless).
            if self.store?.perTrack == true, let follows = slice.follows {
                Log.note("run \(slice.number): a new start after slice \(follows.number), not gapless")
            }
            var answer = await s.play(track: String(slice.number), url: url, info: slice.info)
            Log.note("play run \(slice.number) (\(Self.lines(slice.info)?.title ?? "?")): \(s.name) answered \(answer)")
            // A MediaError for a run of a running session (9 Oct 20:27:10, a skip: Roon still closing the dropped run
            // refused the new one at once, and the zone stayed silent): once more, a second later.
            // A UPnP renderer gets three more tries, two seconds apart (HQPlayer, 22 Oct 2026: busy restarting at a change of rate).
            for attempt in 1...(self.isUPnP ? 3 : 1) {
                // UPnP: only a refusal is tried again — a renderer that took its time (Timeout) has it already.
                let retry = self.isUPnP ? answer == "MediaError" : answer == "Timeout" || (answer == "MediaError" && self.phase != .starting)
                guard retry, self.session === s, self.store?.isCurrent(slice) == true else { break }
                if answer == "MediaError" || self.isUPnP { try? await Task.sleep(for: .seconds(self.isUPnP ? 2 : 1)) }
                let fresh = url + "?n=\(Int(Date().timeIntervalSince1970 * 1000))"
                answer = await s.play(track: String(slice.number), url: fresh, info: slice.info)
                Log.note("play run \(slice.number) again (\(attempt)): \(s.name) answered \(answer)")
            }
            guard self.session === s else { return }
            // A newer run may have started while this one waited for its answer (1.0, the code review): an old answer must not
            // set the run count back, nor fail a session that has moved on.
            if slice.number < self.roonSlice || self.store?.isCurrent(slice) == false && answer != "Playing" && answer != "Unpaused" {
                Log.note("play run \(slice.number): \(answer) came after a newer run — left alone"); return
            }
            if answer == "Playing" || answer == "Unpaused" {
                self.store?.releaseDropped(why: "run \(slice.number) plays")
                self.roonSlice = slice.number
                self.nieuweRunNaPauze = false
                self.nowPlaying = Self.lines(slice.info)
                self.roonPositionMs = 0; self.roonTimeAt = Date()
                self.marks.removeAll { $0.number < slice.number }
                if self.phase == .starting { self.phase = .playing; self.startHeartbeat() }
                else if self.phase == .paused, self.source.state == .playing { self.phase = .playing }   // a new slice plays: so do we
                self.nextSent = slice.number      // a new transport URI clears the renderer's next: set it again
                self.movedOn(to: slice.number)   // per track: and its next
            } else if self.phase == .starting {
                self.fail(answer == "Timeout" ? "\(s.name) didn't start playing" : "\(s.name): \(answer)")
            } else if self.isUPnP {
                // Stopped at a new track and silent from then on (22 Oct 2026: the Sonos Era at 96 kHz) — said, not hidden.
                self.fail("\(s.name) didn't play the next track")
            }
        }
    }

    /// What a new run gets of a track, from where the source is. A stream has no length (15 Nov 2026, SomaFM's Groove Salad):
    /// 0 is "unknown", and the store makes the run open-ended — `max(1000, 0 − position)` made it a run of one second, full at
    /// once, nothing declared after it, and Arco gave up with "No sound reaches Arco" while the sound was there.
    static func left(of t: SourceTrack, at seconds: Double) -> Int {
        t.durationMs > 0 ? max(1000, t.durationMs - Int(seconds * 1000)) : 0
    }

    /// Where Roon is in its run now: its last Time event, plus the time since (while it plays).
    private func roonPositionNow() -> Int {
        guard phase == .playing else { return roonPositionMs }
        return roonPositionMs + Int(Date().timeIntervalSince(roonTimeAt) * 1000)
    }

    private var lastHeartbeat: String?
    /// A skip happened while Roon was paused: the run Roon holds was dropped, a new one is on its way (see the resume).
    private var nieuweRunNaPauze = false
    /// SkipPause (0.5.1, on by default since the test of 8 Nov 2026): until when a Roon pause on the dropped run is Arco's own.
    /// Off: `defaults write nl.renebouwmeester.arco SkipPause -bool NO`.
    private var skipPauseUntil = Date.distantPast
    static var skipPause: Bool { UserDefaults.standard.object(forKey: "SkipPause") as? Bool ?? true }

    private func startHeartbeat() {
        heartbeat?.invalidate()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let status = self.store?.status else { return }
                self.catchUpCheck()
                // Only when something moved (0.5.0b5: a paused Roon zone wrote the same line every ten seconds for minutes).
                let regel = "run \(status.number): \(status.writtenMs) ms written; \(self.peer) in run \(self.roonSlice) at \(self.roonPositionMs) ms"
                guard regel != self.lastHeartbeat else { return }
                self.lastHeartbeat = regel
                Log.note(regel)
            }
        }
    }

    /// Other apps kept out of the music (AR9, 24 Dec 2026): the driver silences every app but the players before the mix, so a video or
    /// a message sound doesn't land in the stream, and the music stays bit-perfect while another app plays. Off by default: what
    /// is kept out isn't heard anywhere while the Mac plays to Arco.
    static let onlyPlayersKey = "OnlyPlayers"
    @Published private(set) var onlyPlayers = UserDefaults.standard.bool(forKey: Bridge.onlyPlayersKey)

    func setOnlyPlayers(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.onlyPlayersKey)
        onlyPlayers = on
        if isOn { tellDriver() }
    }

    private func tellDriver() {
        guard AudioDevices.canKeepOthersOut else { return }
        let heard = AudioDevices.letHear(only: onlyPlayers ? ["com.apple.Music", "com.spotify.client"] : [])
        Log.note("driver: heard — \(heard.map { $0.isEmpty ? "every app" : $0 } ?? "the driver didn't take it")")
    }

    private var catchUp = CatchUp()

    /// A renderer far behind while it plays (AR10, see CatchUp): a fresh slice from where the player is, as at a skip. One
    /// interruption you can hear, and it is in step again.
    private func catchUpCheck() {
        guard isUPnP, phase == .playing, source.state == .playing, Date() > ownUntil, !clockChanging(),
              let store, let track = source.track, let behind = store.behindMs(slice: roonSlice, at: roonPositionMs) else {
            catchUp.interrupted(); return
        }
        guard catchUp.isDue(slice: roonSlice, positionMs: roonPositionMs, behindMs: behind) else { return }
        // Its last seconds: the next track begins first, and the next heartbeat looks again.
        let left = Self.left(of: track, at: source.position())
        guard left > 15_000 else { return }
        catchUp.done()
        Log.note("catch up: \(peer) is \(behind / 1000) s behind while playing — a fresh slice from where \(source.name) is")
        store.startTrack(.init(info: makeInfo(track), durationMs: left), newRun: true)
    }

    /// Whether the last makeInfo found a cover (0.4.0, see lateCover).
    private var lastInfoHadCover = false

    private func makeInfo(_ track: SourceTrack) -> JSON {
        var imageURL: String?
        defer { lastInfoHadCover = imageURL != nil }
        switch source.cover() {
        case .data(let data, let type)?:
            defer { lastImageURL = imageURL }
            // Served by Arco, under an address unique per run: Roon caches images by URL ("c1" of a last run showed the
            // wrong cover).
            if let address {
                coverNumber += 1
                let key = "\(Self.coverRun)-\(coverNumber).\(type == "image/png" ? "png" : "jpg")"
                server.addCover(data, type: type, key: key)
                imageURL = "http://\(address):\(server.port)/cover/\(key)"
            }
        case .url(let url)?:
            imageURL = url          // Spotify's own image address: Roon fetches it itself
        case nil:
            break
        }
        return AudioInputSession.info(title: track.title, artist: track.artist, album: track.album, imageURL: imageURL)
    }

    /// Play in Roon (or on the renderer) after a pause: the source goes on.
    private func listenerResumed() {
        ownUntil = Date().addingTimeInterval(3)
        listenerPlayUntil = ownUntil
        phase = .playing
        source.play()
    }

    private func roonEvent(_ event: AudioInputSession.Event) {
        let own = Date() < ownUntil
        if case .time = event {} else { Log.note("\(isUPnP ? "renderer" : "roon"): \(event)\(own ? " (ours)" : "")") }
        // Events of a slice Roon left behind (an end, an error after a skip) don't count.
        func current(_ track: String) -> Bool { Int(track) ?? 0 >= roonSlice }
        switch event {
        case .playing(let track):
            guard let n = Int(track), n >= roonSlice else { return }
            if n > roonSlice { roonSlice = n; roonPositionMs = 0; roonTimeAt = Date(); movedOn(to: n); return }
            // Play soon after a pause (GitHub #3): up to about five seconds Roon still holds the zone and says "playing" again
            // for the same run; later it says "unpaused" (25 Dec 2026, the Ellipse: 3.6 and 4.3 s playing, from 6.6 s unpaused).
            if phase == .paused, Date() >= ownPlayUntil { listenerResumed() }
        case .time(let track, let ms):
            guard let n = Int(track), n >= roonSlice else { return }
            roonSlice = n
            roonPositionMs = ms; roonTimeAt = Date()
            // Roon reached the start of the next track in its run: now it shows it.
            while let i = marks.firstIndex(where: { $0.number == n && $0.ms <= ms + 300 }) {
                let mark = marks.remove(at: i)
                nowPlaying = Self.lines(mark.info)
                Log.note("roon reached \(mark.ms) ms of run \(n): track information → \(Self.lines(mark.info)?.title ?? "?")")
                Task { await session?.updateInfo(track: track, info: mark.info) }
            }
        case .ended:
            // A run only ends at three hours, and is followed by then (frozen); nothing to do.
            break
        case .paused(let track):
            guard current(track) else { return }
            // A UPnP renderer pauses on a slice a skip dropped (21 Oct 2026, 23:53:22, the WiiM after a skip to the Nocturnes):
            // Arco's doing, not the listener's — and the menu said "Paused" while the new slice played.
            if isUPnP, Int(track) != store?.status?.number { return }
            // The pause SkipPause gave on the old run: not the listener's, and the Music app plays the new track.
            if Date() < skipPauseUntil, Int(track) != store?.status?.number {
                Log.note("roon: paused on run \(track), the one the skip dropped — the Music app plays on")
                return
            }
            if !own || ownUntil == listenerPlayUntil {
                ownUntil = Date().addingTimeInterval(3)
                source.pause()
                // Nothing of the pause in the run: Arco wrote on, and Roon played a silence as long as the pause some seconds
                // after Play (25 Dec 2026, measured in the run: 1.9 to 11.1 s).
                store?.pauseWriting()
            }
            phase = .paused
        case .unpaused(let track):
            guard current(track) else { return }
            if !own || (phase == .paused && Date() >= ownPlayUntil) { listenerResumed() }
            phase = .playing
        case .stopped(let track):
            // Roon stops a zone five seconds into a pause; a stop while playing is the user's.
            guard current(track) else { return }
            // Per track: the renderer reached the end of a slice nothing was set after — the next one at once, if there is one.
            // (A slice that follows another one is played by sliceStarted itself, when the renderer runs dry.)
            // Also one set as its next after it began (setLateNext) that the renderer didn't go on in by itself.
            if store?.perTrack == true, let n = Int(track), let next = store?.slice(after: n), next.written > 0,
               next.declared || next.number <= nextSent {
                playNow(next, why: "the renderer stopped at the end of slice \(n)")
                return
            }
            // Roon stopped in a frozen run with the next one written: that run is done (see .failed).
            if let n = Int(track), n == roonSlice, store?.perTrack != true, let st = store?.status, st.number > n {
                roonDoneRun = n
                Log.note("roon: stopped in run \(n), frozen before run \(st.number) — run \(st.number) at once")
                return
            }
            // Only a stop of the run being written: a UPnP renderer stops when a skip drops the run it played (21 Oct
            // 2026, the Ellipse) — that is Arco's doing, and the Music app must play on.
            guard Int(track) == store?.status?.number else { return }
            if phase == .playing, !own { ownUntil = Date().addingTimeInterval(3); source.pause() }
        case .failed(let track, let reason):
            // An error at the end of a frozen run, with the next run already written (Marco, 25 Oct 2026: MediaError at
            // 180 s of a run frozen at 181 s — Arco waited out its 15 s for Roon to reach the change): that run is done,
            // the next one goes on now.
            if let n = Int(track), n == roonSlice, store?.perTrack != true, let st = store?.status, st.number > n {
                roonDoneRun = n
                Log.note("roon: \(reason) in run \(n), frozen before run \(st.number) — run \(st.number) at once")
                return
            }
            // Only an error of the slice being written counts: a slice dropped at a skip answers a 404 to Roon's last
            // fetches, and Roon may report that as a MediaError before the new slice's play arrives.
            guard Int(track) == roonSlice, Int(track) == store?.status?.number, phase != .starting else { return }
            // Once more first (7 Oct 22:15: the Ellipse on wifi stopped with an error and Arco switched off): a new run
            // from where the source is. A second error within half a minute switches off.
            if Date().timeIntervalSince(lastRetry) > 30, let t = source.track, let store {
                lastRetry = Date()
                let left = Self.left(of: t, at: source.position())
                Log.note("roon: \(reason) — once more, a new run")
                store.startTrack(.init(info: makeInfo(t), durationMs: left), newRun: true)
                return
            }
            // The renderer's name, not "Roon", when the target is a UPnP or OpenHome renderer (AR5, 16 Nov 2026).
            if let t = target, isUPnPTarget(t) { fail("\(t.name): \(reason)") } else { fail("Roon: \(reason)") }
        case .cleared(let track):
            // A slice replaced by a new play (a skip, a cut at a change of rate): Roon confirms it took it out — a run a
            // skip dropped closes now (SkipPause, see SliceStore.drop).
            if let n = Int(track) { store?.releaseDropped(n, why: "Roon let go of it") }
        case .control(let control):
            if control.contains("next") { source.next() }
            else if control.contains("prev") {
                // "Previous" a few seconds into a track starts it over: the Music app reports no new track, so nothing
                // would change in the run and Roon would play the restart only after its lag (7 Oct 22:17). Without a new
                // track within half a second, the current one begins a new run from its start.
                let before = source.track?.id
                source.previous()
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(500))
                    guard let self, let store = self.store, let t = self.source.track, t.id == before,
                          self.phase == .playing || self.phase == .paused else { return }
                    Log.note("previous: \(t.title) starts over — a new run")
                    store.startTrack(.init(info: self.makeInfo(t), durationMs: t.durationMs), newRun: true)
                }
            }
        case .sessionEnded:
            // Someone played something else on the zone: give the Mac its output back.
            turnOff()
        }
    }

    /// The device changed rate. The slices follow by themselves (a slice gets the rate its first sound arrives at); the
    /// capture only needs to know, to label what it reads.
    private func deviceRateChanged(_ rate: Double) {
        guard rate != capture.rate else { return }
        Log.note("device: Arco changed to \(Int(rate)) Hz (was \(Int(capture.rate)))")
        capture.rate = rate
        self.rate = rate
        rateChangedAt = Date()
        // 0.3.7: the Music app sometimes sets the device to the track's rate itself (8 Oct, Traces of a Song) — on a zone
        // with a fixed rate it goes back.
        if fixedNow, isOn, let arco = arcoDevice, rate != AudioDevices.bestRate(Self.fixedRate, of: arco) {
            holdFixedRate(why: "the device was changed")
        }
    }

    // MARK: - The sources (Music, Spotify)

    /// The Music app pauses for a moment at every change of clock and plays on by itself — but it doesn't always say so
    /// (22 Oct 2026, a tester: a skip to a 176.4 kHz track, the Music app showed playing, Arco waited for a "playing" that
    /// never came and stayed silent until the next skip). A pause within two seconds of a change of clock: ask the Music app
    /// itself, every half second for six seconds, until it plays or stays paused — a pause of the listener stays a pause.
    private func clockPauseWatch() {
        let pausedAt = Date()
        clockPauseTask?.cancel()
        clockPauseTask = Task { @MainActor [weak self] in
            // The change of clock can come just after the pause (at most 0.12 s, see the pause below).
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled, self.clockChanging(around: pausedAt) else { return }
            for _ in 0..<12 {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, self.music.state == .paused else { return }
                self.music.refresh()
                if self.music.state == .playing {
                    Log.note("music: plays again after the change of clock without saying so — asked it")
                    return
                }
            }
        }
    }

    /// AR14 (26 Nov 2026): reading the Arco input is "recording" to macOS — the orange microphone dot, for as long as Arco
    /// is on. Thirty seconds with nothing playing and the capture lets go; a player starting wakes it (the device starting
    /// to run, usually before the player says so — see Capture.rest).
    private func restCheck() {
        if music.state == .playing || (Self.spotifyEnabled && spotify.state == .playing) {
            restTimer?.invalidate(); restTimer = nil
            capture.wake("\(music.state == .playing ? "the Music app" : "Spotify") plays")
            return
        }
        guard restTimer == nil, capture.isRunning else { return }
        restTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.restTimer = nil
                guard self.phase != .off, self.music.state != .playing, !(Self.spotifyEnabled && self.spotify.state == .playing) else { return }
                self.capture.rest()
            }
        }
    }

    private func sourceChanged(_ s: PlayerSource, _ state: SourceState, _ track: SourceTrack?, _ changed: Bool) {
        Log.note("\(s.name.lowercased()): \(state.rawValue)\(changed ? " — \(track?.title ?? "-")" : "")\(s === source ? "" : " (not the source)")")
        guard phase != .switchingOn else { return }   // turnOn chooses the source itself, and pauses it on purpose
        restCheck()
        if s === music, state == .paused, phase != .off { clockPauseWatch() }
        if isLocal { if s === music { localSourceChanged(state, track, changed) }; return }
        if s === spotify, !Self.spotifyEnabled { return }
        if s !== source {
            // The other app starts playing: it becomes the source (one voice), the first one pauses, and a new run begins
            // at once — like a skip. Its pausing and stopping otherwise don't matter.
            guard state == .playing, phase != .off else { return }
            switchSource(to: s)
            return
        }
        switch phase {
        case .waitingForMusic:
            if state == .playing { Task { await startSession() } }
        case .playing, .paused, .starting:
            if changed, let track, let store {
                // Within eight seconds of its end: the natural next track, going on in the run. Further from it: a skip.
                // Eight, not two: what is left of the first track of a session is estimated from Music's position at the
                // start, and that was 6 s off (21:27:53, "The End"). Taking a natural transition for a skip would drop the
                // run, and Roon would lose the end of the track; a skip in the last seconds is merely heard a little later.
                // Per track, a full slice already goes on in the declared next one ("1 full — on in 2"): the change is on time,
                // and what remains is the next track's length, not this one's (0.5.0b5: "197.2 s were left" at a natural end).
                let left = store.perTrack && store.writingTitle == track.title && store.writingDeclared ? 0 : (store.remainingInTrack ?? 0)
                let rest = left < 0.05 ? "on time" : String(format: "%.1f s were left", left)
                // 0.3.5: the Music app named this track as the next one — a natural change within fifteen seconds of
                // the end too (the estimate of the first track of a session was 6 s off); further from it, it is still a
                // skip (to the next track: Roon should follow at once, not after its lag).
                let named = source === music ? formats.named(track.title) : nil
                // The Music app's own word first (setTargetContentItemID … source:NaturalTransition, 17:47:14 — after a
                // seek Arco thought 142 s were left and took it for a skip).
                let said = source === music ? formats.transition(to: track.title) : nil
                let natural = said ?? (left < 8 || (named != nil && left < 15))
                if let said, said != (left < 8) {
                    let wat = said ? "a natural change, earlier than the estimate (\(rest); a seek?)" : "a jump (\(rest) by the estimate)"
                    Log.note("next track: \(track.title) — the Music app says \(wat)")
                }
                let info = makeInfo(track)
                // No length in Music's notification (a streamed track, 7 Oct 22:06: the Aria counted as one second, and
                // the next "next" looked like a natural end): the length the Music app's log gave (0.3.5), else ask
                // Music once more when it has loaded the track.
                var track = track
                if track.durationMs <= 0, let ms = formats.length(of: track.title) {
                    track = SourceTrack(id: track.id, title: track.title, artist: track.artist, album: track.album, durationMs: ms)
                    Log.note("length: \(track.title) — \(ms / 1000) s, from the Music app's log")
                }
                if track.durationMs <= 0 { refreshLength(of: track.id) }
                // A skip while Roon is paused (Marco, 25 Oct 2026: "a few seconds of the previously paused song before the new
                // one starts"): the old run is dropped — Roon mustn't let it be heard again on resuming.
                if !natural, phase == .paused { nieuweRunNaPauze = true }
                // Tijdens een pauze is een skip een nieuwe start bij het hervatten — de pauze was van de luisteraar.
                meter.begin(track.title, kind: natural ? .natural : .skip, gepauzeerd: phase == .paused)
                defer { declareNext() }   // per track: the next one, now that this one is known
                if state == .playing { followClock(track, kind: natural ? .natural : .skip) }
                // SkipPause (0.5.1, a test: `defaults write nl.renebouwmeester.arco SkipPause -bool YES`): a skip while
                // Roon plays pauses Roon first, so the dropped run is no MediaError (see SliceStore.drop).
                if !natural, phase == .playing, state == .playing, !isUPnP, Self.skipPause, !store.perTrack {
                    skipPauseUntil = Date().addingTimeInterval(8)
                    roonControl("pause")
                    // 3 s (8 nov 2026, de proef 44,1 → 88,2): met een klokwissel kreeg Roon de nieuwe run later dan 0,4 s, las nog
                    // bij op de gesloten oude en meldde alsnog MediaError (een flard oud artwork). Roon laat de oude zelf los bij de nieuwe.
                    store.dropNextSkipLater(10)   // at most: Roon's "cleared" or the new run closes it sooner (15 Nov 2026)
                    Log.note("skip: \(peer) paused first, the old run closes after it (SkipPause)")
                }
                let coverMissing = !lastInfoHadCover
                if let mark = store.startTrack(.init(info: info, durationMs: track.durationMs), newRun: !natural, fill: source === spotify) {
                    marks.append((mark.number, mark.ms, info))
                    if coverMissing { lateCover(track) }
                    Log.note("next track: \(track.title) — goes on in run \(mark.number) at \(mark.ms) ms (\(rest))")
                } else {
                    if store.perTrack {
                        // Per track every track is a slice of its own: what matters is whether it was declared ahead (the
                        // renderer goes on by itself) or not (the renderer stops in between).
                        let how = !natural ? "a skip, a new slice at once"
                            : (store.writingTitle == track.title && store.writingDeclared)
                                || store.queuedSlice.map({ Self.lines($0.info)?.title == track.title }) == true
                                ? "its declared slice"
                                : source === spotify ? "a slice after the last (Spotify names no next track)" : "not declared ahead, a slice after the last"
                        Log.note("next track: \(track.title) — \(how) (\(rest))")
                        // OpenHome waits for sound before the next goes in (see sendNext). Not once after a second (0.5.2b8, a tester's
                        // Linn, 12 Nov 18:06: at a change of clock the sound came 3.1 s later, and the next track went in only when the
                        // one after it began — two minutes late): every half second, up to 15 s, until it has gone in.
                        Task { @MainActor in
                            for _ in 0..<30 {
                                try? await Task.sleep(for: .milliseconds(500))
                                guard let q = self.store?.slice(after: self.roonSlice), q.number > self.nextSent else { return }
                                self.sendNext()
                            }
                        }
                    } else {
                        Log.note("next track: \(track.title) — \(natural ? "begins the next run" : "a skip, a new run at once") (\(rest))")
                    }
                    if coverMissing { lateCover(track) }
                }
            }
            // Paused from Roon: again now that the source has stopped, for a pause that fell in a silent moment of the music.
            if state != .playing, phase == .paused { store?.pauseWriting() }
            if state != .playing, phase == .playing {
                // The run closes at once — whatever silence Music leaves is not written. Roon pauses 0.2 s later, unless
                // Music plays again by then or the rate changes around it: then it was Music changing the clock (~1.2 s;
                // the rate change comes just before its pause, or at most 0.12 s after — 21:34:58), which must not reach
                // Roon. Not longer: paused 0.6 s late (21:36:43), Roon paused its player but left the KEF playing until it
                // released it five seconds later — and the restart then took five seconds; paused at once, the KEF paused
                // at once and resumed quickly (21:26:30, 21:34:26) — as with Qobuz.
                store?.pauseWriting()
                // The line the Music app wrote for this pause (just before it) is about this track (see FormatLog).
                formats.forget(recent: 1)
                formats.quiet(for: 1)
                pendingPause?.cancel()
                pendingPause = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(200))
                    guard let self, !Task.isCancelled, self.source.state != .playing, self.phase == .playing else { return }
                    if self.clockChanging() {
                        Log.note("pause: Music changes the clock — \(peer) plays on")
                        return
                    }
                    self.roonControl("pause")
                    self.phase = .paused
                    // Keep Roon's reader awake while it passes the pause on, a little music at a time — all of the held-back
                    // part, as Roon's own "Paused" comes also when the KEF was not paused (21:46:19) and says nothing.
                    // In tenths of all that is held back (17:05:36: with 1.2 s held, ten steps of 0.04 s never got past what
                    // Roon had read once the pause's tail was cut — Roon kept the KEF playing, and play gave no sound).
                    for _ in 0..<10 where self.phase == .paused {
                        self.store?.release(seconds: SliceStore.holdBackSeconds / 10)
                        try? await Task.sleep(for: .milliseconds(40))
                    }
                }
            } else if state == .playing {
                pendingPause?.cancel(); pendingPause = nil
                // A UPnP renderer that let go of the stream while paused (standby, 22 Oct 2026): no Play — it has nothing to
                // play — but a fresh slice from where the Music app is, as at a skip (it wakes the renderer too).
                if phase == .paused, let out = session, out.lostStream, let track, let store {
                    let left = Self.left(of: track, at: s.position())
                    Log.note("resume: \(out.name) let go of the stream while paused — a fresh slice from where the Music app is")
                    store.startTrack(.init(info: makeInfo(track), durationMs: left), newRun: true)
                    phase = .playing
                }
                // Roon far behind the stream on resuming (12:52:48: 110 s — the Music app played on through a pause it
                // never made, its AppleScript timed out): no use catching up; a new run from where Music is, as at a skip.
                if phase == .paused, let status = store?.status, roonSlice == status.number,
                   status.writtenMs - roonPositionMs > 20_000, let track {
                    let left = Self.left(of: track, at: s.position())
                    Log.note("resume: \(peer) is \((status.writtenMs - roonPositionMs) / 1000) s behind — a new run from where the Music app is")
                    store?.startTrack(.init(info: makeInfo(track), durationMs: left), newRun: true)
                }
                // The splice (0.3.2, see Splice): the Music app a little back, the run's end found again in the new sound.
                // Not near the start of a track (back would be another track), and not for Spotify.
                if phase == .paused { formats.quiet(for: 2.5) }   // a resume: a queue set up now is about this track
                if phase == .paused, s === music, let store, store.status.map({ roonSlice == $0.number }) == true {
                    let at = s.position()
                    if at >= 2.5 {
                        store.prepareSplice(back: 1.2)
                        music.seek(to: at - 1.2)
                        Log.note(String(format: "resume: the Music app 1.2 s back (at %.1f s) — a splice", at))
                    }
                }
                // Not after a skip during the pause: the renderer would play its buffer of the dropped slice first (4 Nov
                // 2026, 21:13:17, the Klimax: 5 s of the old track) — the new slice's own play follows, as with Roon below.
                // That branch also lets the clock follow the skip (0.5.2b7, a tester's Linn: Knockin' on Your Screen Door,
                // 96 kHz, played at 44.1).
                if phase == .paused, isUPnP, !nieuweRunNaPauze {
                    // A UPnP renderer plays on from its own small buffer at once, and the splice writes nothing new for
                    // 2.5 s: after a pause of 15 s the Ellipse ran dry (21 Oct 2026, 19:23:36). It plays again once the
                    // splice is done, with 1.5 s more — the Music app already plays meanwhile.
                    phase = .playing
                    Task { @MainActor [weak self] in
                        for _ in 0..<60 where self?.store?.isSplicing == true { try? await Task.sleep(for: .milliseconds(100)) }
                        try? await Task.sleep(for: .milliseconds(1500))
                        guard let self, self.phase == .playing, self.source.state == .playing else { return }
                        self.roonControl("play")
                    }
                } else if phase == .paused, nieuweRunNaPauze {
                    // A skip during the pause: Roon still holds the dropped run — resuming it would play its buffered tail
                    // first (Marco: "like a hose: after beer, a few sips of beer before the water"). The new run's own play
                    // replaces it; until then Roon stays paused.
                    Log.note("resume: a new run follows the skip — \(peer) not resumed on the old one")
                    phase = .playing
                    // De klok volgt nu pas (René, 25 Oct 2026: California Dreamin' speelde op 44.1 — followClock gebeurt bij
                    // een skip alleen als Music speelt, en tijdens een pauze speelde hij niet).
                    if let t = source.track { followClock(t, kind: .skip) }
                    meter.hervat()
                } else if phase == .paused {
                    // Roon goes on at once (after a short pause it doesn't even re-open RAAT). Holding Music back until Roon
                    // played (c579c99) got in the way — during a change of clock above all.
                    roonControl("play")
                    phase = .playing
                }
            }
        default:
            break
        }
    }

    // MARK: - The clock per track (0.3.0, see TrackClock)

    /// A new track of the Music app: its own rate, and the Arco device set to it.
    private func followClock(_ track: SourceTrack, kind: FormatLog.Change) {
        guard TrackClock.enabled, source === music, let arco = arcoDevice else { return }
        if fixedNow { lastChangeAt = Date(); correctable = nil; return }   // 0.3.7: the zone's rate is fixed
        let change = Date(), previous = lastChangeAt
        lastChangeAt = change
        correctable = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            let current = { self.source === self.music && self.music.track?.id == track.id && self.isOn }
            // First the Music app's own log (0.3.3); AppleScript once beside it, or on its own when the log has nothing.
            var read: (rate: Int, how: String)?
            let now = Int(AudioDevices.sampleRate(of: arco) ?? 0)
            // 0.3.5: named as the next track, its rate is the line after that (none: the same) — no window guessing.
            var fromLog: (rate: Int, how: String)?
            // 0.4.0: the Music app's label names this very track, its rate and that it is lossless — first of all. A natural
            // change has it long before (the next track is loaded 60–100 s ahead); a skip or a start waits for it.
            if let l = await self.formats.waitForLabel(track.title, seconds: kind == .natural ? 0 : FormatLog.wait) {
                fromLog = (l.rate, "the Music app's label \(l.label)")
            } else if kind == .natural, let n = self.formats.named(track.title) {
                fromLog = n.rate.map { ($0, "the Music app's log, the line after it was named") } ?? (now, FormatLog.sameHow)
            } else if track.durationMs <= 0, let aac = self.formats.aacRate(for: track.title) {
                // A stream (15 Nov 2026, Groove Salad on a "remembered" 48000 while its label said AAC at 44.1): it is AAC
                // and stays AAC — no lossless line will come, so its AAC label is its real rate.
                fromLog = (aac, "the Music app's label: a stream in AAC")
            } else {
                fromLog = await self.formats.rate(kind, change: change, previous: previous, current: now)
            }
            if current() {
                if fromLog == nil { self.correctable = (track.id, change.addingTimeInterval(20)) }
                else if fromLog?.how == FormatLog.sameHow { self.correctable = (track.id, change.addingTimeInterval(FormatLog.wait)) }
            }
            if let fromLog {
                read = fromLog
                if let s = self.music.sampleRate(), s > 0, Int(s) != fromLog.rate {
                    Log.note("clock: \(track.title) — the log says \(fromLog.rate) Hz, AppleScript \(Int(s)) Hz: the log it is")
                }
            } else {
                read = await self.clock.readRate(of: track, music: self.music, stillCurrent: current)
            }
            guard current(), let read else {
                if current() { Log.note("clock: \(track.title) — the Music app names no rate; Arco stays at \(Int(AudioDevices.sampleRate(of: arco) ?? 0)) Hz") }
                return
            }
            self.clock.remember(read.rate, for: track)
            await self.setClock(read.rate, for: track, how: read.how, fromStart: true)
            // From the log, the rate is what the decoder set up: no second opinion from AppleScript (on macOS 15 it would
            // "correct" it to 44.1).
            if fromLog != nil { return }
            // One more reading five seconds later: a late correction from the Music app.
            try? await Task.sleep(for: .seconds(5))
            guard current(), let r = self.music.sampleRate(), r > 0 else { return }
            // Always in the log (0.3.1): a tester's "96 kHz" track stayed at 44.1 — what the Music app says later settles it.
            Log.note("clock: \(track.title) — five seconds in, the Music app says \(Int(r)) Hz")
            // 0.5.1: compare with the clock as it stands now, not with the first reading. A late label may have moved the
            // clock in these five seconds (Frits, 7 Nov 2026: corrected to 96 kHz, and still "stays at 48000").
            let nu = self.arcoDevice.flatMap { AudioDevices.sampleRate(of: $0) }.map { Int($0) } ?? read.rate
            guard Int(r) != nu else { return }
            // 0.4.0: never a change of clock this far into a track (Roon has started to play it): it plays on, resampled,
            // and the rate is remembered for the next time.
            self.clock.remember(Int(r), for: track)
            Log.note("clock: \(track.title) — stays at \(nu) Hz, plays on resampled (\(Int(r)) Hz remembered)")
        }
    }

    /// A lossless line that came after the clock was chosen (0.3.4): the Music app started the track in AAC and set up the
    /// real format later. Up to 20 s after the change of track, set the clock after all, and remember the track's rate.
    private func lateLossless(at: Date, rate: Int) {
        guard TrackClock.enabled, !fixedNow, isOn, source === music, let change = lastChangeAt, at >= change,
              let track = music.track, let arco = arcoDevice,
              let c = correctable, c.trackID == track.id, at <= c.until else { return }
        // 0.3.5: a line after the next track was named is the next track's, loaded ahead — never a correction of this one.
        if formats.isNextTracks(at: at, playing: track.title) {
            Log.note("clock: \(track.title) — a line of \(rate) Hz, but it is the next track's (named before it): no correction")
            return
        }
        clock.remember(rate, for: track)
        guard music.state == .playing, AudioDevices.bestRate(Double(rate), of: arco) != AudioDevices.sampleRate(of: arco) else { return }
        // Within 3 s of the change (9 Oct): back to the track's start — Roon plays 5–7 s behind and hasn't had it. Asked at
        // once, before the Music app may change the device itself (8 Oct, Traces of a Song: 0.65 s after its line — the
        // run was then frozen in the middle of the track, and setClock found Arco "there already").
        let early = at.timeIntervalSince(change) < FormatLog.wait && music.position() < 3
        // 0.4.0: only early — back to the track's start before Roon plays it (5–7 s behind). Later, a change of clock is
        // heard: the track plays on, resampled, and its rate is remembered (Basso's rule since 21 Oct 2026).
        guard early else {
            Log.note("clock: \(track.title) — the Music app's log now says \(rate) Hz, but the track plays: it stays, resampled (remembered)")
            return
        }
        // setClock refuses a second change for one track within two seconds — ask that BEFORE the track goes back to its
        // start (1.0, 15 Nov 2026 — the code review: the limit stayed at the track's start, Music played on, Roon got silence).
        if clockJustChanged(for: track) { Log.note("clock: \(track.title) — \(rate) Hz in the log, but the clock changed for it just now: it stays, resampled (remembered)"); return }
        store?.restartTrackAtNewRate()
        Log.note("clock: \(track.title) — the Music app's log now says \(rate) Hz (it started otherwise): correcting, from the track's start")
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.setClock(rate, for: track, how: "the Music app's log, late", fromStart: early, evenIfThere: early)
        }
    }

    /// A lossless label arrived (0.4.0): for the track that plays, when the Music app
    /// switched it to a better track of another rate — the clock, but only in the track's first seconds (from its start,
    /// before Roon plays it). Later it plays on resampled, and the rate is remembered.
    private func labelArrived(_ l: FormatLog.Label) {
        // Per track: the declared next slice is this track — its rate from the label, as long as nobody fetched it.
        if let q = store?.queuedSlice, Self.lines(q.info)?.title == l.title, store?.retag(q, rate: Double(l.rate)) == true {
            Log.note("next: slice \(q.number) — \(l.title) now at \(l.rate) Hz (its label)")
        }
        guard isOn, source === music, let track = music.track, l.title == track.title else { return }
        guard TrackClock.enabled, !fixedNow, let arco = arcoDevice,
              AudioDevices.bestRate(Double(l.rate), of: arco) != AudioDevices.sampleRate(of: arco) else { return }
        // Within the choice of followClock (it waits for this label itself): nothing to correct yet.
        if let change = lastChangeAt, Date().timeIntervalSince(change) < FormatLog.wait + 0.5 { return }
        clock.remember(l.rate, for: track)
        guard music.state == .playing, music.position() < 3 else {
            Log.note("clock: \(track.title) — the label now says \(l.rate) Hz, but the track plays: it stays, resampled (remembered)")
            return
        }
        if clockJustChanged(for: track) { Log.note("clock: \(track.title) — the label says \(l.rate) Hz, but the clock changed for it just now: it stays, resampled (remembered)"); return }
        store?.restartTrackAtNewRate()
        Log.note("clock: \(track.title) — the label now says \(l.rate) Hz: correcting, from the track's start")
        Task { @MainActor [weak self] in await self?.setClock(l.rate, for: track, how: "the Music app's label, late", fromStart: true, evenIfThere: true) }
    }

    /// Basso's way for a change of clock: pause the Music app, set the rate, back to the start of the track if it only
    /// just began, play. The pause doesn't reach Roon (a change of rate within 0.2 s of it: "Music changes the clock").
    /// setClock's own rule — never two changes for one track within two seconds — asked ahead (see lateLossless, labelArrived).
    private func clockJustChanged(for track: SourceTrack) -> Bool {
        if let last = lastClockChange, last.id == track.id, Date().timeIntervalSince(last.at) < 2 { return true }
        return false
    }

    private func setClock(_ rate: Int, for track: SourceTrack, how: String, fromStart: Bool, evenIfThere: Bool = false) async {
        guard let arco = arcoDevice, let now = AudioDevices.sampleRate(of: arco) else { return }
        let target = AudioDevices.bestRate(Double(rate), of: arco)
        if target != Double(rate) {
            Log.note("clock: \(rate) Hz isn't offered by the Arco device (\(AudioDevices.availableRates(of: arco).map { String(Int($0)) }.joined(separator: ", "))) — \(Int(target)) instead")
        }
        // `evenIfThere`: the Music app set the device itself, but the track must still start over (see lateLossless).
        guard target != now || evenIfThere else { Log.note("clock: \(track.title) — \(rate) Hz (\(how)), Arco is there already"); return }
        // Never two changes for one track within two seconds: a reading that keeps changing mustn't make Music stumble.
        if let last = lastClockChange, last.id == track.id, Date().timeIntervalSince(last.at) < 2 { return }
        lastClockChange = (track.id, Date())
        let back = fromStart && music.position() < 3
        let playing = music.state == .playing
        Log.note("clock: \(track.title) — \(rate) Hz (\(how)): \(target == now ? "the Music app set Arco to it itself" : "Arco \(Int(now)) → \(Int(target)) Hz")\(back ? ", from the start" : "")")
        clockSwitchAt = Date()
        ownUntil = Date().addingTimeInterval(3)
        formats.quiet(for: 2.5)   // the queue the Music app sets up again now is about this track (see FormatLog)
        // Before the pause, which can take the Music app two seconds (17:08:39): from now on Roon gets nothing past the
        // track's start.
        if back { store?.restartTrackAtNewRate() }
        // This Mac, a real DAC (21 Oct 2026, René: "dat gaat niet altijd vlekkeloos" — a row of skips on the MacBook speakers):
        // the hardware takes 0.3–0.5 s to change rate, and the Music app then sets up its queue again and pauses itself once
        // more, in the first notes (Caring 21:36:29, Milam Bardo 21:36:50). Basso's way: change muted — the Music app plays
        // its first moment at volume 0 and stumbles in silence, then back to the start at its own volume.
        if isLocal, playing, back, target != now {
            await changeClockMuted(to: target, of: arco, for: track)
            return
        }
        if playing { music.pause() }
        if target != now { AudioDevices.setSampleRate(target, of: arco) }
        try? await Task.sleep(for: .milliseconds(250))
        if back { music.seekToStart() }
        guard playing else { return }
        music.play()
        // Does it play? (8 Oct 16:42, Wildwood Flower after autoplay: the Music app carried out the pause a second late and
        // swallowed the play right behind it — it stood paused at 0.36 s and Roon got a run without music.) Basso's way:
        // look, and press play again — up to three times.
        for attempt in 1...3 {
            try? await Task.sleep(for: .milliseconds(800))
            guard isOn, source === music, music.track?.id == track.id else { return }
            if music.isPlayingNow() { return }
            Log.note("clock: the Music app didn't play again — play (\(attempt))")
            music.play()
        }
    }

    /// This Mac: the change of clock with the Music app muted (see setClock).
    private func changeClockMuted(to target: Double, of dac: AudioDeviceID, for track: SourceTrack) async {
        let volume = music.volume() ?? 100
        music.setVolume(0)
        defer { music.setVolume(volume) }   // whatever happens, its own volume back (100 is bit-perfect)
        music.pause()
        AudioDevices.setSampleRate(target, of: dac)
        // The hardware first (up to 1.5 s), then the Music app's own stumble, muted: play, and let it settle 1.2 s.
        for _ in 0..<75 where AudioDevices.sampleRate(of: dac) != target { try? await Task.sleep(for: .milliseconds(20)) }
        music.seekToStart()
        music.play()
        try? await Task.sleep(for: .milliseconds(1200))
        guard isOn, source === music, music.track?.id == track.id else { return }
        music.pause()
        music.seekToStart()
        music.setVolume(volume)
        try? await Task.sleep(for: .milliseconds(80))
        music.play()
        Log.note("clock: \(track.title) — changed muted, back to the start at volume \(volume)")
        for attempt in 1...3 {
            try? await Task.sleep(for: .milliseconds(800))
            guard isOn, source === music, music.track?.id == track.id else { return }
            if music.isPlayingNow() { return }
            Log.note("clock: the Music app didn't play again — play (\(attempt))")
            music.play()
        }
    }

    /// Roon's supply: how far the stream is ahead of Roon. Roon plays a few seconds behind, and those seconds are what
    /// keeps it fed; at the edge of the stream it starves (it counts on, without sound).
    private static let supplyMs = 5000
    private var rateChangedAt = Date.distantPast
    /// When Arco itself began a change of clock (setClock). On Sequoia the device took the new rate 1.6 s after the order
    /// (Marco, 25 Oct 2026, 10:41:08.853 → 10:41:10.419): the Music app's pause came in between, wasn't taken for a change
    /// of clock, and went on to Roon — which then failed on the run (MediaError) and left 20 s of silence.
    private var clockSwitchAt = Date.distantPast
    /// A frozen run Roon is done with (it reached the end, stopped, or failed there): the run after it goes on at once.
    private var roonDoneRun: Int?
    /// A change of clock in the last few seconds, by the device's word or Arco's own order.
    private func clockChanging(around t: Date = Date()) -> Bool {
        abs(t.timeIntervalSince(rateChangedAt)) < 2 || (t.timeIntervalSince(clockSwitchAt) >= 0 && t.timeIntervalSince(clockSwitchAt) < 4)
    }
    /// The last time a Roon error got a second try.
    private var lastRetry = Date.distantPast

    /// Waits (at most eight seconds) until the stream is `supplyMs` ahead of where Roon is in the current run.
    private func waitForSupply() async {
        let until = Date().addingTimeInterval(8)
        while Date() < until, let status = store?.status {
            let roonAt = roonSlice == status.number ? roonPositionMs : 0
            if status.writtenMs - roonAt >= Self.supplyMs - 300 { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Another app plays: it becomes the source. The first one pauses (Arco's own doing), the device gets the new source's
    /// rate, and its track begins a new run at once.
    private func switchSource(to s: PlayerSource) {
        let old = source
        source = s
        Log.note("source: \(old.name) → \(s.name)")
        if old.state == .playing { ownUntil = Date().addingTimeInterval(3); old.pause() }
        if let rate = s.preferredRate, let arco = arcoDevice, AudioDevices.sampleRate(of: arco) != rate {
            AudioDevices.setSampleRate(rate, of: arco)
        } else if fixedNow, let arco = arcoDevice {
            AudioDevices.setSampleRate(AudioDevices.bestRate(Self.fixedRate, of: arco), of: arco)
        }
        switch phase {
        case .waitingForMusic:
            store?.setPerTrack(perTrackNow)
            Task { await startSession() }
        case .playing, .paused, .starting:
            store?.setPerTrack(perTrackNow)   // Spotify as one stream, Music per track (AR12)
            // What is left of it, not its whole length: the other app can go on halfway a track (AR18).
            if let track = s.track { store?.startTrack(.init(info: makeInfo(track), durationMs: Self.left(of: track, at: s.position())), newRun: true) }
            // Not a resume of the old run (16 Nov 2026, the KEF: a Spotify play during a Music pause — the renderer played its
            // buffer of the paused Music track first, as with a skip during a pause): the new run's own play replaces it.
            // The run began with newRun above, and a new run is played into the zone by itself (sliceStarted) — Roon or renderer.
            if phase == .paused {
                nieuweRunNaPauze = true
                Log.note("source: a new run follows the change of source — \(peer) not resumed on the old one")
                phase = .playing
                meter.hervat()
            }
        default:
            break
        }
    }

    /// The cover a moment later (0.4.0, René: "Roon krijgt nu artwork niet mee?"): at the change of track the Music app
    /// often hasn't loaded the new track's artwork yet ("Can't get raw data of artwork 1 of current track" — streamed and
    /// autoplay tracks above all), and Roon got the title without a cover. Asked again after 1.5 s and 4 s; found, it goes
    /// into the track's mark (Roon hasn't reached it yet) or to Roon at once (Roon shows the track already).
    /// Longer (22 Nov 2026, forum: "the grey placeholder disc for a long time" on streaming-only albums): the Music app shows the
    /// cover but loads it into the track later than 4 s — and after the second try Arco stopped asking. Now every 2 s after
    /// that, for half a minute, as long as the track plays.
    private func lateCover(_ track: SourceTrack) {
        Task { @MainActor [weak self] in
            var after = 0.0
            for wait in [1.5, 2.5] + Array(repeating: 2.0, count: 13) {
                try? await Task.sleep(for: .seconds(wait))
                after += wait
                guard let self, self.isOn, self.source.track?.id == track.id else { return }
                let info = self.makeInfo(track)
                guard self.lastInfoHadCover else { continue }
                if let i = self.marks.firstIndex(where: { Self.lines($0.info)?.title == track.title }) {
                    self.marks[i].info = info
                    Log.note("cover: \(track.title) — found after \(Int(after)) s, in the track's mark")
                } else if let run = self.store?.status?.number {
                    // The run this track is written in (a skip began a new one; Roon may still be in the previous).
                    Task { await self.session?.updateInfo(track: String(run), info: info) }
                    Log.note("cover: \(track.title) — found after \(Int(after)) s, sent to \(peer)")
                }
                return
            }
            if let self, self.source.track?.id == track.id { Log.note("cover: \(track.title) — the Music app has none after \(Int(after)) s") }
        }
    }

    /// The real length of the track that plays now, from the source a moment later.
    private func refreshLength(of id: String) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self, self.source.track?.id == id else { return }
            self.source.refresh()
            guard let t = self.source.track, t.id == id, t.durationMs > 0 else { return }
            let left = t.durationMs - Int(self.source.position() * 1000)
            self.store?.setRemaining(ms: left)
            Log.note("length: \(t.title) — \(t.durationMs / 1000) s, \(left / 1000) s left")
        }
    }

    // MARK: - A seek in Spotify (AR18, 24 Dec 2026)

    /// When the last fresh slice after a seek began: not one after the other while someone drags the slider.
    private var seekSliceAt = Date.distantPast

    /// How much longer (or shorter) the store thinks this track lasts than Spotify does, in seconds. Nil: nothing to compare now.
    /// `answered` is false when Spotify didn't answer.
    private func seekOffset() -> (off: Double, at: Double, answered: Bool)? {
        guard source === spotify, phase == .playing, spotify.state == .playing, session != nil, let track = spotify.track,
              track.durationMs > 0, let kept = store?.leftWhileWriting(title: track.title) else { return nil }
        guard let now = spotify.whereNow() else { return (0, 0, false) }
        guard now.id == track.id || !track.id.hasPrefix("spotify:") else { return nil }   // Spotify is on the next one already
        // At its end and back at the start: a repeat, not a seek (SpotifyWatcher.checkRepeat says so itself).
        if kept < 4, now.seconds < 5 { return nil }
        return (kept - (Double(track.durationMs) / 1000 - now.seconds), now.seconds, true)
    }

    /// Spotify says nothing Arco can count on when someone moves its slider, and Arco counted on from the old position: after a
    /// seek ahead the next natural change came "too early", was taken for a skip, and cost a stop and a fresh start (KEF, 16 Nov
    /// 2026: ~5 s of silence). So what the store has left of the track is held against what Spotify has left. More than three
    /// seconds apart, twice in a row (half a second between — not a reading halfway a change): a seek.
    /// - Runs (Roon): the rest of the track is set again, nothing else — the music goes on, the seek is heard after Roon's lag.
    /// - Per track (UPnP, OpenHome): the renderer has the old length already, so a fresh slice from here, as at a skip.
    /// False: Spotify doesn't answer.
    private func seekCheck() async -> Bool {
        guard let first = seekOffset() else { return true }
        guard first.answered else { return false }
        guard abs(first.off) > 3 else { return true }
        try? await Task.sleep(for: .milliseconds(500))
        guard let again = seekOffset() else { return true }
        guard again.answered else { return false }
        guard abs(again.off - first.off) < 1, let track = spotify.track, let store else { return true }
        let left = track.durationMs - Int(again.at * 1000)
        let what = String(format: "seek: %@ at %.1f s — %.1f s %@ than counted", track.title, again.at, abs(again.off), again.off > 0 ? "less left" : "more left")
        if !store.perTrack {
            store.setRemaining(ms: left)
            Log.note("\(what); the rest is \(left / 1000) s, the run goes on")
        } else {
            // Its last seconds: the next track is about to begin and brings its own slice.
            guard left > 5000, Date().timeIntervalSince(seekSliceAt) > 5 else { return true }
            seekSliceAt = Date()
            Log.note("\(what); a fresh slice of \(left / 1000) s from here")
            store.startTrack(.init(info: makeInfo(track), durationMs: left), newRun: true)
        }
        spotify.seeked()
        return true
    }

    // MARK: - Spotify as one stream (AR12, 24 Dec 2026)

    /// The renderers (by UDN, remembered) that get Spotify as one stream. Spotify names its next track only when it begins it; per
    /// track that late next is just too late for some renderers (the KEF, 16 Nov 2026: a tiny gap at every change). One stream has
    /// no seams at all — Spotify is always 44.1 kHz — but a renderer can't be told a new title halfway a stream: it keeps the
    /// first one, and its time runs on. So it is a choice, per track by default. The Music app stays per track.
    @Published private(set) var spotifyStream = Set(UserDefaults.standard.stringArray(forKey: "SpotifyOneStream") ?? [])

    /// Whether the menu offers it: UPnP AV with SetNext (OpenHome is per track always, a renderer without SetNext gets runs always).
    func offersSpotifyStream(_ r: UPnPRenderer) -> Bool {
        Self.spotifyEnabled && r.openHome == nil && !Self.runsOnly.contains(r.id)
            && NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.spotify.client") != nil
    }

    func setSpotifyStream(_ on: Bool, for r: UPnPRenderer) {
        guard spotifyStream.contains(r.id) != on else { return }
        if on { spotifyStream.insert(r.id) } else { spotifyStream.remove(r.id) }
        UserDefaults.standard.set(spotifyStream.sorted(), forKey: "SpotifyOneStream")
        Log.note("spotify: \(r.name) — \(on ? "as one stream" : "per track")")
        // Playing there now: on from here the new way, as at a skip.
        guard case .upnp(let now) = target, now.id == r.id, source === spotify, let store, let track = spotify.track else { return }
        switch phase {
        case .playing, .paused:
            store.setPerTrack(perTrackNow)
            store.startTrack(.init(info: makeInfo(track), durationMs: Self.left(of: track, at: spotify.position())), newRun: true)
            if phase == .paused { nieuweRunNaPauze = true }
        case .waitingForMusic:
            store.setPerTrack(perTrackNow)
        default: break   // starting: from the next start on
        }
    }

    /// A slice per track for the target and the source of now — or the runs: Roon, a renderer that refused SetNext, Spotify as one stream.
    private var perTrackNow: Bool {
        guard case .upnp(let r) = target else { return false }
        if r.openHome != nil { return true }
        return !Self.runsOnly.contains(r.id) && !(source === spotify && spotifyStream.contains(r.id))
    }

    // MARK: - Per track (UPnP, see Slices.swift)

    /// The image address of the last track information (per track: the declared next one borrows it until it plays).
    private var lastImageURL: String?
    /// Renderers that refused SetNext (by UDN, remembered): they get the runs.
    static var runsOnly: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "UPnPRunsOnly") ?? []) }
        set { UserDefaults.standard.set(newValue.sorted(), forKey: "UPnPRunsOnly") }
    }
    /// The slice the renderer was last given as its next.
    private var nextSent = 0

    /// The next track the Music app named: its slice, declared ahead, cut at its length from the Music app's log — and the
    /// drift of the current cut taken into it, so the cut after it falls on the track's boundary again (Basso's way).
    private func declareNext() {
        if source === spotify { return declareRepeat() }
        guard isUPnP, let store, store.perTrack, session != nil, source === music, let n = formats.next,
              let title = n.title, let ms = n.lengthMs, ms > 0, let playing = music.track, title != playing.title,
              store.writingTitle == playing.title else { return }
        if let q = store.queuedSlice, Self.lines(q.info)?.title == title { sendNext(); return }
        // The next track's artist, album and cover (René, 20:22: "juiste titel, maar oude art, artiest, album"): the Music
        // app's log names only its title and its album's id — Apple's public lookup gives the rest (at most 3 s, kept).
        guard declaring != title else { return }
        declaring = title
        Task { @MainActor [weak self] in
            let album = await Self.albumInfo(n.album)
            guard let self else { return }
            self.declaring = nil
            self.declareNext(n, title: title, ms: ms, album: album)
        }
    }
    private var declaring: String?
    private static var albums: [String: (artist: String, album: String, cover: Data?)] = [:]

    /// An album's artist, title and cover from Apple's public lookup (itunes.apple.com/lookup, no account).
    private static func albumInfo(_ id: String) async -> (artist: String, album: String, cover: Data?)? {
        if let known = albums[id] { return known }
        let country = Locale.current.region?.identifier.lowercased() ?? "us"
        guard !id.isEmpty, let url = URL(string: "https://itunes.apple.com/lookup?id=\(id)&country=\(country)") else { return nil }
        var request = URLRequest(url: url); request.timeoutInterval = 3
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let r = (json["results"] as? [[String: Any]])?.first,
              let artist = r["artistName"] as? String, let album = r["collectionName"] as? String else { return nil }
        var cover: Data?
        if let small = r["artworkUrl100"] as? String, let big = URL(string: small.replacingOccurrences(of: "100x100bb", with: "600x600bb")) {
            var c = URLRequest(url: big); c.timeoutInterval = 3
            cover = try? await URLSession.shared.data(for: c).0
        }
        let found = (artist, album, cover)
        albums[id] = found
        return found
    }

    private func declareNext(_ n: FormatLog.Next, title: String, ms: Int, album: (artist: String, album: String, cover: Data?)?) {
        guard isUPnP, let store, store.perTrack, session != nil, let playing = music.track, title != playing.title,
              store.writingTitle == playing.title else { return }
        if let q = store.queuedSlice, Self.lines(q.info)?.title == title { sendNext(); return }
        let rate = Double(formats.label(for: title)?.rate ?? n.rate ?? Int(capture.rate))
        // The slice being written ends `drift` seconds before the Music app's track does: the next one takes that much more.
        var drift = 0.0
        if playing.durationMs > 0, let left = store.writingLeft {
            drift = max(-2, min(2, (Double(playing.durationMs) / 1000 - music.position()) - left))
        }
        let frames = Int(max(1, Double(ms) / 1000 + drift) * rate)
        var image = lastImageURL
        if let cover = album?.cover, let address {
            coverNumber += 1
            let key = "\(Self.coverRun)-\(coverNumber).jpg"
            server.addCover(cover, type: "image/jpeg", key: key)
            image = "http://\(address):\(server.port)/cover/\(key)"
        }
        let info = AudioInputSession.info(title: title, artist: album?.artist ?? playing.artist, album: album?.album ?? playing.album, imageURL: image)
        guard let s = store.declare(.init(info: info, durationMs: ms), rate: rate, frames: frames) else { return }
        Log.note(String(format: "next: slice %d declared — %@, %d Hz, %d s, cut %+.2f s", s.number, title, Int(rate), ms / 1000, drift))
        sendNext()
    }

    /// Spotify names no next track. On repeat, once this track played again (repeat-one, most likely — its `repeating` doesn't
    /// tell one from all), the same track is declared ahead as its own next: gapless from the second time on. A different
    /// track after all is simply a change the declared slice didn't fit (a short gap, as without it).
    private func declareRepeat() {
        guard isUPnP, let store, store.perTrack, session != nil, spotify.looped, let t = spotify.track, t.durationMs > 0,
              store.writingTitle == t.title, store.queuedSlice == nil, spotify.repeating else { return }
        // The drift of the current cut taken into the next one, so the cut after it falls on the wrap again (see declareNext).
        var drift = 0.0
        if let left = store.writingLeft {
            drift = max(-2, min(2, (Double(t.durationMs) / 1000 - spotify.position()) - left))
        }
        let rate = spotify.preferredRate ?? capture.rate
        guard let s = store.declare(.init(info: makeInfo(t), durationMs: t.durationMs), rate: rate,
                                    frames: Int(max(1, Double(t.durationMs) / 1000 + drift) * rate)) else { return }
        Log.note(String(format: "next: slice %d declared — %@ again (repeat), %d s, cut %+.2f s", s.number, t.title, t.durationMs / 1000, drift))
        sendNext()
    }

    /// The declared slice to the renderer as its next — once it plays the slice before it (an earlier SetNext would make it
    /// skip the one in between).
    private func sendNext() {
        // Always the slice right after the one the renderer plays (11 Nov 2026, a tester's Linn, b4): this took the last DECLARED
        // slice first — when the track after the next was declared within the second after the Music app moved on (Apple's
        // album lookup is quick), that was N+1, the check below refused it, and slice N never went into the Linn's playlist; the
        // Linn reached the end with nothing after it and stayed in Buffering. Six times in one log, every time under the second.
        guard let store, let q = store.slice(after: roonSlice), q.number > nextSent, q.declared,
              let s = session, let address else { return }
        // OpenHome (9 Nov 2026, a tester's Linn): the renderer fetches the next track in its playlist at once, to play gapless —
        // inserted four minutes before the Music app got there, the Linn waited on an empty slice, gave up, and stayed in
        // Buffering at the change. So only once the slice has sound; Arco still runs seconds ahead.
        if case .upnp(let r) = target, r.openHome != nil, q.written == 0 { return }
        nextSent = q.number
        let url = "http://\(address):\(server.port)\(q.path)"
        Task { @MainActor in
            let ok = await s.setNext(track: String(q.number), url: url, info: q.info, after: nil)
            if ok { self.ingevoegdTot = max(self.ingevoegdTot, q.number) }
            Log.note("next: slice \(q.number) (\(Self.lines(q.info)?.title ?? "?")) set as the renderer's next\(ok ? "" : " — refused")")
            // Refused: this renderer gets the runs from its next start on (remembered); this session goes on slice by slice,
            // each one played when the renderer stopped at the end of the one before (a short gap).
            if !ok, case .upnp(let r) = self.target, r.openHome == nil, !Self.runsOnly.contains(r.id) {
                Self.runsOnly.insert(r.id)
                Log.note("upnp: \(r.name) refuses SetNext — from its next start on the runs (one stream per rate)")
            }
        }
    }

    /// OpenHome (9 Nov 2026, a tester's Linn): at the end of a finished slice the Linn asked for more, again and again, instead of
    /// going on to the next one in its playlist — and played it at once when Next was pressed in its own app. So Arco presses it:
    /// once per slice, only when the slice that plays is done and the next one is in the renderer's playlist.
    private var geduwdNa = 0
    /// The highest slice the renderer confirmed in its playlist (Insert answered): Next only once it is really there (b4 pressed it
    /// 6 ms before the Insert came back — it went well, by luck).
    private var ingevoegdTot = 0
    private func vanEindGevraagd(_ n: Int) {
        guard case .upnp(let r) = target, r.openHome != nil, n == roonSlice, n > geduwdNa,
              let volgende = store?.slice(after: n), ingevoegdTot >= volgende.number, let s = session else { return }
        geduwdNa = n
        Log.note("openhome: \(r.name) asks for more at the end of slice \(n) — Next, on to slice \(volgende.number)")
        s.control("next")
    }

    /// The renderer moved on to slice `n` (per track): its title in the menu, older slices gone, the next one set.
    private func movedOn(to n: Int) {
        guard store?.perTrack == true else { return }
        nowPlaying = store?.info(of: n).flatMap { Self.lines($0) }
        store?.forget(before: n)
        Log.note("renderer: slice \(n) — \(nowPlaying?.title ?? "?")")
        declareNext()
        sendNext()
    }

    /// A slice filled with nothing declared after it while Spotify still plays the same track: its length was off (a seek
    /// back, or a wrong position at the start). Spotify names no next track, so without this the renderer stopped and the
    /// music waited in the overflow until the next one (3 Nov 2026, 17:03:30: 23 s of silence on the Klimax). The rest of
    /// the track becomes the slice after the last — the renderer plays it when it gets there.
    private func overflowed() {
        guard source === spotify, phase == .playing, source.state == .playing, let store, let track = source.track,
              track.durationMs > 0 else { return }
        // Near its start or its end: Spotify went on (the next track, or the same one again) and its word comes by itself —
        // 3 Nov 2026, 17:33:51: at a repeat Spotify was at 0 s already, and the rest of the track was taken as 190 s.
        let at = source.position()
        let left = track.durationMs - Int(at * 1000)
        guard at > 3, left > 2000 else { return }
        Log.note("spotify: \(track.title) goes on past its slice — \(left / 1000) s left, a slice after the last")
        store.startTrack(.init(info: makeInfo(track), durationMs: left), newRun: false)
    }

    /// Spotify names no next track, but its new one begins seconds before the renderer gets there (it plays 6–8 s behind,
    /// 3 Nov 2026 on the Klimax): set as the renderer's next now, the slice is gone on in by itself — gapless, instead of a
    /// stop at the end of the slice before it and a new start (0.5–3 s of silence at every change). Only while the end of
    /// the slice before it is still held back (Slice.holdTail): a next set after the renderer had all of it, the Klimax
    /// played after a second of Buffering, or not at all (it played the slice it had again). False: not in time.
    private func setLateNext(_ slice: SliceStore.Slice, url: String, on s: Output) async -> Bool {
        guard !s.isStarved, nextSent < slice.number, store?.isCurrent(slice) == true,
              let before = slice.follows?.number, store?.keepTail(before) == true else { return false }
        let was = nextSent
        nextSent = slice.number   // from now on a stop of the renderer plays it at once (see .stopped)
        // After the slice before it, which may be a next itself still (OpenHome takes that; UPnP AV doesn't, and refuses).
        guard await s.setNext(track: String(slice.number), url: url, info: slice.info, after: String(before)) else { nextSent = was; return false }
        Log.note("next: slice \(slice.number) (\(Self.lines(slice.info)?.title ?? "?")) set as the renderer's next — after it began")
        return true
    }

    /// A slice to the renderer at once (it stopped with nothing after it).
    private func playNow(_ slice: SliceStore.Slice, why: String) {
        guard let s = session, let address else { return }
        let url = "http://\(address):\(server.port)\(slice.path)"
        Log.note("play slice \(slice.number) at once — \(why)")
        Task { @MainActor in
            let answer = await s.play(track: String(slice.number), url: url, info: slice.info)
            guard self.session === s else { return }
            if answer == "Playing" { self.roonSlice = slice.number; self.roonPositionMs = 0; self.roonTimeAt = Date(); self.nextSent = slice.number; self.movedOn(to: slice.number) }
            Log.note("play slice \(slice.number): the renderer answered \(answer)")
            if answer != "Playing", self.isUPnP { self.fail("\(s.name) didn't play the next track") }
        }
    }

    /// Title and artist from Roon's track information.
    private static func lines(_ info: JSON) -> (title: String, artist: String)? {
        guard let two = info["two_line"] as? JSON, let title = two["line1"] as? String else { return nil }
        return (title, two["line2"] as? String ?? "")
    }

    private func roonControl(_ control: String) {
        guard let session else { return }
        ownUntil = Date().addingTimeInterval(3)
        if control == "play" { ownPlayUntil = ownUntil }
        session.control(control)
    }

    // MARK: - The audio thread

    /// The store the capture thread writes to — the audio thread never touches the bridge itself.
    private let storeHolder = StoreHolder()
    final class StoreHolder: @unchecked Sendable {
        private let lock = NSLock()
        private var store: SliceStore?
        func set(_ s: SliceStore?) { lock.lock(); store = s; lock.unlock() }
        func write(_ pcm: Data, _ frames: Int, _ firstSound: Int?, rate: Double) {
            lock.lock(); let s = store; lock.unlock()
            s?.write(pcm, frames: frames, firstSound: firstSound, rate: rate)
        }
    }

    // MARK: - The system output

    private func restoreOutput() {
        guard let arco = AudioDevices.arco, AudioDevices.defaultOutput == arco else { return }
        let remembered = UserDefaults.standard.string(forKey: Self.previousOutputKey).flatMap(AudioDevices.device(uid:))
        if let back = remembered ?? AudioDevices.builtInOutput {
            AudioDevices.setDefaultOutput(back)
            Log.note("output: back to \(AudioDevices.uid(of: back) ?? "?")\(remembered == nil ? " (the Mac's own — no previous output known)" : "")")
        }
    }
}
