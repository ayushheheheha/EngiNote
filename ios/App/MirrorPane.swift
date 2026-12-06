import UIKit
import Network

/// The PC screen: the computer's screen over the note's window, sent through the USB cable by mirror/mirror.py.
/// While it is open the app listens on port 8766 of the iPad's own loopback, which is where a connection made over the
/// cable arrives (nothing on Wi-Fi can reach it); the computer connects, and sends each picture as a 4-byte length
/// and a JPEG. Being on the screen it is in a recording of the screen. Closing it stops listening, so the computer
/// stops capturing.
///
/// The page decides where it goes and whether it is there (the 'browser' message, browser.js, mode 'mirror').
/// None of this can be run off the device: it was written against the documentation and is only proven on the iPad.
final class MirrorPane: UIView {
    static let port = NWEndpoint.Port(rawValue: 8766)!
    private static let barHeight: CGFloat = 52

    /// The pane's own "Note" button was tapped: the page is told, as it owns whether the view is open.
    var onClose: (() -> Void)?
    private(set) var isOpen = false

    private let bar = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
    private let note = UIButton(type: .system)
    private let title = UILabel()
    private let picture = UIImageView()
    private let status = UILabel()
    private let toast = UILabel()
    private var toastTimer: Timer?

    private var listener: NWListener?
    private var link: NWConnection?
    private var pending = Data()
    private let decoder = DispatchQueue(label: "mirror.decode", qos: .userInteractive)
    private var decoding = false
    private var queued: Data? // the newest picture that came while one was being decoded

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        isHidden = true

        picture.contentMode = .scaleAspectFit
        addSubview(picture)

        status.font = .systemFont(ofSize: 22, weight: .medium)
        status.textColor = UIColor.white.withAlphaComponent(0.8)
        status.textAlignment = .center
        status.numberOfLines = 0
        addSubview(status)
        addSubview(bar)

        var close = UIButton.Configuration.tinted()
        close.title = "Note"
        close.image = UIImage(systemName: "square.and.pencil")
        close.imagePadding = 6
        close.cornerStyle = .capsule
        note.configuration = close
        note.accessibilityLabel = "Back to the note"
        note.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        bar.contentView.addSubview(note)

        title.text = "PC screen"
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        bar.contentView.addSubview(title)

        toast.font = .systemFont(ofSize: 15, weight: .medium)
        toast.textColor = .white
        toast.backgroundColor = UIColor.black.withAlphaComponent(0.78)
        toast.textAlignment = .center
        toast.numberOfLines = 2
        toast.layer.cornerRadius = 16
        toast.clipsToBounds = true
        toast.alpha = 0
        addSubview(toast)
    }

    required init?(coder: NSCoder) { fatalError("MirrorPane is made in code") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.bounds
        bar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: Self.barHeight)
        note.sizeToFit()
        note.frame = CGRect(x: 12, y: (Self.barHeight - 36) / 2, width: max(note.frame.width, 90), height: 36)
        title.sizeToFit()
        title.frame.origin = CGPoint(x: note.frame.maxX + 14, y: (Self.barHeight - title.frame.height) / 2)
        picture.frame = CGRect(x: 0, y: Self.barHeight, width: bounds.width, height: max(0, bounds.height - Self.barHeight))
        status.frame = picture.frame.insetBy(dx: 40, dy: 40)
        let width = min(bounds.width - 40, 520)
        toast.frame = CGRect(x: (bounds.width - width) / 2, y: bounds.height - 64, width: width, height: 44)
    }

    // MARK: Being there

    /// Show the view at `rect` (the root view's coordinates). `held`: the page has something of its own to show over it
    /// just now (a menu, the recording countdown), so it steps aside and comes back as it was.
    func open(at rect: CGRect, held: Bool) {
        frame = rect
        if !isOpen { listen() }
        if held {
            isHidden = true
            return
        }
        if isHidden {
            let fade = !isOpen
            alpha = fade ? 0 : 1
            isHidden = false
            if fade { UIView.animate(withDuration: 0.18) { self.alpha = 1 } }
        }
        isOpen = true
    }

    func close() {
        guard isOpen || !isHidden else { return }
        isOpen = false
        stop()
        UIView.animate(withDuration: 0.15, animations: { self.alpha = 0 }) { _ in
            if !self.isOpen { self.isHidden = true }
        }
    }

    /// A short message over the foot of the view: the page's own messages (a recording failed, say) would be hidden behind it.
    func say(_ text: String) {
        toast.text = text
        toastTimer?.invalidate()
        UIView.animate(withDuration: 0.15) { self.toast.alpha = 1 }
        toastTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
            UIView.animate(withDuration: 0.3) { self?.toast.alpha = 0 }
        }
    }

    @objc private func closeTapped() { onClose?() }

    // MARK: The cable

    private func waiting(_ text: String) {
        picture.image = nil
        status.text = text
        status.isHidden = false
    }

    private func listen() {
        stop()
        waiting("Waiting for your computer…\n\nPlug the iPad in with the cable and run start-mirror.bat on the computer.")
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: Self.port)
        guard let listener = try? NWListener(using: parameters) else {
            return waiting("EngiNote could not start waiting for the computer.")
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.waiting("EngiNote could not start waiting for the computer.") }
        }
        listener.start(queue: .main)
        self.listener = listener
    }

    private func stop() {
        listener?.cancel()
        link?.cancel()
        listener = nil
        link = nil
        pending = Data()
        queued = nil
    }

    private func accept(_ connection: NWConnection) {
        link?.cancel() // a newer connection from the computer replaces an older one
        link = connection
        pending = Data()
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self = self, let connection = connection, self.link === connection else { return }
            switch state {
            case .ready: self.status.isHidden = true
            case .failed, .cancelled:
                self.link = nil
                if self.isOpen { self.waiting("Waiting for your computer…\n\nPlug the iPad in with the cable and run start-mirror.bat on the computer.") }
            default: break
            }
        }
        connection.start(queue: .main)
        receive(on: connection)
    }

    private func receive(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self, weak connection] data, _, finished, error in
            guard let self = self, let connection = connection, self.link === connection else { return }
            if let data = data { self.take(data) }
            if finished || error != nil {
                connection.cancel()
                return
            }
            self.receive(on: connection)
        }
    }

    /// Cut the pictures out of what has arrived and show the newest; when the iPad was slow and several are waiting,
    /// the older ones are skipped rather than shown late.
    private func take(_ data: Data) {
        pending.append(data)
        var newest: Data?
        while pending.count >= 4 {
            let size = pending.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            guard size > 0, size < 32 << 20 else { // not what the computer sends: drop the connection
                link?.cancel()
                return
            }
            guard pending.count >= 4 + size else { break }
            newest = pending.subdata(in: pending.startIndex + 4 ..< pending.startIndex + 4 + size)
            pending.removeSubrange(pending.startIndex ..< pending.startIndex + 4 + size)
        }
        if let newest = newest { show(newest) }
    }

    /// Decode off the main thread (the note's pen is drawn there); a picture that comes while one is being decoded waits,
    /// and is replaced by a newer one, so the view never falls behind.
    private func show(_ data: Data) {
        if decoding {
            queued = data
            return
        }
        decoding = true
        decoder.async { [weak self] in
            let image = UIImage(data: data)?.preparingForDisplay()
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let image = image, self.isOpen { self.picture.image = image }
                self.decoding = false
                if let next = self.queued {
                    self.queued = nil
                    self.show(next)
                }
            }
        }
    }
}
