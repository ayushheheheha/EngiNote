import AVKit
import UIKit
import WebKit

/// The whole screen: a web view showing the web app, edge to edge with no bars.
///
/// What this adds to the web app:
///  - Apple Pencil double-tap and squeeze. A web page is never told about them, so they are
///    passed on as a 'pencil' event on the page's window (see app.js).
///  - Apple Pencil hover. A web page is only told where a hovering Pencil is and which way it leans, if
///    that; its roll (the Pencil Pro's barrel roll) and its height above the screen it never gets. They are
///    passed on as 'pencilhover' events (see ghost.js), which draw the pen's shadow from them.
///  - The dialogs behind confirm() and alert(), which a bare web view simply does not show
///    (confirm() would answer "no" by itself, so nothing could ever be deleted).
///  - Saving a file. A page in a web view cannot download anything, so the page hands over the
///    backup's name and text (the 'saveFile' message in app.js) and this asks where to keep it.
///  - Recording the screen as a 16:9 movie (Recorder.swift), started and stopped by the page
///    (the 'recorder' message), which is told how it goes (a 'recorder' event on its window).
///  - The recordings themselves: the page lists them as a folder, and asks for one to be played,
///    shared, edited (VideoEditor.swift) or deleted (the 'recordings' message; the list goes back as a 'recordings' event).
///  - The mic check: the page asks to be shown how loud the microphone's sound is (the 'mic'
///    message) and is sent the levels, or why not, as 'mic' events (Recorder.swift).
///  - The camera bubble (CameraBubble.swift), switched on and off and given its shape by the page
///    (the 'camera' message), which is told the outcome (a 'camera' event).
///  - The in-app browser (BrowserPane.swift): the page lays it over the note's window, and shows or puts it away
///    (the 'browser' message, browser.js); its own "Note" button is told to the page as a 'browser' event.
///  - Exporting a note as a PDF (Exporter.swift): the page hands over the note with its ink as a
///    document (the 'export' message), and is told when the PDF is ready or why not (an 'export' event).
final class NoteViewController: UIViewController, WKUIDelegate, WKScriptMessageHandler, UIPencilInteractionDelegate {
    private var webView: WKWebView!
    private let recorder = Recorder()
    private let camera = CameraBubble()
    private let exporter = Exporter()
    private var browser: BrowserPane? // made the first time the page asks for it
    private var mirror: MirrorPane?   // the same for the PC screen (MirrorPane.swift)

    // A note-taking surface: no status bar, the home bar stays out of the way, and a swipe from
    // the bottom edge needs a second swipe, so writing near the edge does not leave the app.
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .bottom }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(WebFiles(), forURLScheme: WebFiles.scheme)
        configuration.userContentController.add(self, name: "saveFile")
        configuration.userContentController.add(self, name: "recorder")
        configuration.userContentController.add(self, name: "recordings")
        configuration.userContentController.add(self, name: "mic")
        configuration.userContentController.add(self, name: "camera")
        configuration.userContentController.add(self, name: "export")
        configuration.userContentController.add(self, name: "paste")
        configuration.userContentController.add(self, name: "shared")
        configuration.userContentController.add(self, name: "browser")
        configuration.userContentController.add(self, name: "signature")
        configuration.userContentController.add(self, name: "refresh")

        webView = WKWebView(frame: view.bounds, configuration: configuration)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.uiDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = .systemBackground
        webView.allowsLinkPreview = false
        webView.isInspectable = true // lets Safari's Web Inspector on a Mac attach, for debugging
        // The page lays itself out to the window and scrolls its own content: the web view must not
        // scroll, bounce or inset it.
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.pinchGestureRecognizer?.isEnabled = false // the page zooms notes itself; the library must not pinch-scale
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(webView)
        view.addSubview(camera) // over the page; hidden until the page asks for it

        let pencil = UIPencilInteraction()
        pencil.delegate = self
        view.addInteraction(pencil)

        // The Pencil hovering over the screen (iPads with the hover sensor). It only watches: touches go on to the page.
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(pencilHovered(_:)))
        hover.cancelsTouchesInView = false
        view.addGestureRecognizer(hover)

        recorder.onFailure = { [weak self] message in self?.stopRecording(because: message) }
        recorder.onLevels = { [weak self] levels in self?.send("mic", ["levels": levels]) }
        recorder.onCheckFailed = { [weak self] reason in self?.send("mic", ["on": false, "message": reason]) }
        camera.onNews = { [weak self] on, problem in
            guard let self = self else { return }
            var news: [String: Any] = ["on": on, "shape": self.camera.shape]
            if let problem = problem { news["message"] = problem }
            self.send("camera", news)
        }
        // iPadOS stops handing over the screen once the app is no longer in front: close the movie properly.
        NotificationCenter.default.addObserver(self, selector: #selector(wentToBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(cameBack), name: UIApplication.didBecomeActiveNotification, object: nil)

        // For testing from the PC (a normal launch has no such argument): "-probe=3" opens the note with the most ink at 300% (app.js, runProbe).
        let probe = CommandLine.arguments.first { $0.hasPrefix("-probe=") }.map { "#" + String($0.dropFirst()) } ?? ""
        webView.load(URLRequest(url: URL(string: WebFiles.home.absoluteString + probe) ?? WebFiles.home))
    }

    // MARK: Apple Pencil

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        // "Off" in Settings > Apple Pencil means off here too.
        guard UIPencilInteraction.preferredTapAction != .ignore else { return }
        tellPage("tap")
    }

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        guard squeeze.phase == .ended, UIPencilInteraction.preferredSqueezeAction != .ignore else { return }
        tellPage("squeeze")
    }

    // MARK: Apple Pencil hover

    private var hoverBusy = false       // a report is on its way to the page
    private var hoverNext: String?      // the latest one made meanwhile: only that is sent next, so reports never queue up

    @objc private func pencilHovered(_ hover: UIHoverGestureRecognizer) {
        switch hover.state {
        case .began, .changed:
            if browser?.isOpen == true || mirror?.isOpen == true { return } // the shadow is drawn on the page, which is behind the browser
            let at = hover.location(in: webView)
            let azimuth = hover.azimuthAngle(in: webView), altitude = hover.altitudeAngle, roll = hover.rollAngle, height = hover.zOffset
            // A mouse or trackpad pointer hovers too, and says nothing of a pen: that is no Pencil.
            if height == 0 && azimuth == 0 && roll == 0 && abs(altitude - .pi / 2) < 0.001 { return }
            let detail = String(format: "{x:%.1f,y:%.1f,az:%.4f,alt:%.4f,roll:%.4f,z:%.4f}", at.x, at.y, azimuth, altitude, roll, height)
            sendHover("window.dispatchEvent(new CustomEvent('pencilhover',{detail:\(detail)}))")
        case .ended, .cancelled, .failed:
            sendHover("window.dispatchEvent(new CustomEvent('pencilhover',{detail:{end:true}}))")
        default:
            break
        }
    }

    /// Reports come up to 120 times a second: one is on its way at a time, and only the newest waits behind it.
    private func sendHover(_ script: String) {
        if hoverBusy {
            hoverNext = script
            return
        }
        hoverBusy = true
        webView.evaluateJavaScript(script) { [weak self] _, _ in
            guard let self = self else { return }
            self.hoverBusy = false
            if let next = self.hoverNext {
                self.hoverNext = nil
                self.sendHover(next)
            }
        }
    }

    private func tellPage(_ gesture: String) {
        webView.evaluateJavaScript("window.dispatchEvent(new CustomEvent('pencil', { detail: '\(gesture)' }))", completionHandler: nil)
    }

    /// An event on the page's window with `detail` as its detail. The detail travels as JSON, so
    /// whatever text is in it (an error message, say) cannot become code.
    private func send(_ event: String, _ detail: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: detail), let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.dispatchEvent(new CustomEvent('\(event)', { detail: \(json) }))", completionHandler: nil)
    }

    // MARK: Recording

    private func record(_ body: [String: Any]) {
        switch body["action"] as? String {
        case "start":
            let microphone = body["microphone"] as? Bool ?? true
            recorder.start(
                quality: body["quality"] as? String ?? "standard", wide: body["wide"] as? Bool ?? true,
                microphone: microphone, enhance: body["enhance"] as? Bool ?? false,
                title: body["title"] as? String ?? ""
            ) { [weak self] error, note in
                guard let self = self else { return }
                if let error = error {
                    self.send("recorder", ["state": "idle", "message": "Recording did not start: \(error)"])
                    return
                }
                UIApplication.shared.isIdleTimerDisabled = true // the screen must not lock in the middle of a lecture
                self.watchBubble()
                var news: [String: Any] = ["state": "recording"]
                if let note = note { news["message"] = note }
                self.send("recorder", news)
                // A voice that is not arriving must not be found out an hour later: look after a few seconds.
                guard microphone else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                    guard let self = self, self.recorder.isActive, !self.recorder.isPaused, !self.recorder.hasSound else { return }
                    self.send("recorder", ["state": "recording", "message": "Warning: no sound is being recorded. Stop and start again; if it stays silent, switch Enhance the other way."])
                }
            }
        case "trace": // where the pen is writing, for Studio's auto-zoom (app.js, sendTrace)
            var window: [Double]?
            if let box = body["window"] as? [String: Any], let x = box["x"] as? Double, let y = box["y"] as? Double,
               let w = box["w"] as? Double, let h = box["h"] as? Double {
                window = [x, y, w, h]
            }
            recorder.addTrace(points: body["points"] as? [[Double]] ?? [], window: window)
        case "pause" where recorder.isActive:
            recorder.pause()
            send("recorder", ["state": "paused", "at": recorder.writtenSeconds]) // where the movie stopped: the page can put the intro there
        case "resume" where recorder.isActive:
            recorder.resume()
            send("recorder", ["state": "recording"])
        case "stop":
            stopRecording(because: nil, wrap: body["wrap"] as? Bool ?? false, introAt: body["introAt"] as? Double ?? 0, shrink: body["shrink"] as? Bool ?? false)
        case "status": // the check before recording (app.js): the room left on the iPad, and the battery
            let device = UIDevice.current
            device.isBatteryMonitoringEnabled = true
            let home = URL(fileURLWithPath: NSHomeDirectory())
            let free = (try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
            send("recstatus", [
                "free": free.map { Double($0) } ?? -1, // bytes; -1: not known
                "battery": Double(device.batteryLevel), // 0 to 1; -1: not known
                "charging": device.batteryState == .charging || device.batteryState == .full,
            ])
        default:
            // Asked to pause or resume a recording that is no longer running: say how things stand.
            send("recorder", ["state": "idle"])
        }
    }

    // The camera bubble is part of the picture; Studio needs to know where it was (to keep it still when it
    // zooms), so while recording its place is noted once a second.
    private var bubbleTimer: Timer?

    private func watchBubble() {
        bubbleTimer?.invalidate()
        sampleBubble()
        bubbleTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.sampleBubble() }
    }

    private func sampleBubble() {
        if camera.isHidden { recorder.bubbleGone() } else { recorder.addBubble(camera.frame, radius: Double(camera.layer.cornerRadius)) }
    }

    /// Stop, finish the movie and tell the page. `problem`: why, if it was not the user's choice.
    /// `wrap`: the bar's Intro switch is on, so the intro and outro go onto the recording at once; `introAt`: how many seconds in the intro goes.
    /// `shrink`: the bar's Shrink switch is on, so the recording is made again as HEVC, which takes about half the room (after the intro and outro, which need H.264).
    private func stopRecording(because problem: String?, wrap: Bool = false, introAt: Double = 0, shrink: Bool = false) {
        bubbleTimer?.invalidate()
        bubbleTimer = nil
        guard recorder.isActive else {
            send("recorder", ["state": "idle"])
            return
        }
        // Finishing the file may outlast the app being in front: ask iPadOS for the time to do it.
        var task = UIBackgroundTaskIdentifier.invalid
        task = UIApplication.shared.beginBackgroundTask {
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
        recorder.stop { [weak self] file, error in
            UIApplication.shared.isIdleTimerDisabled = false
            let finished = {
                guard task != .invalid else { return }
                UIApplication.shared.endBackgroundTask(task)
                task = .invalid
            }
            guard let self = self else { return finished() }
            let trouble = problem ?? error
            let place = "Files, under On My iPad > EngiNote"
            let message: String
            if file == nil {
                message = "Recording failed: \(trouble ?? "nothing was recorded")."
            } else if let trouble = trouble {
                message = "Recording stopped: \(trouble). What was recorded is in \(place)."
            } else {
                message = "Recording saved. It is also in \(place)."
            }
            // Offer to send the movie somewhere at once: once it has its intro and outro, if it is to have them.
            let offer = {
                finished()
                if let file = file, UIApplication.shared.applicationState == .active { self.share(file) }
            }
            guard wrap || shrink, let file = file else {
                self.send("recorder", ["state": "idle", "message": message])
                return offer()
            }
            let next = { if shrink { self.shrink(file, then: offer) } else { offer() } }
            guard wrap else {
                self.send("recorder", ["state": "idle", "message": message + " Shrinking it: keep EngiNote open."])
                return next()
            }
            self.send("recorder", ["state": "idle", "message": message + " Adding the intro and outro: keep EngiNote open for a moment."])
            self.wrap(file, add: true, introAt: introAt, then: next)
        }
    }

    // MARK: Intro and outro, put straight on

    private var wrapping: Set<String> = [] // the recordings being worked on just now

    /// Put the intro and outro on a recording, or take them off (StudioWrap.swift): a copy of the file, not a new
    /// video, so it is quick. The page is then sent the list of recordings, with how it went.
    private func wrap(_ file: URL, add: Bool, introAt: Double = 0, then: (() -> Void)? = nil) {
        guard wrapping.insert(file.lastPathComponent).inserted else { return }
        let intro = Bundle.main.url(forResource: "studio-intro", withExtension: "mp4")
        let outro = Bundle.main.url(forResource: "studio-outro", withExtension: "mp4")
        Task.detached(priority: .userInitiated) { [weak self] in
            var note = add ? "Intro and outro added." : "Intro and outro removed."
            do {
                if add {
                    try await StudioWrap.add(to: file, intro: intro, outro: outro, introAt: introAt)
                    if let at = StudioWrap.marks(for: file)?.at, at > 0 { note = "Intro added at \(Self.clock(at)), outro at the end." }
                } else { try await StudioWrap.remove(from: file) }
            } catch {
                note = "The intro and outro could not be \(add ? "added" : "removed"): \(error.localizedDescription). The recording is as it was."
            }
            let said = note
            await MainActor.run {
                self?.wrapping.remove(file.lastPathComponent)
                self?.recordings([:], note: said)
                then?()
            }
        }
    }

    // MARK: Shrinking

    private var shrinking: Set<String> = [] // the recordings being made smaller just now

    /// Make a recording smaller: the same picture, frame times and sound, as HEVC (StudioShrink.swift). It takes a while
    /// (a few minutes for an hour of lecture), and the page is told how far it has got. The recording is only replaced when
    /// the new file is clearly smaller and whole; the page is then sent the list of recordings, with how it went.
    private func shrink(_ file: URL, then: (() -> Void)? = nil) {
        let name = file.lastPathComponent
        guard shrinking.insert(name).inserted else { return }
        UIApplication.shared.isIdleTimerDisabled = true // the screen locking would stop the work
        Task.detached(priority: .userInitiated) { [weak self] in
            var note: String
            var lastPercent = -1
            do {
                let outcome = try await StudioShrink.shrink(file) { fraction in
                    let percent = Int(fraction * 20) * 5
                    guard percent > lastPercent else { return }
                    lastPercent = percent
                    DispatchQueue.main.async { self?.send("shrink", ["percent": percent]) }
                }
                if outcome.shrunk {
                    note = "Shrunk from \(Self.megabytes(outcome.before)) to \(Self.megabytes(outcome.after)): \(100 - outcome.after * 100 / max(1, outcome.before))% smaller."
                } else {
                    note = "Not shrunk: \(outcome.why ?? "nothing to gain")."
                }
            } catch {
                note = "The recording could not be shrunk: \(error.localizedDescription). It is as it was."
            }
            let said = note
            await MainActor.run {
                guard let self = self else { return }
                self.shrinking.remove(name)
                if self.shrinking.isEmpty, !self.recorder.isActive { UIApplication.shared.isIdleTimerDisabled = false }
                self.recordings([:], note: said)
                then?()
            }
        }
    }

    /// "850 MB", "1.2 GB".
    nonisolated private static func megabytes(_ bytes: Int) -> String {
        bytes >= 1_000_000_000 ? String(format: "%.1f GB", Double(bytes) / 1e9) : "\(max(1, bytes / 1_000_000)) MB"
    }

    /// Seconds as the recording bar's clock shows them: 0:00:42.
    nonisolated private static func clock(_ seconds: Double) -> String {
        let s = Int(seconds)
        return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }

    /// The system's share sheet for a file (a movie, an exported PDF): save to Photos or Files, another app, AirDrop.
    private func share(_ file: URL) { share([file]) }

    private func share(_ files: [URL]) {
        guard presentedViewController == nil else { return }
        let sheet = UIActivityViewController(activityItems: files, applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = view
        sheet.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.maxY - 40, width: 1, height: 1)
        present(sheet, animated: true)
    }

    @objc private func wentToBackground() {
        if recorder.isActive { stopRecording(because: "the app was no longer on screen") }
        recorder.leftScreen(true) // a mic check lets go of the microphone
    }

    // In front again (also after a system question or Control Centre, when there is nothing to do).
    @objc private func cameBack() {
        recorder.leftScreen(false)
        camera.wake()
    }

    // The iPad turned, or the app's window resized: the camera bubble must still be wholly on screen.
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        camera.place()
    }

    // MARK: The camera bubble

    private func showCamera(_ body: [String: Any]) {
        if let shape = body["shape"] as? String { camera.reshape(shape) } // a name it does not know changes nothing
        if body["on"] as? Bool == true {
            camera.turnOn()
        } else {
            camera.turnOff()
        }
    }

    // MARK: The recordings folder

    /// The recording the page means by `name`: a movie directly in the recordings folder that is
    /// not being written at the moment, and nothing else, whatever the name says.
    private func recording(named name: Any?) -> URL? {
        guard let name = name as? String, let folder = try? Recorder.folder() else { return nil }
        let file = folder.appendingPathComponent((name as NSString).lastPathComponent)
        guard file.pathExtension.lowercased() == "mov",
              file.lastPathComponent != recorder.activeFile?.lastPathComponent,
              FileManager.default.fileExists(atPath: file.path) else { return nil }
        return file
    }

    // MARK: Recently Deleted

    /// How long a deleted recording waits before it goes for good.
    private static let binKeepDays = 30.0

    /// A deleted recording waits in a folder of its own, "Recently Deleted", in the recordings' folder (the Files app shows
    /// it). When each was deleted is kept in a hidden file beside them.
    private func binFolder() -> URL? {
        guard let root = try? Recorder.folder() else { return nil }
        let folder = root.appendingPathComponent("Recently Deleted", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func binLog(_ folder: URL) -> [String: Double] {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(".deleted.json")),
              let log = try? JSONDecoder().decode([String: Double].self, from: data) else { return [:] }
        return log
    }

    private func saveBinLog(_ log: [String: Double], in folder: URL) {
        guard let data = try? JSONEncoder().encode(log) else { return }
        try? data.write(to: folder.appendingPathComponent(".deleted.json"), options: .atomic)
    }

    /// The recording in the bin that the page means by `name`: a movie in that folder and nothing else.
    private func binned(named name: Any?) -> URL? {
        guard let name = name as? String, let folder = binFolder() else { return nil }
        let file = folder.appendingPathComponent((name as NSString).lastPathComponent)
        guard file.pathExtension.lowercased() == "mov", FileManager.default.fileExists(atPath: file.path) else { return nil }
        return file
    }

    /// Into the bin. Its Studio notes (the pen's path, the intro marks) stay where they are, under its name, so that a restore finds them.
    private func moveToBin(_ file: URL) -> Bool {
        guard let folder = binFolder() else { return false }
        var target = folder.appendingPathComponent(file.lastPathComponent)
        if FileManager.default.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent(String(UUID().uuidString.prefix(6)) + " " + file.lastPathComponent)
        }
        do { try FileManager.default.moveItem(at: file, to: target) } catch { return false }
        var log = binLog(folder)
        log[target.lastPathComponent] = Date().timeIntervalSince1970 * 1000
        saveBinLog(log, in: folder)
        return true
    }

    /// Out of the bin, back among the recordings (under a new name if that one is taken).
    private func restoreFromBin(_ file: URL) -> Bool {
        guard let root = try? Recorder.folder(), let folder = binFolder() else { return false }
        var target = root.appendingPathComponent(file.lastPathComponent)
        if FileManager.default.fileExists(atPath: target.path) {
            target = root.appendingPathComponent(target.deletingPathExtension().lastPathComponent + " (restored)").appendingPathExtension(file.pathExtension)
        }
        do { try FileManager.default.moveItem(at: file, to: target) } catch { return false }
        var log = binLog(folder)
        log[file.lastPathComponent] = nil
        saveBinLog(log, in: folder)
        return true
    }

    /// Gone for good: the movie, and everything kept about it.
    private func eraseForever(_ file: URL) {
        try? FileManager.default.removeItem(at: file)
        StudioWrap.forget(file)
        if let notes = Sidecar.url(for: file) { try? FileManager.default.removeItem(at: notes) }
        if let caches = try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false) {
            try? FileManager.default.removeItem(at: caches.appendingPathComponent("RecordingPictures/" + file.lastPathComponent + ".jpg"))
        }
        if let folder = binFolder() {
            var log = binLog(folder)
            log[file.lastPathComponent] = nil
            saveBinLog(log, in: folder)
        }
    }

    /// What is in the bin, and when each was deleted. Anything that has waited its time goes first.
    private func binContents() -> [(file: URL, deleted: Double)] {
        guard let folder = binFolder() else { return [] }
        var log = binLog(folder)
        let now = Date().timeIntervalSince1970 * 1000
        let found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        var kept: [(file: URL, deleted: Double)] = []
        var changed = false
        for file in found where file.pathExtension.lowercased() == "mov" {
            if log[file.lastPathComponent] == nil { // put there by something else: it starts waiting now
                log[file.lastPathComponent] = now
                changed = true
            }
            let deleted = log[file.lastPathComponent] ?? now
            if now - deleted > Self.binKeepDays * 86_400_000 {
                eraseForever(file)
                log[file.lastPathComponent] = nil
                changed = true
                continue
            }
            kept.append((file, deleted))
        }
        if changed { saveBinLog(log, in: folder) }
        return kept
    }

    /// "1 recording", "3 recordings".
    private static func count(_ n: Int) -> String { n == 1 ? "1 recording" : "\(n) recordings" }

    /// What the page asks of recordings, then, whatever was asked (also just "list"), the list as it now stands:
    /// the recordings, and those in Recently Deleted. One at a time: play, edit, studio, wrap. Several at once (`names`):
    /// share, delete (into the bin), restore, purge (gone for good); and "emptyBin".
    private func recordings(_ body: [String: Any], note: String? = nil) {
        let names: [Any] = (body["names"] as? [Any]) ?? (body["name"].map { [$0] } ?? [])
        var message = note
        switch body["action"] as? String {
        case "delete": // the page has already asked: it goes to Recently Deleted, not for good
            let moved = names.compactMap { recording(named: $0) }.filter { moveToBin($0) }
            if !moved.isEmpty { message = "\(Self.count(moved.count)) moved to Recently Deleted. \(moved.count == 1 ? "It stays" : "They stay") there for \(Int(Self.binKeepDays)) days." }
        case "restore":
            let back = names.compactMap { binned(named: $0) }.filter { restoreFromBin($0) }
            if !back.isEmpty { message = "\(Self.count(back.count)) restored." }
        case "purge": // the page has already asked: gone for good
            let gone = names.compactMap { binned(named: $0) }
            gone.forEach { eraseForever($0) }
            if !gone.isEmpty { message = "\(Self.count(gone.count)) deleted for good." }
        case "emptyBin":
            let all = binContents().map { $0.file }
            all.forEach { eraseForever($0) }
            if !all.isEmpty { message = "Recently Deleted is empty." }
        case "share":
            let files = names.compactMap { recording(named: $0) }
            if !files.isEmpty { share(files) }
        default:
            if let file = recording(named: body["name"]) {
                switch body["action"] as? String {
                case "play":
                    if presentedViewController == nil {
                        let player = AVPlayerViewController()
                        player.player = AVPlayer(url: file)
                        present(player, animated: true) { player.player?.play() }
                    }
                case "edit": // trim and cut: VideoEditor.swift saves the result as a new recording
                    if presentedViewController == nil {
                        let editor = VideoEditor(file: file, busy: recorder.activeFile?.lastPathComponent)
                        editor.onSaved = { [weak self] in self?.recordings([:]) }
                        present(editor, animated: true)
                    }
                case "studio": // zoom on the writing, polish the voice, intro and outro, a vertical short: Studio.swift
                    if presentedViewController == nil {
                        let studio = StudioViewController(movie: file)
                        studio.onSaved = { [weak self] in self?.recordings([:]) }
                        present(studio, animated: true)
                    }
                case "wrap": // the intro and outro, on if they are off and off if they are on
                    wrap(file, add: StudioWrap.marks(for: file) == nil, introAt: body["introAt"] as? Double ?? 0)
                case "shrink": // the same recording as HEVC, about half the size: StudioShrink.swift
                    shrink(file)
                default:
                    break
                }
            }
        }

        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let active = recorder.activeFile?.lastPathComponent
        let waiting = binContents() // on this thread: it may delete what has waited its time
        let said = message
        // Picking a frame from each movie takes a moment the first time: off the main thread.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var found: [URL] = []
            if let folder = try? Recorder.folder() {
                found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
            }
            let describe = { (url: URL, deleted: Double?) -> [String: Any] in
                let values = try? url.resourceValues(forKeys: Set(keys))
                let modified = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
                var item: [String: Any] = ["name": url.lastPathComponent, "size": values?.fileSize ?? 0, "modified": modified * 1000]
                if let picture = Self.picture(of: url) { item["picture"] = "data:image/jpeg;base64," + picture.base64EncodedString() }
                if let deleted = deleted { item["deleted"] = deleted }
                return item
            }
            let files: [[String: Any]] = found
                .filter { $0.pathExtension.lowercased() == "mov" && $0.lastPathComponent != active }
                .map { url in
                    var item = describe(url, nil)
                    if let marks = StudioWrap.marks(for: url) {
                        item["wrapped"] = true
                        item["introAt"] = marks.at ?? 0
                    }
                    if StudioShrink.isShrunk(url) { item["shrunk"] = true }
                    return item
                }
            let bin: [[String: Any]] = waiting.map { describe($0.file, $0.deleted) }
            var news: [String: Any] = ["files": files, "bin": bin, "binDays": Self.binKeepDays]
            if let said = said { news["message"] = said }
            DispatchQueue.main.async { self?.send("recordings", news) }
        }
    }

    /// A small picture of a recording (a frame a second in, past its intro if it has one), made once and
    /// kept in the caches folder, which the system may empty: then it is simply made again.
    private static func picture(of movie: URL) -> Data? {
        guard let caches = try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        let folder = caches.appendingPathComponent("RecordingPictures", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let kept = folder.appendingPathComponent(movie.lastPathComponent + ".jpg")
        if let data = try? Data(contentsOf: kept) { return data }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: movie))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 270)
        let lead = StudioWrap.marks(for: movie)?.lead ?? 0
        guard let frame = (try? generator.copyCGImage(at: CMTime(seconds: lead + 1, preferredTimescale: 600), actualTime: nil))
                ?? (try? generator.copyCGImage(at: .zero, actualTime: nil)),
              let data = UIImage(cgImage: frame).jpegData(compressionQuality: 0.7) else { return nil }
        try? data.write(to: kept)
        return data
    }

    // MARK: Pasting a picture

    /// The picture on the clipboard, as the page's 'pasted' event: the picture as it was copied (a JPEG stays one),
    /// else a PNG; one over 8 MB is first made smaller. (hasImages does not make iPadOS ask whether to allow the paste.)
    private func pastePicture() {
        let board = UIPasteboard.general
        guard board.hasImages else { return send("pasted", ["message": "There is no picture on the clipboard. Copy one first."]) }
        var mime = "image/jpeg"
        var data = board.data(forPasteboardType: "public.jpeg")
        if data == nil {
            mime = "image/png"
            data = board.data(forPasteboardType: "public.png") ?? board.image?.pngData()
        }
        guard var bytes = data else { return send("pasted", ["message": "That picture could not be read."]) }
        if bytes.count > 8_000_000, let image = board.image {
            let scale = min(1, 2000 / max(image.size.width, image.size.height))
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            bytes = UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 0.85) { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
            mime = "image/jpeg"
        }
        send("pasted", ["mime": mime, "base64": bytes.base64EncodedString()])
    }

    // MARK: Messages from the page

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        // Only the app's own page may ask: never a frame inside it.
        guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
        switch message.name {
        case "saveFile": saveFile(body)
        case "recorder": record(body)
        case "recordings": recordings(body)
        case "mic": recorder.check(on: body["on"] as? Bool ?? false, enhance: body["enhance"] as? Bool ?? false)
        case "camera": showCamera(body)
        case "export": export(body)
        case "paste": pastePicture()
        case "browser": browse(body)
        case "signature": sendSignature()
        case "refresh": refreshRequest(body)
        case "shared": pageReady = true; deliverShared() // the page is up: what was shared to the app can go to it
        default: break
        }
    }

    // MARK: Files shared to the app

    private var pageReady = false
    private var waiting: [[String: Any]] = []

    /// A web page or PDF the user shared to EngiNote (or opened with it). It is copied to the shared
    /// folder at once, as the system may take the original back, and handed to the page, which fetches
    /// it from enginote://app/shared/ and imports it like a file it was given itself.
    func receive(_ urls: [URL]) {
        try? FileManager.default.createDirectory(at: WebFiles.sharedFolder, withIntermediateDirectories: true)
        for url in urls {
            let opened = url.startAccessingSecurityScopedResource()
            defer { if opened { url.stopAccessingSecurityScopedResource() } }
            let type = url.pathExtension.lowercased()
            guard ["html", "htm", "pdf"].contains(type) else { continue }
            let kept = UUID().uuidString + "." + type
            do {
                try FileManager.default.copyItem(at: url, to: WebFiles.sharedFolder.appendingPathComponent(kept))
                waiting.append(["name": url.lastPathComponent, "url": "enginote://app/shared/" + kept])
            } catch {
                send("shared", ["name": url.lastPathComponent, "error": error.localizedDescription])
            }
        }
        deliverShared()
    }

    private func deliverShared() {
        guard pageReady else { return } // the page asks for them as it starts
        for file in waiting { send("shared", file) }
        waiting.removeAll()
    }

    // MARK: How long the app's signature lasts

    /// When the signature that lets this app open runs out: the expiry date in the provisioning profile the app was
    /// installed with (a free Apple ID's lasts 7 days). The page is told as a 'signature' event, or that it is not known.
    private func sendSignature() {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)), let end = data.range(of: Data("</plist>".utf8), options: .backwards),
              let plist = try? PropertyListSerialization.propertyList(from: data.subdata(in: start.lowerBound..<end.upperBound), options: [], format: nil) as? [String: Any],
              let expires = plist["ExpirationDate"] as? Date else {
            send("signature", ["known": false])
            return
        }
        send("signature", ["known": true, "expires": expires.timeIntervalSince1970 * 1000])
    }

    // MARK: Asking the PC to refresh the app

    /// The Refresh button cannot sign the app itself (that takes the Apple ID and a signing tool, which only the PC has), and
    /// the iPad cannot call the PC over the cable. But the PC can read the app's files over the cable: so a tap leaves a small
    /// file in Documents, and the updater on the PC, which looks for it every few seconds, deletes it and does the refresh.
    /// The page asks again a little later whether the file is still there: if it is, nobody answered.
    private var refreshFile: URL? {
        try? Recorder.folder().appendingPathComponent(".refresh-request")
    }

    private func refreshRequest(_ body: [String: Any]) {
        guard let file = refreshFile else { return send("refresh", ["answer": "request", "pending": false, "problem": "the app's folder cannot be reached"]) }
        switch body["action"] as? String {
        case "request":
            do {
                try String(Date().timeIntervalSince1970).write(to: file, atomically: true, encoding: .utf8)
                send("refresh", ["answer": "request", "pending": true])
            } catch {
                send("refresh", ["answer": "request", "pending": false, "problem": error.localizedDescription])
            }
        case "giveup": // nobody answered: take the request back, so that it does not fire later
            try? FileManager.default.removeItem(at: file)
            send("refresh", ["answer": "giveup", "pending": false])
        default: // "status"
            send("refresh", ["answer": "status", "pending": FileManager.default.fileExists(atPath: file.path)])
        }
    }

    // MARK: The in-app browser

    /// The page's word on the browser: `on` with the rectangle it is to fill (the page's own coordinates, which are the web
    /// view's) and `held` if the page needs the screen for a moment; or off; or a `toast`, a message of the page's own that
    /// the browser would hide.
    private func browse(_ body: [String: Any]) {
        if let text = body["toast"] as? String {
            if browser?.isOpen == true { browser?.say(text) }
            if mirror?.isOpen == true { mirror?.say(text) }
            return
        }
        guard body["on"] as? Bool == true,
              let x = body["x"] as? Double, let y = body["y"] as? Double, let w = body["w"] as? Double, let h = body["h"] as? Double,
              w >= 100, h >= 100 else {
            browser?.close()
            mirror?.close()
            return
        }
        let rect = CGRect(x: x, y: y, width: w, height: h), held = body["held"] as? Bool ?? false
        if body["mode"] as? String == "mirror" { // the PC screen takes the browser's place, and the other way round
            browser?.close()
            if mirror == nil {
                let pane = MirrorPane()
                pane.onClose = { [weak self] in
                    self?.mirror?.close()
                    self?.send("browser", ["on": false])
                }
                view.insertSubview(pane, belowSubview: camera)
                mirror = pane
            }
            mirror?.open(at: rect, held: held)
            return
        }
        mirror?.close()
        if browser == nil {
            let pane = BrowserPane()
            pane.presenter = self
            pane.onClose = { [weak self] in
                self?.browser?.close()
                self?.send("browser", ["on": false])
            }
            view.insertSubview(pane, belowSubview: camera) // the camera bubble stays on top of it
            browser = pane
        }
        browser?.open(at: rect, held: held)
    }

    // MARK: Exporting a note as a PDF

    private func export(_ body: [String: Any]) {
        guard let name = body["name"] as? String, let html = body["html"] as? String,
              let pages = body["pages"] as? [NSNumber], !pages.isEmpty, pages.allSatisfy({ $0.doubleValue >= 1 }) else {
            send("export", ["ok": false, "message": "the note could not be read"])
            return
        }
        exporter.makePDF(html: html, heights: pages.map { CGFloat($0.doubleValue) }, under: view) { [weak self] data, problem in
            guard let self = self else { return }
            guard let data = data else {
                self.send("export", ["ok": false, "message": problem ?? "nothing was made"])
                return
            }
            // Written to a folder of its own, so that the file the user saves carries the note's name.
            // ponytail: these temporary copies are left for iPadOS to clear, as the backups are.
            let title = (name as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let file = folder.appendingPathComponent((title.isEmpty ? "Note" : title) + ".pdf")
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: file)
            } catch {
                self.send("export", ["ok": false, "message": error.localizedDescription])
                return
            }
            self.send("export", ["ok": true])
            self.share(file) // save to Files, open in another app, AirDrop
        }
    }

    // MARK: Saving a file

    private func saveFile(_ body: [String: Any]) {
        guard let name = body["name"] as? String, let text = body["text"] as? String else { return }

        // Written to a folder of its own, so that the copy the user saves carries exactly this name.
        // ponytail: these temporary copies are left for iPadOS to clear; delete them here if they ever add up.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let file = folder.appendingPathComponent((name as NSString).lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        } catch {
            let dialog = UIAlertController(title: "The backup could not be saved", message: error.localizedDescription, preferredStyle: .alert)
            dialog.addAction(UIAlertAction(title: "OK", style: .default))
            present(dialog, animated: true)
            return
        }
        // The system's "save to Files" sheet: the user picks the place, the app keeps its own copy.
        present(UIDocumentPickerViewController(forExporting: [file], asCopy: true), animated: true)
    }

    // MARK: confirm() and alert()

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        let dialog = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        dialog.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) })
        dialog.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
        present(dialog, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        let dialog = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        dialog.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        present(dialog, animated: true)
    }
}
