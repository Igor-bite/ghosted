import AppKit
import AVFoundation
import ImageIO
import Combine
import ServiceManagement
import VanishCore
import os.log

private let log = Logger(subsystem: "com.vanishcam.Vanish", category: "app")

/// Coordinates settings, the extension, the pipeline and triggers. Main actor.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    enum RoomCaptureState: Equatable {
        case idle
        case countdown(Int)
        case capturing
        case done(Pipeline.RoomCaptureOutcome)
    }

    let settings = AppSettings()
    let installer = ExtensionInstaller()
    let preview = PreviewSink()
    let backgrounds = BackgroundLibrary()
    private(set) var pipeline: Pipeline?

    @Published private(set) var status = Pipeline.Status()
    @Published private(set) var clients: ClientInfo?
    @Published private(set) var devicePresent = false
    @Published private(set) var cameras: [CameraInfo] = []
    @Published private(set) var cameraAuthorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    @Published var previewOpen = false {
        didSet {
            preview.isActive = previewOpen
            updateDemand()
        }
    }
    /// Selected tab of the main window.
    @Published var mainTab: MainTab = .studio
    @Published private(set) var roomCapture: RoomCaptureState = .idle
    @Published private(set) var message: String?
    @Published private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published private(set) var hotKeyFailed = false
    /// Thumbnail of the captured empty room, if any.
    @Published private(set) var roomThumbnail: NSImage?
    /// macOS video effects turned on for Ghosted (Control Center → Video Effects). See CameraCapture.
    @Published private(set) var systemEffects: [SystemVideoEffect] = []

    private var hotKey: HotKey?
    private let snap = SnapDetector()
    private var pollTimer: Timer?
    private var cameraWatcher: CameraWatcher?
    private var cancellables: Set<AnyCancellable> = []
    private var messageTask: Task<Void, Never>?
    private let notifier = StateNotifier()
    /// Last vanished/present state the user was told about (nil until the pipeline reports).
    private var announcedHidden: Bool?

    private init() {
        pipeline = Pipeline(restoreHidden: settings.lastHidden)
        guard let pipeline else {
            message = String(localized: "Metal is not available on this Mac.")
            return
        }
        announcedHidden = settings.lastHidden
        pipeline.onStatus = { [weak self] s in
            guard let self else { return }
            let wasRunning = self.status.running
            self.status = s
            if self.settings.lastHidden != s.targetHidden { self.settings.lastHidden = s.targetHidden }
            // Announce the resting state, not the start of the animation.
            if s.settled { self.announceStateIfChanged(hidden: s.targetHidden) }
            if wasRunning != s.running {
                self.updateSnap()
                self.refreshSystemEffects()
            }
        }
        pipeline.onNeedsRoomPlate = { [weak self] in
            self?.flash(String(localized: "Capture the empty room first."))
        }
        pipeline.onGestureTrigger = { [weak self] in self?.toggle(fromGesture: true) }
        pipeline.onFrame = { [weak self] pb in self?.preview.push(pb) }
        pipeline.capture.onDevicesChanged = { [weak self] in self?.refreshCameras() }
        pipeline.selectCamera(settings.cameraID)

        snap.onSnap = { [weak self] in self?.toggle(fromGesture: true) }
        // Snap trigger is opt-in: never touch the microphone (and never prompt) at launch
        // unless access was already granted when the user turned it on.
        if settings.snapEnabled && !Self.micAuthorized { settings.snapEnabled = false }

        settings.objectWillChange
            .debounce(for: .milliseconds(50), scheduler: RunLoop.main)
            .sink { [weak self] in self?.applySettings() }
            .store(in: &cancellables)
        applySettings()
        refreshCameras()
        refreshRoomThumbnail()

        // Call apps opening or closing Ghosted Camera arrive as CMIO notifications; the timer is only a
        // fallback (and refreshes settings that change in System Settings).
        cameraWatcher = CameraWatcher { [weak self] in
            MainActor.assumeIsolated { self?.poll() }
        }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        pollTimer?.tolerance = 1
        poll()
        // Keep the installed camera extension in step with this app: after an update the old one stays
        // active until an activation request is made. macOS replaces it only if the bundled version differs.
        if installer.isInAppsFolder && devicePresent { installer.activate() }
    }

    // MARK: Actions

    func toggle(fromGesture: Bool = false) {
        if !fromGesture { snap.noteTrigger() }
        pipeline?.trigger()
    }

    func selectCamera(_ id: String?) {
        settings.cameraID = id
        pipeline?.selectCamera(id)
    }

    func requestCameraAccess() {
        // Once denied, macOS never asks again: send the user to the privacy pane instead.
        let current = AVCaptureDevice.authorizationStatus(for: .video)
        if current == .denied || current == .restricted {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
            return
        }
        AVCaptureDevice.requestAccess(for: .video) { granted in
            Task { @MainActor in
                self.cameraAuthorized = granted
                self.refreshCameras()
                self.updateDemand()
            }
        }
    }

    func startRoomCapture() {
        guard roomCapture == .idle || isRoomCaptureDone else { return }
        Task {
            for n in stride(from: 5, through: 1, by: -1) {
                roomCapture = .countdown(n)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            roomCapture = .capturing
            updateDemand()
            pipeline?.captureRoom { [weak self] outcome in
                guard let self else { return }
                self.roomCapture = .done(outcome)
                self.refreshRoomThumbnail()
                self.updateDemand()
            }
        }
        updateDemand()
    }

    func resetRoomCaptureState() {
        if isRoomCaptureDone { roomCapture = .idle }
    }

    private var isRoomCaptureDone: Bool {
        if case .done = roomCapture { return true }
        return false
    }

    // MARK: Backgrounds

    /// nil = empty-room snapshot.
    func selectBackground(_ id: String?) {
        settings.backgroundID = id
    }

    /// Lets the user pick an image file, adds it to the library and selects it.
    func addBackgroundFromFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose an image for the virtual background")
        bringToFront()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            selectBackground(try backgrounds.add(from: url))
        } catch {
            flash(String(localized: "This file can’t be used as a background."))
        }
    }

    func removeBackground(_ id: String) {
        if settings.backgroundID == id { selectBackground(nil) }
        backgrounds.remove(id: id)
    }

    var backgroundName: String {
        backgrounds.item(id: settings.backgroundID)?.name ?? String(localized: "Room snapshot")
    }

    private func refreshRoomThumbnail() {
        guard let src = CGImageSourceCreateWithURL(RoomPlateStore.imageURL as CFURL, nil),
              let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 320,
              ] as CFDictionary)
        else { roomThumbnail = nil; return }
        roomThumbnail = NSImage(cgImage: thumb, size: NSSize(width: 160, height: 90))
    }

    private var appliedBackgroundID: String??

    private func applyBackground() {
        let id = settings.backgroundID
        guard appliedBackgroundID != .some(id) else { return }
        appliedBackgroundID = .some(id)
        guard let id else { pipeline?.setVirtualBackground(nil); return }
        guard let image = backgrounds.image(for: id) else {
            // Missing file (deleted outside the app): fall back to the room snapshot.
            settings.backgroundID = nil
            return
        }
        pipeline?.setVirtualBackground(image)
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            flash(error.localizedDescription)
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func setSnapEnabled(_ on: Bool) {
        guard on else { settings.snapEnabled = false; return }
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            Task { @MainActor in
                self.settings.snapEnabled = granted
                if !granted { self.flash(String(localized: "Microphone access is needed for snap detection.")) }
            }
        }
    }

    // MARK: Internals

    private func applySettings() {
        applyBackground()
        pipeline?.setConfig(.init(effect: settings.effectStyle,
                                  hybridRoom: settings.hybridRoom,
                                  effectDuration: settings.effectDuration,
                                  vSignEnabled: settings.vSignEnabled))
        if hotKey == nil || hotKeyShortcut != settings.shortcut {
            hotKey = nil
            hotKey = HotKey(settings.shortcut) { [weak self] in self?.toggle() }
            hotKeyShortcut = settings.shortcut
            hotKeyFailed = hotKey == nil
        }
        snap.threshold = settings.snapThreshold
        updateSnap()
    }

    /// The sound classifier runs on every microphone buffer: listen only while the camera is in use
    /// (a call or the Studio preview), not all the time the app sits in the menu bar.
    private func updateSnap() {
        let wanted = settings.snapEnabled && Self.micAuthorized && status.running
        if wanted && !snap.isRunning {
            do { try snap.start() } catch { flash(error.localizedDescription) }
        } else if !wanted && snap.isRunning {
            snap.stop()
        }
    }

    // MARK: State notifications

    /// Tells the user when they vanish or appear, so a shortcut or gesture pressed during a call
    /// is confirmed even when Ghosted is not on screen.
    private func announceStateIfChanged(hidden: Bool) {
        guard announcedHidden != hidden else { return }
        announcedHidden = hidden
        guard settings.notifyStateChanges else { return }
        notifier.post(hidden: hidden)
    }

    func setNotifyStateChanges(_ on: Bool) {
        settings.notifyStateChanges = on
        if on { notifier.requestAuthorization() }
    }

    // MARK: System video effects

    func showSystemEffectsPanel() {
        CameraCapture.showSystemEffectsPanel()
    }

    /// Effects only matter while the camera runs; reading them then keeps the warning current
    /// (the user may switch them off in Control Center at any time).
    private func refreshSystemEffects() {
        guard status.running else { return }
        let e = pipeline?.capture.activeSystemEffects() ?? []
        guard e != systemEffects else { return }
        systemEffects = e
        log.info("System video effects on: \(e.map(\.rawValue).joined(separator: ","), privacy: .public)")
    }
    private var hotKeyShortcut: Shortcut?

    private static var micAuthorized: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    /// Assigning a @Published property re-renders every view that observes the model, even when
    /// the value is the same: only assign on change.
    private func poll() {
        let device = VirtualCameraSink.findDevice()
        if devicePresent != (device != nil) { devicePresent = device != nil }
        if device != nil { installer.markInstalledIfUnknown() }
        let c = device.flatMap(VirtualCameraSink.readClients(device:))
        if c != clients { clients = c }
        let authorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        if authorized != cameraAuthorized { cameraAuthorized = authorized }
        let login = SMAppService.mainApp.status == .enabled
        if login != launchAtLogin { launchAtLogin = login }
        refreshSystemEffects()
        updateDemand()
    }

    private func refreshCameras() {
        cameras = CameraCapture.cameraList()
    }

    private func updateDemand() {
        let roomBusy: Bool
        switch roomCapture {
        case .countdown, .capturing: roomBusy = true
        default: roomBusy = false
        }
        let watched = (clients?.count ?? 0) > 0
        pipeline?.setRunning(cameraAuthorized && (watched || previewOpen || roomBusy))
    }

    func flash(_ text: String) {
        message = text
        NSSound.beep()
        messageTask?.cancel()
        messageTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled { message = nil }
        }
        notifier.post(message: text)
    }

    var consumerName: String? {
        guard let c = clients, c.count > 0 else { return nil }
        return c.signingID.map(ClientInfo.friendlyName(for:))
    }
}
