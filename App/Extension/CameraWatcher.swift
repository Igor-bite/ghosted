import CoreMediaIO
import Foundation
import os.log

private let log = Logger(subsystem: "com.vanishcam.Vanish", category: "watcher")

/// Reports, on the main queue, when CMIO devices appear or disappear and when the Ghosted Camera's
/// client list (the extension's "vcli" property) changes, so the app reacts at once to a call app
/// opening the camera instead of waiting for its next poll.
final class CameraWatcher {
    private let onChange: () -> Void
    private var devicesListener: CMIOObjectPropertyListenerBlock?
    private var clientsListener: CMIOObjectPropertyListenerBlock?
    private var watchedDevice: CMIOObjectID?

    private static var devicesAddress = CMIOObjectPropertyAddress(
        mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
        mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
        mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))

    private static var clientsAddress = CMIOObjectPropertyAddress(
        mSelector: VanishConstants.clientsPropertySelector,
        mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
        mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
        let block: CMIOObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.attachToDevice()
            self?.onChange()
        }
        var addr = Self.devicesAddress
        if CMIOObjectAddPropertyListenerBlock(CMIOObjectID(kCMIOObjectSystemObject), &addr, .main, block) == noErr {
            devicesListener = block
        } else {
            log.error("Cannot listen for camera device changes")
        }
        attachToDevice()
    }

    deinit {
        detachFromDevice()
        if let devicesListener {
            var addr = Self.devicesAddress
            CMIOObjectRemovePropertyListenerBlock(CMIOObjectID(kCMIOObjectSystemObject), &addr, .main, devicesListener)
        }
    }

    /// Follows the Ghosted Camera device: it appears after the extension is installed and gets a new
    /// object ID when the extension is replaced.
    private func attachToDevice() {
        let device = VirtualCameraSink.findDevice()
        guard device != watchedDevice else { return }
        detachFromDevice()
        guard let device else { return }
        var addr = Self.clientsAddress
        guard CMIOObjectHasProperty(device, &addr) else { return }
        let block: CMIOObjectPropertyListenerBlock = { [weak self] _, _ in
            log.debug("Ghosted Camera clients changed")
            self?.onChange()
        }
        if CMIOObjectAddPropertyListenerBlock(device, &addr, .main, block) == noErr {
            clientsListener = block
            watchedDevice = device
        } else {
            log.error("Cannot listen for Ghosted Camera clients")
        }
    }

    private func detachFromDevice() {
        if let watchedDevice, let clientsListener {
            var addr = Self.clientsAddress
            CMIOObjectRemovePropertyListenerBlock(watchedDevice, &addr, .main, clientsListener)
        }
        watchedDevice = nil
        clientsListener = nil
    }
}
