import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var installer: ExtensionInstaller
    @State private var recording = false
    @State private var monitor: Any?
    @State private var shortcutError: String?
    @State private var confirmRemove = false

    var body: some View {
        Form {
            Section {
                EffectPicker(selection: $settings.effectStyle)
                    .padding(.vertical, 4)
                HStack {
                    Text("Duration")
                    Slider(value: $settings.effectDuration, in: 1...3, step: 0.1)
                    Text(String(format: "%.1f s", settings.effectDuration)).monospacedDigit().frame(width: 44)
                }
            } header: {
                Label("Effect", systemImage: "sparkles")
            }

            Section {
                BackgroundPicker(library: model.backgrounds)
                    .padding(.vertical, 4)
                if settings.backgroundID == nil {
                    Picker("Background while vanished", selection: $settings.hybridRoom) {
                        Text("Full replacement (recommended)").tag(false)
                        Text("Live room").tag(true)
                    }
                    Text(settings.hybridRoom
                         ? "Live room keeps lights and windows moving, but a faint outline of your silhouette may remain — especially with a virtual background."
                         : "The whole frame is replaced with the room snapshot. Nothing of you stays visible, even with a virtual background.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("You appear over this background and dissolve into it. No room snapshot needed.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Label("Background", systemImage: "photo.on.rectangle.angled")
            }

            Section {
                HStack {
                    Text("Shortcut")
                    Spacer()
                    Button(recording ? String(localized: "Press keys…") : settings.shortcut.display) {
                        recording ? stopRecording() : startRecording()
                    }
                    .monospaced()
                    .buttonStyle(.bordered)
                    .tint(recording ? Brand.violet : nil)
                    Button("Reset") { settings.shortcut = .default }
                }
                if let shortcutError { Text(shortcutError).font(.caption).foregroundStyle(.red) }
                if model.hotKeyFailed {
                    Text("This shortcut is taken by another app. Choose a different one.")
                        .font(.caption).foregroundStyle(.red)
                }
                Toggle("Vanish on finger snap", isOn: Binding(get: { settings.snapEnabled },
                                                               set: { model.setSnapEnabled($0) }))
                if settings.snapEnabled {
                    HStack {
                        Text("Snap sensitivity")
                        Slider(value: Binding(get: { 1.6 - settings.snapThreshold },
                                              set: { settings.snapThreshold = 1.6 - $0 }),
                               in: 0.65...0.95)
                    }
                }
                Toggle("Vanish on “V” gesture (hold 0.5 s)", isOn: $settings.vSignEnabled)
                Toggle("Notify when I vanish or appear", isOn: Binding(get: { settings.notifyStateChanges },
                                                                       set: { model.setNotifyStateChanges($0) }))
            } header: {
                Label("Trigger", systemImage: "bolt.fill")
            }

            Section {
                Picker("Camera", selection: Binding(get: { settings.cameraID ?? "" },
                                                    set: { model.selectCamera($0.isEmpty ? nil : $0) })) {
                    Text("System default").tag("")
                    ForEach(model.cameras) { Text($0.name).tag($0.id) }
                }
                Toggle("Open Ghosted at login", isOn: Binding(get: { model.launchAtLogin },
                                                              set: { model.setLaunchAtLogin($0) }))
                VStack(alignment: .leading, spacing: 4) {
                    Button("Remove Ghosted Camera from this Mac…", role: .destructive) { confirmRemove = true }
                    Text("Do this before deleting the app.").font(.caption).foregroundStyle(.secondary)
                }
                LabeledContent("Version") { Text(verbatim: Brand.version).monospacedDigit() }
            } header: {
                Label("General", systemImage: "gearshape.fill")
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Remove Ghosted Camera?", isPresented: $confirmRemove) {
            Button("Remove", role: .destructive) { installer.deactivate() }
        } message: {
            Text("Call apps will no longer see Ghosted Camera. You can reinstall it from the Setup tab.")
        }
        .onDisappear { stopRecording() }
    }

    private func startRecording() {
        shortcutError = nil
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { stopRecording(); return nil } // Esc
            guard let s = Shortcut(event: event) else { return nil }
            if s.isAllowed {
                settings.shortcut = s
            } else {
                shortcutError = String(localized: "Use ⌃ or ⌘ in the shortcut — macOS blocks ⌥-only global shortcuts.")
            }
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        recording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
