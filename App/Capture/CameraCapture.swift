import AVFoundation
import CoreMedia
import os.log

private let log = Logger(subsystem: "com.vanishcam.Vanish", category: "capture")

enum SystemVideoEffect: String {
    case portrait, studioLight, backgrounds, reactions

    var title: String {
        switch self {
        case .portrait: return String(localized: "Portrait")
        case .studioLight: return String(localized: "Studio Light")
        case .backgrounds: return String(localized: "Backgrounds")
        case .reactions: return String(localized: "Reactions")
        }
    }
}

struct CameraInfo: Identifiable, Hashable {
    let id: String   // AVCaptureDevice.uniqueID
    let name: String
}

/// Physical camera capture. Delivers frames on `frameQueue` in the camera's native bi-planar YCbCr
/// when available (converted on the GPU by `CameraConverter`), else BGRA.
final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let frameQueue = DispatchQueue(label: "vanish.capture.frames", qos: .userInteractive)
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    var onDevicesChanged: (() -> Void)?

    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "vanish.capture.session")
    private var input: AVCaptureDeviceInput?
    /// Written on `sessionQueue`, read from the frame queue and the main thread.
    private(set) var currentDevice: AVCaptureDevice? {
        get { deviceLock.lock(); defer { deviceLock.unlock() }; return _currentDevice }
        set { deviceLock.lock(); _currentDevice = newValue; deviceLock.unlock() }
    }
    private var _currentDevice: AVCaptureDevice?
    private let deviceLock = NSLock()
    private var observers: [NSObjectProtocol] = []

    override init() {
        super.init()
        // Native YCbCr skips AVFoundation's own per-frame conversion to BGRA.
        let format = CameraConverter.supportedFormats.first { output.availableVideoPixelFormatTypes.contains($0) }
            ?? kCVPixelFormatType_32BGRA
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: format]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: frameQueue)
        if session.canAddOutput(output) { session.addOutput(output) }

        // Keep Center Stage from reframing the shot (it would invalidate the room snapshot).
        AVCaptureDevice.centerStageControlMode = .app
        AVCaptureDevice.isCenterStageEnabled = false

        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            self.onDevicesChanged?()
            if let dev = note.object as? AVCaptureDevice, dev.uniqueID == self.currentDevice?.uniqueID {
                log.info("Active camera disconnected, falling back to default")
                self.select(uniqueID: nil)
            }
        })
        observers.append(nc.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: .main) { [weak self] _ in
            self?.onDevicesChanged?()
        })
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    // MARK: Devices

    static func availableDevices() -> [AVCaptureDevice] {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera]
        if #available(macOS 14.0, *) {
            types += [.external, .continuityCamera]
        } else {
            types += [.externalUnknown]
        }
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified)
            .devices
            .filter { !isVanishCamera($0) }
    }

    static func isVanishCamera(_ d: AVCaptureDevice) -> Bool {
        d.localizedName == VanishConstants.deviceName || d.modelID == VanishConstants.deviceModel
            || d.uniqueID == VanishConstants.deviceID.uuidString
    }

    static func cameraList() -> [CameraInfo] {
        availableDevices().map { CameraInfo(id: $0.uniqueID, name: $0.localizedName) }
    }

    /// Select a camera by uniqueID (nil = system default / first available).
    func select(uniqueID: String?) {
        sessionQueue.async { [self] in
            let devices = Self.availableDevices()
            let device = devices.first { $0.uniqueID == uniqueID }
                ?? AVCaptureDevice.default(for: .video).flatMap { Self.isVanishCamera($0) ? nil : $0 }
                ?? devices.first
            guard let device, device.uniqueID != currentDevice?.uniqueID || input == nil else { return }
            session.beginConfiguration()
            if let input { session.removeInput(input) }
            input = nil
            do {
                let newInput = try AVCaptureDeviceInput(device: device)
                if session.canAddInput(newInput) {
                    session.addInput(newInput)
                    input = newInput
                    currentDevice = device
                }
            } catch {
                log.error("Cannot open camera \(device.localizedName, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
            if session.canSetSessionPreset(.hd1280x720) {
                session.sessionPreset = .hd1280x720
            } else {
                session.sessionPreset = .high
            }
            session.commitConfiguration()
            if let device = currentDevice { Self.capFrameRate(device) }
        }
    }

    var currentDeviceID: String? { currentDevice?.uniqueID }

    // MARK: Running

    func start() {
        sessionQueue.async { [self] in
            if input == nil { selectSync() }
            if !session.isRunning {
                session.startRunning()
                // Starting may re-apply the preset's frame rate: cap again once running.
                if let device = currentDevice { Self.capFrameRate(device) }
            }
        }
    }

    func stop() {
        sessionQueue.async { [self] in
            if session.isRunning { session.stopRunning() }
        }
    }

    private func selectSync() {
        let device = AVCaptureDevice.default(for: .video).flatMap { Self.isVanishCamera($0) ? nil : $0 }
            ?? Self.availableDevices().first
        guard let device, let newInput = try? AVCaptureDeviceInput(device: device) else { return }
        session.beginConfiguration()
        if session.canAddInput(newInput) {
            session.addInput(newInput)
            input = newInput
            currentDevice = device
        }
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
        session.commitConfiguration()
        Self.capFrameRate(device)
    }

    /// The virtual camera runs at `VanishConstants.fps`: frames above that are rendered and then dropped.
    /// Continuity Camera and some USB cameras deliver 60 fps by default, which doubles the work.
    private static func capFrameRate(_ device: AVCaptureDevice) {
        let target = CMTime(value: 1, timescale: VanishConstants.fps)
        let fps = Double(VanishConstants.fps)
        guard device.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= fps && fps <= $0.maxFrameRate })
        else { return }
        do {
            try device.lockForConfiguration()
            device.activeVideoMinFrameDuration = target
            device.unlockForConfiguration()
        } catch {
            log.debug("Cannot cap frame rate: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: System video effects

    /// macOS video effects the user turned on for this app in Control Center → Video Effects that the
    /// current camera format actually runs. They process every captured frame (face/body detection,
    /// person segmentation, relighting) and cost more than the whole Ghosted pipeline; they also alter
    /// the frame the room snapshot is matched to. Apps cannot switch them off, only show the system panel.
    func activeSystemEffects() -> [SystemVideoEffect] {
        guard let format = currentDevice?.activeFormat else { return [] }
        var out: [SystemVideoEffect] = []
        if AVCaptureDevice.isPortraitEffectEnabled && format.isPortraitEffectSupported { out.append(.portrait) }
        if AVCaptureDevice.isStudioLightEnabled && format.isStudioLightSupported { out.append(.studioLight) }
        if #available(macOS 15.0, *), AVCaptureDevice.isBackgroundReplacementEnabled && format.isBackgroundReplacementSupported {
            out.append(.backgrounds)
        }
        if #available(macOS 14.0, *), AVCaptureDevice.reactionEffectGesturesEnabled && format.reactionEffectsSupported {
            out.append(.reactions)
        }
        return out
    }

    static func showSystemEffectsPanel() {
        AVCaptureDevice.showSystemUserInterface(.videoEffects)
    }

    /// Lock exposure & white balance (best effort) so the room snapshot keeps matching the live frame.
    func setAutoAdjustmentsLocked(_ locked: Bool) {
        sessionQueue.async { [self] in
            guard let device = currentDevice else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if locked {
                    if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
                    if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
                } else {
                    if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
                    if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
                }
            } catch {
                log.debug("Cannot lock camera configuration: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: Delegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        onFrame?(pb, CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }
}
