import Foundation
import SwiftUI
import CoreMedia

struct DetectionBox: Identifiable {
    let id = UUID()
    let x, y, w, h: Double
    let confidence: Double
}

/// Drives one live-view session:
///
/// 1. TLS to the command server from the device-list config, `app-login`.
/// 2. `preview-finish` (clears a stale viewer slot) then `wakeup` for the camera.
/// 3. The wakeup reply carries the session `pk`, relay `ip` and UDP ports.
/// 4. UDP to `ip:video_port`: XOR-wrapped `sync` every 2 s (NAT punch);
///    `rdsession-heartbeat` to `ip:speak_port` every 1 s.
/// 5. Incoming RTP → AES-CBC decrypt (key = IV = pk) → frame reassembly →
///    hardware decode on an AVSampleBufferDisplayLayer.
/// 6. Keepalives: `heartbeat` every 20 s, `ping` every 10 s; `preview-finish` on stop.
@MainActor
final class LiveSession: ObservableObject {
    enum Phase: Equatable {
        case idle, connecting, waking, waitingForVideo, streaming
        case failed(String)

        var label: String {
            switch self {
            case .idle: return "Idle"
            case .connecting: return "Connecting to server…"
            case .waking: return "Waking camera…"
            case .waitingForVideo: return "Waking camera… a sleeping camera can take 10–20 seconds"
            case .streaming: return "Live"
            case .failed(let m): return "Failed: \(m)"
            }
        }
    }

    struct Stats {
        var cmdMessages = 0
        var udpPackets = 0
        var udpBytes = 0
        var rtpPackets = 0
        var controlPackets = 0
        var unknownPackets = 0
        var framesComplete = 0
        var framesDropped = 0
        var framesShown = 0
        var codec = "–"
        var payloadTypes: [Int: Int] = [:]
        var decoderError: String?
    }

    struct UntrustedCert: Identifiable {
        let host: String
        let sha256: String
        var id: String { host + sha256 }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var stats = Stats()
    @Published private(set) var logLines: [String] = []
    @Published var untrustedCert: UntrustedCert?
    /// Last values the camera reported (nil = not reported yet).
    @Published private(set) var irLed: Int?
    @Published private(set) var ledMode: Int?
    @Published private(set) var isNight: Bool?
    @Published private(set) var battery: Int?
    @Published private(set) var rssi: Int?
    @Published private(set) var recordingStarted: Date?
    @Published private(set) var cmdReady = false
    @Published private(set) var boxes: [DetectionBox] = []
    @Published private(set) var boxSpace = CMVideoDimensions(width: 0, height: 0)
    @Published private(set) var isRecording = false
    @Published private(set) var recordedFrames = 0
    @Published var lastRecording: URL?
    /// Every property the camera has reported over the command server.
    @Published private(set) var reported: [String: Any] = [:]
    private var boxClearTask: Task<Void, Never>?

    let device: Device
    let renderer = LiveVideoRenderer()
    let logFile: URL

    private var appSn = ""
    private var username = ""
    private var cmd: CmdServerConnection?
    private var tasks: [Task<Void, Never>] = []
    private var heartbeatSeq = 0
    private var gotWakeReply = false
    private var gotFastStreaming = false
    private var gotPreviewStart = false
    /// The server reported the camera changing state (e.g. mode 3 → 8 → 2) after our wakeup.
    private var cameraStirring = false
    private var lastRtpCount = 0
    private var stallSeconds = 0
    private var restarts = 0
    private var lastClient: AiwitClient?
    private var lastEmail = ""
    private var currentHost = ""
    private var currentPort: UInt16 = 0
    private var firstHost = ""
    private var redirected = false
    private var wakeAttempts = 0
    private var firstPort: UInt16 = 0
    private var serverPorts: [UInt16] = []
    private var redirectQueue: [(String, UInt16)] = []
    private var commandIP: String?

    private let pipeline: VideoPipeline

    init(device: Device) {
        self.device = device
        let dir = AppPrefs.liveDir
        logFile = dir.appendingPathComponent("live-log.txt")
        pipeline = VideoPipeline(renderer: renderer, captureDir: dir)
        pipeline.onBoxes = { [weak self] boxes, dims in
            Task { @MainActor in self?.showBoxes(boxes, dims) }
        }
    }

    private func showBoxes(_ b: [DetectionBox], _ dims: CMVideoDimensions) {
        boxes = b
        boxSpace = dims
        boxClearTask?.cancel()
        boxClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if !Task.isCancelled { self?.boxes = [] }
        }
    }

    // MARK: Recording

    func toggleRecording() {
        if isRecording {
            isRecording = false
            recordingStarted = nil
            pipeline.stopRecording { [weak self] url, error in
                Task { @MainActor in
                    guard let self else { return }
                    if let url {
                        self.lastRecording = url
                        self.log("Saved recording \(url.lastPathComponent)")
                    } else {
                        self.log("Recording not saved: \(error ?? "unknown error")")
                    }
                }
            }
        } else {
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Recordings", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let f = DateFormatter()
            f.dateFormat = "yyyyMMdd-HHmmss"
            let url = dir.appendingPathComponent("\(device.displayName)-\(f.string(from: Date())).mp4"
                .replacingOccurrences(of: "/", with: "-"))
            pipeline.startRecording(to: url)
            isRecording = true
            recordingStarted = Date()
            recordedFrames = 0
            log("Recording to \(url.lastPathComponent) (starts at next key frame)")
        }
    }

    // MARK: Control

    func start(client: AiwitClient, email: String, isRestart: Bool = false) async {
        if !isRestart { restarts = 0 }
        stop(sendFinish: isRestart)
        if isRestart { try? await Task.sleep(nanoseconds: 1_000_000_000) }
        phase = .connecting
        stats = Stats()
        if !isRestart {
            logLines = []
            if AppPrefs.debugLog { try? Data().write(to: logFile) }
        }
        renderer.reset()
        gotWakeReply = false
        gotFastStreaming = false
        gotPreviewStart = false
        cameraStirring = false
        lastRtpCount = 0
        stallSeconds = 0
        lastClient = client
        lastEmail = email
        redirected = false
        wakeAttempts = 0
        commandIP = nil

        appSn = client.appSn
        username = email
        log("SnoopBell live view — device \(device.deviceSn)")

        var config = await client.config
        if config == nil {
            log("No server map cached; refreshing device list…")
            _ = try? await client.listDevices()
            config = await client.config
        }
        guard let server = config?.cmdServers.first(where: { !$0.ip.isEmpty }) else {
            fail("The device list didn't include a command server (cmd_servers).")
            return
        }
        let port = server.tlsPort > 0 ? server.tlsPort : (server.sslPort > 0 ? server.sslPort : server.port)
        log("Command server \(server.ip): tls_port=\(server.tlsPort) ssl_port=\(server.sslPort) port=\(server.port) → using \(port)")
        if let pin = CertPins.pinned(host: server.ip) { log("Pinned certificate for \(server.ip): \(pin.prefix(23))…") }

        firstHost = server.ip
        firstPort = UInt16(clamping: port)
        serverPorts = [server.tlsPort, server.sslPort].filter { $0 > 0 }.map { UInt16(clamping: $0) }
        if serverPorts.isEmpty { serverPorts = [firstPort] }
        redirectQueue = []
        connect(host: server.ip, port: firstPort)
    }

    private func connect(host: String, port: UInt16) {
        currentHost = host
        currentPort = port
        let alsoAccept = host == firstHost ? nil : CertPins.pinned(host: firstHost)
        let conn = CmdServerConnection(host: host, port: port, alsoAccept: alsoAccept)
        conn.onEvent = { [weak self, weak conn] event in
            Task { @MainActor in
                guard let self, let conn, self.cmd === conn else { return }   // ignore old connections
                self.handle(event)
            }
        }
        cmd = conn
        conn.start()
    }

    /// The login reply's `command_ip` names the server that holds this
    /// account's cameras; move there (same port) before waking.
    private func redirect(to host: String) {
        redirected = true
        log("Login reply names command_ip \(host); trying it on ports \(serverPorts.map(String.init).joined(separator: ", "))")
        redirectQueue = serverPorts.map { (host, $0) }
        tryNextRedirect()
    }

    /// Tries the next candidate; when none are left, goes back to the first
    /// server and wakes the camera there.
    private func tryNextRedirect() {
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        let old = cmd
        cmd = nil
        old?.cancel()
        phase = .connecting
        if redirectQueue.isEmpty {
            log("command_ip unreachable; back to \(firstHost) and waking there")
            connect(host: firstHost, port: firstPort)
        } else {
            let (host, port) = redirectQueue.removeFirst()
            connect(host: host, port: port)
        }
    }

    func stop(sendFinish: Bool = true) {
        if isRecording { toggleRecording() }
        if sendFinish, let cmd, phase != .idle {
            send(["cmd": "preview-finish", "udid": appSn, "peer": device.deviceSn])
            let c = cmd
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { c.cancel() }
        } else {
            cmd?.cancel()
        }
        cmd = nil
        cmdReady = false
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        pipeline.stop()
        if case .failed = phase {} else { phase = .idle }
    }

    func trustAndRetry(_ cert: UntrustedCert, client: AiwitClient, email: String) async {
        CertPins.pin(host: cert.host, sha256: cert.sha256)
        log("Pinned \(cert.host) certificate \(cert.sha256)")
        untrustedCert = nil
        await start(client: client, email: email)
    }

    // MARK: Command server

    private func handle(_ event: CmdServerConnection.Event) {
        switch event {
        case .ready:
            cmdReady = true
            log("TLS connected to \(currentHost):\(currentPort)")
            send([
                "cmd": "app-login",
                "udid": appSn,
                "username": username,
                "pushToken": "",
                "lang": "en",
                "platform_id": 1,
                "AppName": "aiwit",
                "k": LiveConst.sign(udid: appSn, cmd: "app-login"),
            ])
            repeating(every: 20) { [weak self] in
                guard let self else { return }
                self.heartbeatSeq += 1
                self.send(["cmd": "heartbeat", "udid": self.appSn, "sn": self.heartbeatSeq], quiet: true)
            }
            // Fall back to waking even if the login reply is unrecognised.
            after(3) { [weak self] in
                guard let self, self.phase == .connecting else { return }
                self.log("No app-login reply recognised after 3 s; waking anyway")
                self.beginWake()
            }

        case let .message(obj, raw):
            stats.cmdMessages += 1
            handleMessage(obj, raw: raw)

        case let .untrusted(host, sha256):
            log("Server certificate for \(host) is not trusted by iOS. SHA-256 \(sha256)")
            untrustedCert = UntrustedCert(host: host, sha256: sha256)
            fail("Server certificate not trusted")

        case .failed(let msg):
            log("Command server error (\(currentHost):\(currentPort)): \(msg)")
            if redirected, currentHost != firstHost, phase == .connecting {
                tryNextRedirect()
            } else if phase != .idle {
                fail(msg)
            }

        case .closed:
            cmdReady = false
            log("Command server connection closed")
        }
    }

    private func handleMessage(_ obj: [String: Any], raw: String) {
        let name = obj["cmd"] as? String ?? "?"
        updateLightState(from: obj)
        if name != "heartbeat" { log("RX \(Self.redact(raw))") }
        let errNo = Self.int(obj["err_no"])

        if (name == "device-state" || name == "device-heartbeat"), gotWakeReply {
            let st = Self.int(obj["state"]) ?? -1, mode = Self.int(obj["mode"]) ?? -1
            if !(st == 2 && mode == 3), !cameraStirring {
                cameraStirring = true
                log("Camera is starting up (state \(st), mode \(mode))")
            }
        }

        switch name {
        case "app-login":
            if let devices = obj["devices"] as? [[String: Any]] {
                for d in devices {
                    log("Server reports \(d["udid"] as? String ?? "?"): state=\(Self.int(d["state"]) ?? -1) mode=\(Self.int(d["mode"]) ?? -1)")
                }
            }
            if let ip = obj["command_ip"] as? String, !ip.isEmpty, ip != currentHost {
                commandIP = ip   // only used if waking fails here
            }
            if errNo == nil || errNo == 0 {
                beginWake()
            } else {
                fail("app-login rejected (err_no \(errNo ?? -1))")
            }

        case "wakeup":
            if let errNo, errNo != 0 {
                wakeAttempts += 1
                if wakeAttempts == 4, !redirected, let ip = commandIP {
                    redirect(to: ip)
                    return
                }
                guard wakeAttempts < 20 else {
                    fail("Camera not reachable via \(currentHost) (\(obj["err_txt"] as? String ?? "err_no \(errNo)"))")
                    return
                }
                log("wakeup err_no \(errNo); retrying in 3 s (\(wakeAttempts)/19)")
                if wakeAttempts % 5 == 1 { send(["cmd": "devices-state", "udid": appSn]) }
                after(3) { [weak self] in
                    guard let self, self.cmd != nil, !self.gotWakeReply else { return }
                    self.send(["cmd": "wakeup", "udid": self.appSn, "peer": self.device.deviceSn])
                }
                return
            }
            applySessionParams(obj)
            if !gotWakeReply {
                gotWakeReply = true
                send(["cmd": "devices-state", "udid": appSn])
                // A sleeping battery camera can take 10–20 s to come up; keep
                // nudging it (as the vendor app does) until it announces itself.
                // Never nudge once the camera is visibly starting: a wakeup that
                // crosses its start-up restarts the stream and it then stalls.
                var nudges = 0
                repeating(every: 8) { [weak self] in
                    guard let self, self.cmd != nil else { return }
                    guard !self.gotPreviewStart, !self.gotFastStreaming, !self.cameraStirring,
                          self.stats.rtpPackets == 0 else { return }
                    nudges += 1
                    if nudges > 6 {
                        self.fail("Camera didn't wake within about 50 seconds")
                        return
                    }
                    self.log("Camera not up yet; re-sending wakeup (\(nudges))")
                    self.send(["cmd": "wakeup", "udid": self.appSn, "peer": self.device.deviceSn])
                }
                repeating(every: 10) { [weak self] in
                    guard let self else { return }
                    self.send(["cmd": "ping", "udid": self.appSn, "username": self.username,
                               "peer": self.device.deviceSn], quiet: true)
                }
            }

        case "preview-start":
            gotPreviewStart = true
            log("Camera is awake (\(obj["wakeup_type"] as? String ?? "?"))")
            applySessionParams(obj)

        case "fast-streaming":
            gotFastStreaming = true
            applySessionParams(obj)
            log("Server says the camera is streaming")

        default:
            break
        }
    }

    private func beginWake() {
        guard phase == .connecting else { return }
        phase = .waking
        send(["cmd": "preview-finish", "udid": appSn, "peer": device.deviceSn])
        after(0.3) { [weak self] in
            guard let self, self.cmd != nil else { return }
            self.send(["cmd": "wakeup", "udid": self.appSn, "peer": self.device.deviceSn])
        }
    }

    /// Picks up pk / relay ip / ports from wakeup, preview-start or fast-streaming.
    private func applySessionParams(_ obj: [String: Any]) {
        let pk = obj["pk"] as? String
        let ip = obj["ip"] as? String
        let videoPort = Self.int(obj["video_port"]) ?? 0
        let speakPort = Self.int(obj["speak_port"]) ?? 0
        if let pk, !pk.isEmpty { pipeline.setKey(pk) }
        guard let ip, !ip.isEmpty, videoPort > 0 else { return }
        if pipeline.isRunning { return }
        log("Relay \(ip) video_port=\(videoPort) speak_port=\(speakPort) audio_port=\(Self.int(obj["audio_port"]) ?? 0) pk=\(pk?.prefix(4) ?? "")…")
        phase = .waitingForVideo
        let started = pipeline.start(host: ip, videoPort: UInt16(clamping: videoPort),
                                     speakPort: UInt16(clamping: speakPort),
                                     udid: appSn, peer: device.deviceSn,
                                     log: { [weak self] line in Task { @MainActor in self?.log(line) } })
        if !started { fail("Couldn't open UDP socket to \(ip)") ; return }

        // Refresh the UI from the pipeline once a second.
        repeating(every: 1) { [weak self] in
            guard let self else { return }
            let s = self.pipeline.snapshot()
            var st = self.stats
            st.udpPackets = s.udpPackets
            st.udpBytes = s.udpBytes
            st.rtpPackets = s.rtpPackets
            st.controlPackets = s.controlPackets
            st.unknownPackets = s.unknownPackets
            st.framesComplete = s.framesComplete
            st.framesDropped = s.framesDropped
            st.framesShown = s.framesShown
            st.codec = s.codec
            st.payloadTypes = s.payloadTypes
            st.decoderError = s.decoderError ?? self.renderer.layerError
            self.stats = st
            if self.isRecording { self.recordedFrames = self.pipeline.recordedFrames }
            self.checkForStall(rtp: s.rtpPackets)
            if s.framesShown > 0, self.phase == .waitingForVideo { self.phase = .streaming }
        }
    }

    // MARK: Lights

    /// IR night-vision LEDs: 1 = on, 0 = off.
    func setIRLed(_ on: Bool) {
        setProperties(["ir_led": on ? 1 : 0])
        irLed = on ? 1 : 0
    }

    /// Visible LED: 0 = off; the vendor app uses 10 / 40 / 60 for low / medium / high.
    func setLedMode(_ value: Int) {
        setProperties(["led_mode": value])
        ledMode = value
    }

    /// Like the vendor's settings page: stored by the server and applied now.
    func saveProperties(_ properties: [String: Any]) {
        guard cmd != nil else { return }
        send(["cmd": "save-property", "udid": appSn, "peer": device.deviceSn, "properties": properties])
        setProperties(properties)
        reported.merge(properties) { _, new in new }
        if let v = Self.int(properties["ir_led"]) { irLed = v }
        if let v = Self.int(properties["led_mode"]) { ledMode = v }
    }

    func setProperties(_ properties: [String: Any]) {
        guard cmd != nil else { log("Not connected; can't set \(properties)"); return }
        send(["cmd": "set-property", "udid": appSn, "peer": device.deviceSn, "properties": properties])
    }

    private func updateLightState(from obj: [String: Any]) {
        for key in ["properties", "info", "content"] {
            guard let dict = obj[key] as? [String: Any] else { continue }
            if key == "properties" { reported.merge(dict) { _, new in new } }
            if let v = Self.int(dict["ir_led"]) { irLed = v }
            if let v = Self.int(dict["led_mode"]) { ledMode = v }
            if let v = Self.int(dict["led_day_night"]) { isNight = v != 0 }
            if let v = Self.int(dict["battery_level"]) { battery = v }
            if let v = Self.int(dict["rssi"]) { rssi = v }
        }
    }

    /// If video started and then stops for 6 s, start a fresh session (twice at most).
    private func checkForStall(rtp: Int) {
        if rtp == 0 || rtp != lastRtpCount {
            lastRtpCount = rtp
            stallSeconds = 0
            return
        }
        stallSeconds += 1
        guard stallSeconds >= 6, let client = lastClient else { return }
        stallSeconds = 0
        guard restarts < 2 else {
            fail("Video stopped and didn't recover")
            return
        }
        restarts += 1
        log("Video stalled after \(rtp) packets; restarting session (\(restarts)/2)")
        let email = lastEmail
        Task { await self.start(client: client, email: email, isRestart: true) }
    }

    // MARK: Helpers

    private func send(_ obj: [String: Any], quiet: Bool = false) {
        guard let cmd else { return }
        cmd.send(obj)
        if !quiet, let data = try? JSONSerialization.data(withJSONObject: obj) {
            log("TX \(Self.redact(String(decoding: data, as: UTF8.self)))")
        }
    }

    private func fail(_ message: String) {
        phase = .failed(message)
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        pipeline.stop()
        cmd?.cancel()
        cmd = nil
    }

    private func repeating(every seconds: Double, _ body: @escaping @MainActor () -> Void) {
        tasks.append(Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if Task.isCancelled { break }
                body()
            }
        })
    }

    private func after(_ seconds: Double, _ body: @escaping @MainActor () -> Void) {
        tasks.append(Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if !Task.isCancelled { body() }
        })
    }

    func log(_ line: String) {
        let stamp = Self.timeFormatter.string(from: Date())
        let entry = "\(stamp) \(line)"
        logLines.append(entry)
        if logLines.count > 500 { logLines.removeFirst(logLines.count - 500) }
        guard AppPrefs.debugLog else { return }
        if !FileManager.default.fileExists(atPath: logFile.path) {
            try? FileManager.default.createDirectory(at: logFile.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: logFile.path, contents: nil)
        }
        if let h = try? FileHandle(forWritingTo: logFile) {
            h.seekToEndOfFile()
            h.write(Data((entry + "\n").utf8))
            try? h.close()
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static func int(_ any: Any?) -> Int? {
        if let i = any as? Int { return i }
        if let s = any as? String { return Int(s) }
        if let d = any as? Double { return Int(d) }
        return nil
    }

    /// Hides the account email in logs that may get shared.
    static func redact(_ s: String) -> String {
        s.replacingOccurrences(of: #""username"\s*:\s*("[^"]*"|\[[^\]]*\])"#, with: #""username":"…""#,
                               options: .regularExpression)
    }
}

/// UDP relay + decryption + frame assembly, all on one background queue.
final class VideoPipeline {
    struct Snapshot {
        var udpPackets = 0, udpBytes = 0, rtpPackets = 0, controlPackets = 0, unknownPackets = 0
        var framesComplete = 0, framesDropped = 0, framesShown = 0
        var codec = "–"
        var payloadTypes: [Int: Int] = [:]
        var decoderError: String?
    }

    private let queue = DispatchQueue(label: "snoopbell.video")
    private let renderer: LiveVideoRenderer
    private let captureDir: URL

    private var video: UDPSocket?
    private var speak: UDPSocket?
    private var timer: DispatchSourceTimer?
    private var key: [UInt8] = []
    private var udid = ""
    private var peer = ""
    private var assembler = RTPFrameAssembler()
    private var stats = Snapshot()
    private var log: ((String) -> Void)?
    private var capture: FileHandle?
    private var capturedFrames = 0
    private var tick = 0
    private var running = false
    private var recorder: LiveRecorder?
    private var boxPackets = 0

    /// Called on the pipeline queue with detection boxes (pt 95 nn_info).
    var onBoxes: (([DetectionBox], CMVideoDimensions) -> Void)?

    init(renderer: LiveVideoRenderer, captureDir: URL) {
        self.renderer = renderer
        self.captureDir = captureDir
    }

    var isRunning: Bool { queue.sync { running } }

    func setKey(_ pk: String) {
        queue.async { self.key = Array(pk.utf8) }
    }

    func snapshot() -> Snapshot {
        queue.sync {
            var s = stats
            s.framesComplete = assembler.completed
            s.framesDropped = assembler.dropped
            s.framesShown = renderer.framesEnqueued
            s.codec = renderer.codec?.rawValue ?? "–"
            s.decoderError = renderer.lastError
            return s
        }
    }

    func start(host: String, videoPort: UInt16, speakPort: UInt16,
               udid: String, peer: String, log: @escaping (String) -> Void) -> Bool {
        queue.sync {
            guard !running else { return true }
            self.udid = udid
            self.peer = peer
            self.log = log
            self.stats = Snapshot()
            self.assembler = RTPFrameAssembler()
            self.capturedFrames = 0

            guard let v = UDPSocket(host: host, port: videoPort, queue: queue) else { return false }
            v.onPacket = { [weak self] data in self?.handleDatagram(data) }
            video = v
            if speakPort > 0, let s = UDPSocket(host: host, port: speakPort, queue: queue) {
                s.onPacket = { [weak self] data in self?.handleSpeakDatagram(data) }
                speak = s
            }
            log("UDP video socket local port \(v.localPort)" + (speak.map { ", speak socket \($0.localPort)" } ?? ""))

            if AppPrefs.debugLog {
                try? FileManager.default.createDirectory(at: captureDir, withIntermediateDirectories: true)
                let path = captureDir.appendingPathComponent("capture-\(Int(Date().timeIntervalSince1970)).bin")
                FileManager.default.createFile(atPath: path.path, contents: nil)
                capture = try? FileHandle(forWritingTo: path)
            }

            running = true
            sendSync()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 1, repeating: 1)
            t.setEventHandler { [weak self] in self?.onTick() }
            t.resume()
            timer = t
            return true
        }
    }

    func stop() {
        queue.async {
            if let r = self.recorder { self.recorder = nil; r.finish { _, _ in } }
            self.timer?.cancel(); self.timer = nil
            self.video?.close(); self.video = nil
            self.speak?.close(); self.speak = nil
            try? self.capture?.close(); self.capture = nil
            self.running = false
        }
    }

    // MARK: On queue

    private func onTick() {
        tick += 1
        if tick % 2 == 0 { sendSync() }
        sendHeartbeat()
        if tick % 5 == 0 {
            let pts = stats.payloadTypes.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: " ")
            log?("udp=\(stats.udpPackets) rtp=\(stats.rtpPackets) ctl=\(stats.controlPackets) other=\(stats.unknownPackets) frames=\(assembler.completed) dropped=\(assembler.dropped) shown=\(renderer.framesEnqueued) codec=\(renderer.codec?.rawValue ?? "?") pt[\(pts)]")
        }
    }

    private func sendSync() {
        let json: [String: Any] = [
            "cmd": "sync", "udid": udid, "peer": peer, "type": "udp",
            "k": LiveConst.sign(udid: udid, cmd: "sync"), "from": 1,
        ]
        guard let packet = Self.wrap(json) else { return }
        video?.send(packet)
    }

    private func sendHeartbeat() {
        guard let speak else { return }
        let json: [String: Any] = [
            "cmd": "rdsession-heartbeat", "udid": udid, "peer": peer, "type": "udp",
            "net_mode": 1, "speed": stats.udpBytes / 1024 / 5, "packet_loss": 0.0,
            "receive_video_count": stats.rtpPackets, "miss_video_count": assembler.dropped,
            "parser_video_count": assembler.completed, "surface_video_count": renderer.framesEnqueued,
        ]
        guard let packet = Self.wrap(json) else { return }
        speak.send(packet)
    }

    private func handleDatagram(_ data: Data) {
        stats.udpPackets += 1
        stats.udpBytes += data.count
        guard let first = data.first else { return }

        if first == 0x90 {
            stats.controlPackets += 1
            if stats.controlPackets <= 10, let text = Self.unwrap(data) {
                log?("UDP control: \(String(decoding: text.prefix(300), as: UTF8.self))")
            }
            return
        }
        guard (0x80...0x83).contains(first), let packet = RTP.parse(data, key: key) else {
            stats.unknownPackets += 1
            if stats.unknownPackets <= 10 {
                log?("UDP unknown \(data.count)B: \(Self.hex(data.prefix(24)))")
            }
            return
        }
        stats.rtpPackets += 1
        stats.payloadTypes[packet.payloadType, default: 0] += 1
        if stats.rtpPackets <= 8 {
            log?("RTP pt=\(packet.payloadType) m=\(packet.marker ? 1 : 0) seq=\(packet.sequence) ts=\(packet.timestamp) flags=\(packet.flags) len=\(packet.payload.count) plain=\(Self.hex(packet.payload.prefix(16)))")
        }

        if packet.payloadType == 95 {
            handleDetection(packet.payload)
            return
        }
        // Video payload types used by the vendor app; audio is ignored for now.
        guard packet.payloadType == 96 || packet.payloadType == 100 else { return }
        guard let parts = assembler.add(packet) else { return }
        let frame = RTPDepacketizer.annexB(parts, payloadType: packet.payloadType)

        if capturedFrames < 600, let capture {
            capture.write(frame)
            capturedFrames += 1
        }
        let shownBefore = renderer.framesEnqueued
        renderer.handle(frame: frame)
        if let recorder, let prepared = renderer.lastPrepared {
            recorder.append(prepared, timestampMs: Int64(packet.timestamp))
        }
        if shownBefore == 0, renderer.framesEnqueued == 1 {
            log?("First frame shown (\(renderer.codec?.rawValue ?? "?"), \(frame.count) bytes)")
        } else if renderer.framesEnqueued == 0, assembler.completed <= 3 {
            log?("Frame \(assembler.completed) (\(frame.count)B) not shown yet: \(Self.hex(frame.prefix(12))) \(renderer.lastError ?? "")")
        }
    }

    // MARK: Detection boxes (payload type 95)

    private func handleDetection(_ payload: Data) {
        boxPackets += 1
        var obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any]
        if obj == nil {
            let text = String(decoding: payload, as: UTF8.self).replacingOccurrences(of: "\\\"", with: "'")
            obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        }
        if boxPackets <= 5 {
            log?("Detection pt95 #\(boxPackets): \(String(decoding: payload.prefix(300), as: UTF8.self))")
        }
        guard let info = obj?["nn_info"] as? [String: Any] else { return }
        var boxes: [DetectionBox] = []
        if let roi = info["roi"] as? [[String: Any]] {
            for r in roi {
                guard let x = Self.num(r["x"]), let y = Self.num(r["y"]),
                      let w = Self.num(r["w"]), let h = Self.num(r["h"]) else { continue }
                boxes.append(DetectionBox(x: x, y: y, w: w, h: h, confidence: Self.num(r["conf"]) ?? 0))
            }
        }
        onBoxes?(boxes, renderer.dimensions)
    }

    private static func num(_ any: Any?) -> Double? {
        if let d = any as? Double { return d }
        if let i = any as? Int { return Double(i) }
        if let s = any as? String { return Double(s) }
        return nil
    }

    // MARK: Recording

    func startRecording(to url: URL) {
        queue.async { self.recorder = LiveRecorder(url: url) }
    }

    func stopRecording(_ done: @escaping (URL?, String?) -> Void) {
        queue.async {
            guard let r = self.recorder else { done(nil, "Not recording"); return }
            self.recorder = nil
            r.finish(done)
        }
    }

    var recordedFrames: Int { queue.sync { recorder?.frames ?? 0 } }

    private func handleSpeakDatagram(_ data: Data) {
        if data.first == 0x90, let text = Self.unwrap(data) {
            let s = String(decoding: text.prefix(200), as: UTF8.self)
            if !s.contains("rdsession-heartbeat") { log?("UDP speak: \(s)") }
        }
    }

    // MARK: XOR wrapping: 0x90 + 11 zero bytes + JSON XOR key

    static func wrap(_ json: [String: Any]) -> Data? {
        guard let body = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        var out = Data([0x90] + [UInt8](repeating: 0, count: 11))
        let key = LiveConst.xorKey
        out.append(contentsOf: body.enumerated().map { $0.element ^ key[$0.offset % key.count] })
        return out
    }

    static func unwrap(_ data: Data) -> Data? {
        guard data.count > 12 else { return nil }
        let key = LiveConst.xorKey
        return Data(data.dropFirst(12).enumerated().map { $0.element ^ key[$0.offset % key.count] })
    }

    static func hex(_ d: Data) -> String {
        d.map { String(format: "%02x", $0) }.joined(separator: " ")
    }
}
