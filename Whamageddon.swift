// Whamageddon Detector: a menu bar app that listens for Wham!'s "Last Christmas" with an
// Edge Impulse model (.eim) and, when it hears it, snows ASCII art over every screen and plays a siren.
import AppKit
import AVFoundation

// MARK: - Edge Impulse .eim runner: JSON messages over a Unix socket, each reply ends with a NUL byte.
final class EIM {
    private let proc = Process()
    private var fd: Int32 = -1
    private var id = 0
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wham-\(getpid())")

    init?(path: String) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sock = dir.appendingPathComponent("s").path
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = [sock]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return nil }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: sock) { usleep(100_000) }
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            sock.utf8CString.withUnsafeBytes { src in
                dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: src.prefix(dst.count - 1)))
            }
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0, request(["hello": 1]) != nil else { stop(); return nil }
    }

    private func request(_ msg: [String: Any]) -> [String: Any]? {
        id += 1
        var msg = msg
        msg["id"] = id
        guard let out = try? JSONSerialization.data(withJSONObject: msg) else { return nil }
        var sent = 0
        while sent < out.count {
            let n = out.withUnsafeBytes { send(fd, $0.baseAddress! + sent, out.count - sent, 0) }
            if n <= 0 { return nil }
            sent += n
        }
        var reply = Data(), buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { return nil }
            reply.append(buf, count: n)
            if buf[n - 1] == 0 { reply.removeLast(); break }
        }
        return try? JSONSerialization.jsonObject(with: reply) as? [String: Any]
    }

    /// Probability that 1 s of 16 kHz mono audio (floats in -1...1) is Wham!'s Last Christmas.
    func wham(_ samples: [Float]) -> Double? {
        let ints = samples.map { Int((max(-1, min(1, $0)) * 32767).rounded()) }
        let result = request(["classify": ints])?["result"] as? [String: Any]
        return (result?["classification"] as? [String: Any])?["wham"] as? Double
    }

    func stop() {
        if fd >= 0 { close(fd); fd = -1 }
        if proc.isRunning { proc.terminate() }
        try? FileManager.default.removeItem(at: dir)
    }
}

// MARK: - Microphone -> 1 s windows every 0.5 s -> votes (windows of the last 8 with wham >= threshold)
final class Listener {
    private let engine = AVAudioEngine()
    private let queue = DispatchQueue(label: "wham.listener")
    private let eim: EIM
    private var pending: [Float] = [], window: [Float] = [], votes: [Bool] = []
    private var recent: [Float] = [], alertAudio: [Float] = []  // last 30 s / snapshot at the last alert (memory only)
    private var threshold = 0.6
    private(set) var running = false
    var onScore: (_ wham: Double, _ votes: Int) -> Void = { _, _ in }  // every window, on the main thread
    var onNoMic: () -> Void = {}

    init(eim: EIM) { self.eim = eim }

    func start() {
        guard !running else { return }
        running = true
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async {
                if !granted { self.onNoMic() } else if self.running { self.startEngine() }
            }
        }
    }

    private func startEngine() {
        let input = engine.inputNode, inFormat = input.outputFormat(forBus: 0)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        guard inFormat.sampleRate > 0, let converter = AVAudioConverter(from: inFormat, to: format) else { return }
        input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { [weak self] buffer, _ in
            let cap = AVAudioFrameCount(Double(buffer.frameLength) * 16000 / inFormat.sampleRate) + 32
            guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: cap) else { return }
            var fed = false
            converter.convert(to: out, error: nil) { _, status in
                status.pointee = fed ? .noDataNow : .haveData
                defer { fed = true }
                return fed ? nil : buffer
            }
            let samples = Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
            self?.queue.async { self?.feed(samples) }
        }
        try? engine.start()
    }

    func stop() {
        guard running else { return }
        running = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        queue.async { self.pending = []; self.window = []; self.votes = []; self.recent = [] }
    }

    func setThreshold(_ t: Double) { queue.async { self.threshold = t } }

    func markAlert() { queue.async { self.alertAudio = self.recent } }

    /// Writes the 30 s of audio before the last alert to a WAV file (only when the user reports a false positive).
    func saveAlertAudio(to url: URL) {
        queue.async {
            let ints = self.alertAudio.map { Int16(max(-1, min(1, $0)) * 32767) }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? wav(ints, rate: 16000).write(to: url)
        }
    }

    private func feed(_ samples: [Float]) {
        recent = Array((recent + samples).suffix(30 * 16000))
        pending += samples
        while pending.count >= 8000 {
            window = Array((window + pending.prefix(8000)).suffix(16000))
            pending.removeFirst(8000)
            guard window.count == 16000, let p = eim.wham(window) else { continue }
            votes = Array((votes + [p >= threshold]).suffix(8))
            let n = votes.filter { $0 }.count
            DispatchQueue.main.async { if self.running { self.onScore(p, n) } }
        }
    }
}

// MARK: - WAV files and the siren (a generated wailing tone, no sound file needed)
func wav(_ samples: [Int16], rate: Int) -> Data {
    var d = Data()
    func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + samples.count * 2)); d.append(contentsOf: Array("WAVEfmt ".utf8))
    u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
    d.append(contentsOf: Array("data".utf8)); u32(UInt32(samples.count * 2))
    samples.forEach { u16(UInt16(bitPattern: $0)) }
    return d
}

func sirenWAV(seconds: Double = 6, rate: Double = 22050) -> Data {
    var phase = 0.0
    let samples = (0..<Int(seconds * rate)).map { i -> Int16 in
        let t = Double(i) / rate
        let freq: Double = 900 + 400 * sin(2 * Double.pi * 0.5 * t)  // sweeps 500-1300 Hz
        phase += 2 * Double.pi * freq / rate
        let fade: Double = min(1, t * 20, (seconds - t) * 20)
        let s: Double = (sin(phase) + 0.3 * sin(2 * phase)) / 1.3 * 0.6 * fade
        return Int16(s * 32767)
    }
    return wav(samples, rate: Int(rate))
}

// MARK: - ASCII art
let font5: [Character: String] = [  // 5-row block letters, rows separated by "|"
    "W": "#   #|#   #|# # #|## ##|#   #", "H": "#   #|#   #|#####|#   #|#   #", "A": " ### |#   #|#####|#   #|#   #",
    "M": "#   #|## ##|# # #|#   #|#   #", "G": " ####|#    |#  ##|#   #| ### ", "E": "#####|#    |#### |#    |#####",
    "D": "#### |#   #|#   #|#   #|#### ", "O": " ### |#   #|#   #|#   #| ### ", "N": "#   #|##  #|# # #|#  ##|#   #",
    "T": "#####|  #  |  #  |  #  |  #  ", "C": " ####|#    |#    |#    | ####", "!": "#|#|#| |#", " ": "  |  |  |  |  ",
]

func banner(_ text: String) -> [String] {
    (0..<5).map { row in
        text.map { String(font5[$0]!.split(separator: "|", omittingEmptySubsequences: false)[row]) }
            .joined(separator: " ")
    }
}

// Two 80s pop stars in ski jackets on a snowy weekend away (an original doodle).
let duo = #"""
           ,;;;;;;;,                          .;;;;;;;;.
          ;;;;;;;;;;;                        ;;;;;;;;;;;;
         ;;;  _   _ ;;                      ;;;  -   - ;;;
          ;;  o   o ;                        ;;  o   o  ;;
           \   __  /                          \   <>   /
         ___\_____/___                      ___\______/___
        /   |  /\  |  \      *    .    *   /   | *  * |   \
       / /| | /  \ | |\ \        /\       / /| |  ||  | |\ \
      (_/ | |/ /\ \| | \_)      /  \     (_/ | |  ||  | | \_)
          | |_/  \_| |         /____\        | |__||__| |
          |__________|           ||          |__________|
           |   ||   |                         |   ||   |
           |   ||   |                         |   ||   |
          _|___||___|_                       _|___||___|_
"""#

let art: [(String, NSColor)] = {
    func lines(_ l: [String], _ c: NSColor) -> [(String, NSColor)] {  // pad each block so it centres as one piece
        let w = l.map(\.count).max()!
        return l.map { ($0.padding(toLength: w, withPad: " ", startingAt: 0), c) } + [("", c)]
    }
    var a = lines(banner("WHAMAGEDDON"), .systemRed)
    a += lines(banner("DETECTED!"), .systemGreen)
    a += lines(duo.components(separatedBy: "\n"), .white)
    a += lines(["Last Christmas is playing. You're out!"], .systemYellow)
    return a
}()

// MARK: - Full-screen snow overlay
final class SnowView: NSView {
    private struct Flake { var x, y, speed: CGFloat; let c: String }
    private var flakes: [Flake] = []
    private let start = Date()
    private let font: NSFont
    private let cell: NSSize
    private let safeTop: CGFloat  // height hidden by the notch / menu bar area
    var onClick: () -> Void = {}
    var onFalsePositive: () -> Void = {}

    init(frame: NSRect, safeTop: CGFloat) {
        // as large as fits both the width and the height below the notch (max 18 pt)
        let cols = CGFloat(art.map { $0.0.count }.max()!), rows = CGFloat(art.count + 2)
        let size = min(18, frame.width / cols / 0.62)
        let lineHeight = ("W" as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: size, weight: .bold)]).height
        font = .monospacedSystemFont(ofSize: size * min(1, (frame.height - safeTop) * 0.95 / (rows * lineHeight)), weight: .bold)
        cell = ("W" as NSString).size(withAttributes: [.font: font])
        self.safeTop = safeTop
        super.init(frame: frame)
        let button = NSButton(title: "", target: self, action: #selector(falsePositive))
        button.isBordered = false
        button.attributedTitle = NSAttributedString(string: "  False positive! (I promise)  ", attributes:
            [.font: NSFont.monospacedSystemFont(ofSize: 17, weight: .bold), .foregroundColor: NSColor.white])
        button.wantsLayer = true
        button.layer?.backgroundColor = NSColor.systemRed.cgColor
        button.layer?.cornerRadius = 10
        button.sizeToFit()
        button.frame.size.height += 16
        button.frame.origin = NSPoint(x: (frame.width - button.frame.width) / 2, y: frame.height - button.frame.height - 36)
        addSubview(button)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func falsePositive() { onFalsePositive() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick() }

    func tick() {
        for _ in 0..<Int(bounds.width / 120) {
            flakes.append(Flake(x: .random(in: 0...bounds.width), y: -cell.height, speed: .random(in: 3...9),
                                c: ["*", "*", "+", ".", "o", "'"].randomElement()!))
        }
        for i in flakes.indices {
            flakes[i].y += flakes[i].speed
            flakes[i].x += sin(flakes[i].y / 40) * 0.6
        }
        flakes.removeAll { $0.y > bounds.height }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let t = CGFloat(Date().timeIntervalSince(start))
        NSColor(calibratedRed: 0.02, green: 0.04, blue: 0.18, alpha: min(0.88, t * 0.8)).setFill()
        bounds.fill()
        let snow: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        for f in flakes { (f.c as NSString).draw(at: NSPoint(x: f.x, y: f.y), withAttributes: snow) }
        // the message comes down from above the screen and settles in the middle
        let h = CGFloat(art.count) * cell.height
        let w = CGFloat(art.map { $0.0.count }.max()!) * cell.width
        let p = min(1, t / 2.5), eased = 1 - pow(1 - p, 3)
        let top = -h + eased * (safeTop + (bounds.height - safeTop - h) / 2 + h)
        NSColor(calibratedRed: 0.02, green: 0.04, blue: 0.18, alpha: 0.97).setFill()
        NSBezierPath(roundedRect: NSRect(x: (bounds.width - w) / 2 - 2 * cell.width, y: top - cell.height,
                                         width: w + 4 * cell.width, height: h + cell.height), xRadius: 16, yRadius: 16).fill()
        for (i, (line, color)) in art.enumerated() {
            let x = (bounds.width - CGFloat(line.count) * cell.width) / 2
            (line as NSString).draw(at: NSPoint(x: x, y: top + CGFloat(i) * cell.height),
                                    withAttributes: [.font: font, .foregroundColor: color])
        }
    }
}

final class Overlay {
    private var windows: [NSWindow] = []
    private var timer: Timer?
    private var activity: NSObjectProtocol?
    var onHide: () -> Void = {}
    var onFalsePositive: () -> Void = {}
    var isShowing: Bool { !windows.isEmpty }

    func show(seconds: Double = 15) {
        guard windows.isEmpty else { return }
        for screen in NSScreen.screens {
            let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.level = .screenSaver
            w.isOpaque = false
            w.backgroundColor = .clear
            w.hasShadow = false
            w.isReleasedWhenClosed = false
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let view = SnowView(frame: NSRect(origin: .zero, size: screen.frame.size),
                                safeTop: max(screen.safeAreaInsets.top, screen.frame.maxY - screen.visibleFrame.maxY))
            view.onClick = { [weak self] in self?.hide() }
            view.onFalsePositive = { [weak self] in self?.onFalsePositive() }
            w.contentView = view
            w.orderFrontRegardless()
            windows.append(w)
        }
        // .common so the animation keeps running while a menu is open; the activity stops App Nap throttling it
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Whamageddon alert")
        let timer = Timer(timeInterval: 1 / 30, repeats: true) { [weak self] _ in
            self?.windows.forEach { ($0.contentView as? SnowView)?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.hide() }
    }

    func hide() {
        guard !windows.isEmpty else { return }
        timer?.invalidate()
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        windows.forEach { $0.orderOut(nil) }
        windows = []
        onHide()
    }
}

// MARK: - Menu bar app
final class App: NSObject, NSApplicationDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let pauseItem = NSMenuItem(title: "Pause detections", action: #selector(togglePause), keyEquivalent: "")
    private let muteItem = NSMenuItem(title: "Mute siren", action: #selector(toggleMute), keyEquivalent: "")
    private let scoreItem = NSMenuItem(title: "Starting…", action: nil, keyEquivalent: "")
    private let levelItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let fpItem = NSMenuItem(title: "False positive! (I promise)", action: #selector(falsePositive), keyEquivalent: "")
    private let resetItem = NSMenuItem(title: "Reset sensitivity", action: #selector(resetSensitivity), keyEquivalent: "")
    private let overlay = Overlay()
    private let siren = try? AVAudioPlayer(data: sirenWAV())
    private var eim: EIM?
    private var listener: Listener?
    private var quietUntil = Date.distantPast
    private let defaults = UserDefaults.standard
    // each false-positive report moves one step down: a window must score higher, and more windows must agree
    private let levels: [(name: String, threshold: Double, votes: Int)] =
        [("normal", 0.6, 5), ("lower", 0.7, 6), ("low", 0.8, 6), ("lowest", 0.9, 7)]
    private var level: (name: String, threshold: Double, votes: Int) {
        levels[min(defaults.integer(forKey: "sensitivity"), levels.count - 1)]
    }
    private let fpFolder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Whamageddon Detector/false-positives")

    func applicationDidFinishLaunching(_ note: Notification) {
        [pauseItem, muteItem, fpItem, resetItem].forEach { $0.target = self }
        let menu = NSMenu()
        menu.autoenablesItems = false
        scoreItem.isEnabled = false
        levelItem.isEnabled = false
        fpItem.isEnabled = false
        [scoreItem, levelItem, .separator(), fpItem, .separator(), pauseItem, muteItem, resetItem, .separator(),
         NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")].forEach(menu.addItem)
        item.menu = menu
        item.button?.image = NSImage(systemSymbolName: "snowflake", accessibilityDescription: "Whamageddon Detector")
        siren?.numberOfLoops = 1
        overlay.onHide = { [weak self] in
            guard let self else { return }
            siren?.stop()
            quietUntil = max(quietUntil, Date().addingTimeInterval(30))
        }
        overlay.onFalsePositive = { [weak self] in self?.falsePositive() }

        guard let path = Bundle.main.path(forResource: "model", ofType: "eim"), let eim = EIM(path: path) else {
            item.button?.toolTip = "Whamageddon Detector: could not start model.eim"
            item.button?.appearsDisabled = true
            return
        }
        self.eim = eim
        listener = Listener(eim: eim)
        listener?.onNoMic = { [weak self] in self?.scoreItem.title = "No microphone access (System Settings › Privacy)" }
        listener?.onScore = { [weak self] p, votes in
            let bar = String(repeating: "#", count: Int((p * 10).rounded())).padding(toLength: 10, withPad: "-", startingAt: 0)
            guard let self else { return }
            let quiet = Int(quietUntil.timeIntervalSinceNow.rounded(.up))
            scoreItem.title = "Wham! [\(bar)] \(Int((p * 100).rounded()))%   votes \(votes)/8 (\(level.votes) = alert)"
                + (quiet > 0 && !overlay.isShowing ? "   quiet \(quiet)s" : "")
            if votes >= level.votes { alert() }
        }
        update()
        if CommandLine.arguments.contains("--test") { alert(force: true) }
    }

    func applicationWillTerminate(_ note: Notification) {
        listener?.stop()
        eim?.stop()
    }

    private func alert(force: Bool = false) {
        // alert whenever a detection is confirmed, except while one is showing or within 30 s of the last one ending
        guard !overlay.isShowing, force || (!defaults.bool(forKey: "paused") && Date() > quietUntil) else { return }
        item.menu?.cancelTracking()  // close the menu if it's open, so the first click dismisses the alert
        listener?.markAlert()
        fpItem.isEnabled = true
        overlay.show()
        if !defaults.bool(forKey: "muted") {
            siren?.currentTime = 0
            siren?.play()
        }
    }

    private func update() {
        let paused = defaults.bool(forKey: "paused")
        pauseItem.state = paused ? .on : .off
        muteItem.state = defaults.bool(forKey: "muted") ? .on : .off
        item.button?.appearsDisabled = paused
        item.button?.toolTip = paused ? "Whamageddon Detector (paused)" : "Whamageddon Detector (listening)"
        levelItem.title = "Sensitivity: \(level.name) (\(level.votes) of 8 windows ≥ \(Int(level.threshold * 100))%)"
        resetItem.isEnabled = defaults.integer(forKey: "sensitivity") > 0
        listener?.setThreshold(level.threshold)
        if paused { listener?.stop(); scoreItem.title = "Paused" } else if listener?.running == false {
            scoreItem.title = "Listening…"
            listener?.start()
        }
    }

    /// Dismiss, keep the audio that fooled the model (for retraining), lower the sensitivity a step.
    @objc private func falsePositive() {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        listener?.saveAlertAudio(to: fpFolder.appendingPathComponent("fp-\(stamp).wav"))
        defaults.set(min(defaults.integer(forKey: "sensitivity") + 1, levels.count - 1), forKey: "sensitivity")
        fpItem.isEnabled = false
        overlay.hide()  // starts the usual 30 s quiet period
        update()
    }

    @objc private func resetSensitivity() { defaults.set(0, forKey: "sensitivity"); update() }

    @objc private func togglePause() { defaults.set(!defaults.bool(forKey: "paused"), forKey: "paused"); update() }
    @objc private func toggleMute() {
        defaults.set(!defaults.bool(forKey: "muted"), forKey: "muted")
        if defaults.bool(forKey: "muted") { siren?.stop() }
        update()
    }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
