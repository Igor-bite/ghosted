import AVFoundation
import os.log
import SoundAnalysis
import VanishCore

private let log = Logger(subsystem: "com.vanishcam.Vanish", category: "snap")

/// Listens to the microphone with Apple's built-in sound classifier and reports finger snaps.
final class SnapDetector: NSObject, SNResultsObserving {
    var onSnap: (() -> Void)?
    var threshold: Double = 0.8

    private var engine: AVAudioEngine?
    private var analyzer: SNAudioStreamAnalyzer?
    private let analysisQueue = DispatchQueue(label: "vanish.snap.analysis")
    private var gate = GestureGate(holdDuration: 0, cooldown: 2)
    private var configObserver: NSObjectProtocol?
    /// Set by `start`, cleared by `stop`; retries after an audio device change only run while set.
    private var wanted = false

    /// Listening is on (the engine may be restarting after an audio device change).
    var isRunning: Bool { wanted }

    func start() throws {
        guard !wanted else { return }
        try startEngine()
        wanted = true
    }

    func stop() {
        wanted = false
        stopEngine()
    }

    private func startEngine() throws {
        guard engine == nil else { return }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        // During a device switch (e.g. AirPods entering call mode) the input briefly has no format;
        // installing a tap then raises an exception.
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "SnapDetector", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "The microphone is not available right now.")])
        }
        let analyzer = SNAudioStreamAnalyzer(format: format)
        let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
        request.overlapFactor = 0.75
        try analyzer.add(request, withObserver: self)
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [analysisQueue] buffer, when in
            analysisQueue.async { analyzer.analyze(buffer, atAudioFramePosition: when.sampleTime) }
        }
        try engine.start()
        self.engine = engine
        self.analyzer = analyzer
        // AVAudioEngine stops itself when the input device or its format changes: start over.
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                                object: engine, queue: .main) { [weak self] _ in
            guard let self else { return }
            log.info("Audio configuration changed, restarting snap detection")
            self.stopEngine()
            self.restartEngine(attempt: 1)
        }
    }

    /// The new device may not be ready at once: retry a few times, a second apart.
    private func restartEngine(attempt: Int) {
        guard wanted, engine == nil else { return }
        do {
            try startEngine()
        } catch {
            guard attempt < 5 else {
                log.error("Snap detection stopped: \(error.localizedDescription, privacy: .public)")
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.restartEngine(attempt: attempt + 1) }
        }
    }

    private func stopEngine() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        analysisQueue.async { [analyzer] in analyzer?.removeAllRequests() }
        analyzer = nil
    }

    /// Any other trigger starts the cooldown.
    func noteTrigger() {
        let now = ProcessInfo.processInfo.systemUptime
        analysisQueue.async { self.gate.noteTrigger(now: now) }
    }

    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let result = result as? SNClassificationResult else { return }
        let confidence = result.classification(forIdentifier: "finger_snapping")?.confidence ?? 0
        let now = ProcessInfo.processInfo.systemUptime
        if gate.update(detected: confidence >= threshold, now: now) {
            log.info("Snap detected (\(confidence, privacy: .public))")
            DispatchQueue.main.async { self.onSnap?() }
        }
    }

    func request(_ request: SNRequest, didFailWithError error: Error) {
        log.error("Sound analysis failed: \(error.localizedDescription, privacy: .public)")
    }
}
