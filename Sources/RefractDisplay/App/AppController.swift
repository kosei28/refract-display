import Foundation
import AppKit
import CoreGraphics
import Metal
import Combine

struct AppliedSessionSettings: Equatable {
    var preset: DisplayPreset
    var bezelGapPixels: Double
    var targetDisplayID: CGDirectDisplayID?
    var useHiDPI: Bool
    var useExclusiveCapture: Bool
}

@MainActor
final class AppController: ObservableObject {
    // MARK: - Published Draft UI State (NOT persisted until Start / Apply)
    @Published var isRunning: Bool = false
    @Published var isTransitioning: Bool = false
    @Published var statusMessage: String = "停止中"
    @Published var errorMessage: String?

    @Published var customPresets: [DisplayPreset] = [] {
        didSet { saveCustomPresets() }
    }
    @Published var selectedPresetID: String = DisplayPreset.defaultPresetID
    @Published var useHiDPI: Bool = true
    @Published var bezelGapPixels: Double = 10
    @Published var useExclusiveCapture: Bool = false

    @Published var hasScreenRecordingPermission: Bool = false
    @Published var hasAccessibilityPermission: Bool = false

    @Published var physicalDisplays: [PhysicalDisplayInfo] = []
    @Published var selectedTargetDisplayID: CGDirectDisplayID?

    /// Snapshot of settings currently applied to the running session.
    @Published private(set) var appliedSettings: AppliedSessionSettings?

    // MARK: - Core Components
    let metalDevice: MTLDevice
    let frameStore: FrameStore

    private let virtualDisplayManager = VirtualDisplayManager()
    private let isolationManager = IsolationManager()
    private let captureManager: ScreenCaptureManager
    private let outputController: OutputWindowController

    private var reconfigTask: Task<Void, Never>?
    private var resumeWorkItem: DispatchWorkItem?
    private var screenParamsObserver: NSObjectProtocol?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var permissionPollTimer: Timer?
    private var lastArrangedPhysicalIDs: Set<CGDirectDisplayID> = []
    private let screenRecordingPromptedKey = "didPromptScreenRecording"
    private var isLoadingPreferences = false
    private var isSuspendedForSystemEvent = false
    private var suspendedSettings: AppliedSessionSettings?
    private var isSystemAsleep = false
    private var isScreenAsleep = false
    private var isScreenLocked = false

    private enum PrefKey {
        static let presetID = "pref.selectedPresetID"
        static let customPresets = "pref.customPresetsJSON"
        static let hiDPI = "pref.useHiDPI"
        static let bezelGap = "pref.bezelGapPixels"
        static let exclusiveCapture = "pref.useExclusiveCapture"
        static let targetDisplayName = "pref.targetDisplayName"
    }
    private var preferredTargetDisplayName: String?

    var onStateChanged: (() -> Void)?
    var onSessionStarted: (() -> Void)?

    init() {
        guard let device = MTLCreateSystemDefaultDevice() else {
            fatalError("Metal is not supported on this Mac.")
        }
        self.metalDevice = device
        self.frameStore = FrameStore(device: device)
        self.captureManager = ScreenCaptureManager(frameStore: frameStore)
        self.outputController = OutputWindowController(device: device, frameStore: frameStore)

        AppLogger.log("Refract Display initialized")

        loadAppliedPreferences()

        isolationManager.onEmergencyEscape = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.stopSession()
            }
        }
        captureManager.onStreamError = { [weak self] index, err in
            Task { @MainActor [weak self] in
                guard let self = self,
                      self.isRunning,
                      !self.isSuspendedForSystemEvent,
                      !self.isScreenLocked,
                      !self.isSystemAsleep,
                      !self.isScreenAsleep else { return }
                self.errorMessage = "キャプチャエラー（画面 #\(index + 1)）: \(err.localizedDescription)"
            }
        }

        refreshPermissions()
        refreshPhysicalDisplays()
        registerDisplayReconfigurationCallback()
        setupSystemLifecycleObservers()

        screenParamsObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self,
                      self.isRunning,
                      !self.isTransitioning,
                      !self.isSuspendedForSystemEvent else { return }
                self.repositionOutputWindows()
            }
        }
    }

    // MARK: - Presets

    var allPresets: [DisplayPreset] {
        DisplayPreset.builtInPresets + customPresets
    }

    var selectedPreset: DisplayPreset {
        allPresets.first(where: { $0.id == selectedPresetID }) ?? DisplayPreset.builtInPresets[0]
    }

    var currentDraftSettings: AppliedSessionSettings {
        AppliedSessionSettings(
            preset: selectedPreset,
            bezelGapPixels: bezelGapPixels,
            targetDisplayID: effectiveDraftTargetDisplayID,
            useHiDPI: useHiDPI,
            useExclusiveCapture: useExclusiveCapture
        )
    }

    var hasPendingChanges: Bool {
        guard isRunning, let applied = appliedSettings else { return false }
        return currentDraftSettings != applied
    }

    /// Config rendered in the live preview: shows actual running layout when active, or draft layout when stopped.
    var previewCompositorConfig: CompositorConfig {
        if isRunning, let applied = appliedSettings {
            return CompositorConfig(
                preset: applied.preset,
                bezelGapPixels: Float(applied.bezelGapPixels)
            )
        }
        return CompositorConfig(
            preset: selectedPreset,
            bezelGapPixels: Float(bezelGapPixels)
        )
    }

    /// Output display shown for preview aspect ratio.
    var previewTargetDisplay: PhysicalDisplayInfo? {
        let id = isRunning ? (appliedSettings?.targetDisplayID ?? effectiveDraftTargetDisplayID) : effectiveDraftTargetDisplayID
        guard let id = id else { return nil }
        return physicalDisplays.first(where: { $0.displayID == id })
    }

    func saveCustomPreset(_ preset: DisplayPreset, select: Bool = true) {
        var sanitized = preset
        sanitized.isBuiltIn = false
        let trimmedName = sanitized.name.trimmingCharacters(in: .whitespacesAndNewlines)
        sanitized.name = trimmedName.isEmpty ? "カスタム構成" : trimmedName
        sanitized.screens = sanitized.screens.prefix(DisplayPreset.maxScreenCount).map { s in
            VirtualScreenConfig(
                id: s.id,
                x: s.x,
                y: s.y,
                width: min(max(s.width, 640), 5120),
                height: min(max(s.height, 480), 3200)
            )
        }
        if sanitized.screens.isEmpty {
            sanitized.screens = [VirtualScreenConfig(x: 0, y: 0, width: 1920, height: 1080)]
        }
        sanitized.primaryIndex = sanitized.safePrimaryIndex
        sanitized.repairConnectivity()

        if let idx = customPresets.firstIndex(where: { $0.id == sanitized.id }) {
            customPresets[idx] = sanitized
        } else {
            customPresets.append(sanitized)
        }

        if select {
            selectedPresetID = sanitized.id
        }
    }

    func deleteCustomPreset(id: String) {
        guard let idx = customPresets.firstIndex(where: { $0.id == id }) else { return }
        customPresets.remove(at: idx)
        if selectedPresetID == id {
            selectedPresetID = DisplayPreset.defaultPresetID
        }
    }

    // MARK: - Persistence (Only applied settings are saved)

    private func loadAppliedPreferences() {
        isLoadingPreferences = true
        defer { isLoadingPreferences = false }

        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: PrefKey.customPresets),
           let decoded = try? JSONDecoder().decode([DisplayPreset].self, from: data) {
            customPresets = decoded.map { p in
                var copy = p
                copy.isBuiltIn = false
                return copy
            }
        }
        if let savedID = defaults.string(forKey: PrefKey.presetID),
           allPresets.contains(where: { $0.id == savedID }) {
            selectedPresetID = savedID
        } else {
            selectedPresetID = DisplayPreset.defaultPresetID
        }
        if defaults.object(forKey: PrefKey.hiDPI) != nil {
            useHiDPI = defaults.bool(forKey: PrefKey.hiDPI)
        }
        if defaults.object(forKey: PrefKey.bezelGap) != nil {
            bezelGapPixels = defaults.double(forKey: PrefKey.bezelGap)
        }
        if defaults.object(forKey: PrefKey.exclusiveCapture) != nil {
            useExclusiveCapture = defaults.bool(forKey: PrefKey.exclusiveCapture)
        }
        preferredTargetDisplayName = defaults.string(forKey: PrefKey.targetDisplayName)
    }

    private func persistAppliedSettings(_ settings: AppliedSessionSettings) {
        let defaults = UserDefaults.standard
        defaults.set(settings.preset.id, forKey: PrefKey.presetID)
        defaults.set(settings.useHiDPI, forKey: PrefKey.hiDPI)
        defaults.set(settings.bezelGapPixels, forKey: PrefKey.bezelGap)
        defaults.set(settings.useExclusiveCapture, forKey: PrefKey.exclusiveCapture)
        if let id = settings.targetDisplayID,
           let info = physicalDisplays.first(where: { $0.displayID == id }) {
            preferredTargetDisplayName = info.name
            defaults.set(info.name, forKey: PrefKey.targetDisplayName)
        }
    }

    private func saveCustomPresets() {
        guard !isLoadingPreferences else { return }
        if let data = try? JSONEncoder().encode(customPresets) {
            UserDefaults.standard.set(data, forKey: PrefKey.customPresets)
        }
    }

    var primaryVirtualDisplayID: CGDirectDisplayID? {
        virtualDisplayManager.primaryDisplayID
    }

    var effectiveDraftTargetDisplayID: CGDirectDisplayID? {
        if let explicit = selectedTargetDisplayID,
           physicalDisplays.contains(where: { $0.displayID == explicit }) {
            return explicit
        }
        return physicalDisplays.first?.displayID
    }

    // MARK: - Permissions

    func refreshPermissions() {
        let sr = ScreenCaptureManager.hasScreenRecordingPermission()
        let ax = IsolationManager.hasAccessibilityPermission(prompt: false)
        if hasScreenRecordingPermission != sr {
            hasScreenRecordingPermission = sr
        }
        if hasAccessibilityPermission != ax {
            hasAccessibilityPermission = ax
        }
        updatePermissionPolling()
    }

    private func updatePermissionPolling() {
        if hasScreenRecordingPermission && hasAccessibilityPermission {
            permissionPollTimer?.invalidate()
            permissionPollTimer = nil
        } else if permissionPollTimer == nil {
            permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshPermissions()
                }
            }
        }
    }

    func requestScreenRecordingPermission() {
        let alreadyPrompted = UserDefaults.standard.bool(forKey: screenRecordingPromptedKey)
        if !alreadyPrompted {
            UserDefaults.standard.set(true, forKey: screenRecordingPromptedKey)
            _ = ScreenCaptureManager.requestScreenRecordingPermission()
        } else {
            openSystemSettings(anchor: "Privacy_ScreenCapture")
        }
        refreshPermissions()
    }

    func requestAccessibilityPermission() {
        _ = IsolationManager.hasAccessibilityPermission(prompt: true)
        refreshPermissions()
    }

    private func openSystemSettings(anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Display Discovery

    func refreshPhysicalDisplays() {
        let virtualIDs = virtualDisplayManager.allVirtualDisplayIDs
        let detected = DisplayDetector.physicalDisplays(excluding: virtualIDs)
        physicalDisplays = detected

        if let current = selectedTargetDisplayID,
           detected.contains(where: { $0.displayID == current }) {
            return
        }

        if let savedName = preferredTargetDisplayName,
           let matched = detected.first(where: { $0.name == savedName }) {
            selectedTargetDisplayID = matched.displayID
        } else if let external = detected.first(where: { !$0.isBuiltin }) {
            selectedTargetDisplayID = external.displayID
        } else {
            selectedTargetDisplayID = detected.first?.displayID
        }
    }

    // MARK: - Session Lifecycle

    func startSession() async {
        await startSession(using: nil)
    }

    private func startSession(using overrideSettings: AppliedSessionSettings?) async {
        guard !isTransitioning else { return }
        resumeWorkItem?.cancel()
        resumeWorkItem = nil
        reconfigTask?.cancel()
        reconfigTask = nil
        isTransitioning = true
        isSuspendedForSystemEvent = false
        suspendedSettings = nil
        errorMessage = nil
        refreshPhysicalDisplays()

        var settings = overrideSettings ?? currentDraftSettings
        if overrideSettings != nil,
           let target = settings.targetDisplayID,
           !physicalDisplays.contains(where: { $0.displayID == target }) {
            if let savedName = preferredTargetDisplayName,
               let matched = physicalDisplays.first(where: { $0.name == savedName }) {
                settings.targetDisplayID = matched.displayID
                selectedTargetDisplayID = matched.displayID
            } else {
                settings.targetDisplayID = effectiveDraftTargetDisplayID
            }
        }
        statusMessage = "仮想ディスプレイ \(settings.preset.screens.count) 枚を作成中..."
        defer {
            isTransitioning = false
            onStateChanged?()
        }

        refreshPermissions()
        if !hasScreenRecordingPermission && !UserDefaults.standard.bool(forKey: screenRecordingPromptedKey) {
            UserDefaults.standard.set(true, forKey: screenRecordingPromptedKey)
            _ = ScreenCaptureManager.requestScreenRecordingPermission()
            refreshPermissions()
        }

        do {
            AppLogger.log("startSession: preset='\(settings.preset.name)' (\(settings.preset.screens.count) screens) hiDPI=\(settings.useHiDPI) targetID=\(String(describing: settings.targetDisplayID))")

            let displayIDs = try await virtualDisplayManager.createVirtualDisplays(
                preset: settings.preset,
                hiDPI: settings.useHiDPI,
                refreshRate: 60.0,
                targetDisplayID: settings.targetDisplayID
            )
            lastArrangedPhysicalIDs = Set(physicalDisplays.map { $0.displayID })
            statusMessage = "キャプチャを開始中..."

            try await captureManager.startCapturing(
                displayIDs: displayIDs,
                preset: settings.preset,
                hiDPI: settings.useHiDPI,
                fps: 60
            )

            appliedSettings = settings
            persistAppliedSettings(settings)
            isRunning = true
            applyOutputWindowsAndIsolation(using: settings)

            if hasAccessibilityPermission {
                isolationManager.start(warpToPrimary: true)
            }

            // Discard any display-reconfiguration callbacks fired while we were creating displays.
            reconfigTask?.cancel()
            reconfigTask = nil

            onSessionStarted?()
        } catch {
            AppLogger.log("startSession failed: \(error.localizedDescription)")
            await stopSession()
            errorMessage = error.localizedDescription
            statusMessage = "開始に失敗しました"
        }
    }

    func applyPendingChanges() async {
        guard isRunning, !isTransitioning, let prev = appliedSettings else { return }
        let next = currentDraftSettings

        // If virtual screen layout or HiDPI changed, rebuild the virtual displays cleanly
        let needsRebuild = (next.preset != prev.preset) || (next.useHiDPI != prev.useHiDPI)
        if needsRebuild {
            await stopSession()
            try? await Task.sleep(nanoseconds: 250_000_000)
            await startSession()
            return
        }

        // Otherwise apply live without recreating virtual displays
        appliedSettings = next
        persistAppliedSettings(next)

        if next.targetDisplayID != prev.targetDisplayID {
            rearrangeAndApplyOutput(using: next)
        } else {
            applyOutputWindowsAndIsolation(using: next)
        }

        onStateChanged?()
    }

    func stopSession() async {
        resumeWorkItem?.cancel()
        resumeWorkItem = nil
        reconfigTask?.cancel()
        reconfigTask = nil
        isSuspendedForSystemEvent = false
        suspendedSettings = nil
        isRunning = false
        appliedSettings = nil
        isolationManager.stopAll()
        outputController.hide()
        await captureManager.stopCapturing()
        virtualDisplayManager.destroyAll()

        statusMessage = "停止中"
        refreshPhysicalDisplays()
        onStateChanged?()
    }

    func stopSessionSynchronously() {
        resumeWorkItem?.cancel()
        resumeWorkItem = nil
        reconfigTask?.cancel()
        reconfigTask = nil
        isSuspendedForSystemEvent = false
        suspendedSettings = nil
        isRunning = false
        appliedSettings = nil
        isolationManager.stopAll()
        outputController.hide()
        virtualDisplayManager.destroyAll()
    }

    // MARK: - Output & Isolation

    private func rearrangeAndApplyOutput(using settings: AppliedSessionSettings, refreshDisplays: Bool = true) {
        guard isRunning else { return }
        if refreshDisplays {
            refreshPhysicalDisplays()
        }
        lastArrangedPhysicalIDs = Set(physicalDisplays.map { $0.displayID })
        do {
            try virtualDisplayManager.arrangeDisplays(preset: settings.preset, targetDisplayID: settings.targetDisplayID)
        } catch {
            AppLogger.log("rearrangeDisplays failed: \(error.localizedDescription)")
        }
        applyOutputWindowsAndIsolation(using: settings, refreshDisplays: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self = self,
                  self.isRunning,
                  !self.isTransitioning,
                  !self.isSuspendedForSystemEvent,
                  let current = self.appliedSettings else { return }
            self.applyOutputWindowsAndIsolation(using: current)
        }
    }

    private func applyOutputWindowsAndIsolation(using settings: AppliedSessionSettings, refreshDisplays: Bool = true) {
        guard isRunning else { return }

        if refreshDisplays {
            refreshPhysicalDisplays()
        }
        let cfg = CompositorConfig(
            preset: settings.preset,
            bezelGapPixels: Float(settings.bezelGapPixels)
        )
        let targetID: CGDirectDisplayID?
        if let desired = settings.targetDisplayID,
           physicalDisplays.contains(where: { $0.displayID == desired }) {
            targetID = desired
        } else {
            targetID = nil
        }

        let virtualGeos = virtualDisplayManager.virtualDisplayGeometries()
        let usablePhysicalGeos = physicalDisplays
            .filter { $0.displayID != targetID }
            .map { ($0.displayID, CGDisplayBounds($0.displayID)) }
        let allowedGeos = virtualGeos + usablePhysicalGeos
        let anchorCorner = virtualDisplayManager.isolationAnchorCorner
        let primaryID = virtualDisplayManager.primaryDisplayID ?? kCGNullDirectDisplay

        isolationManager.updateGeometry(
            allowedDisplays: allowedGeos,
            isolatedDisplayID: targetID,
            isolationAnchorCorner: anchorCorner,
            primaryDisplayID: primaryID
        )

        if let targetID = targetID {
            var shielding = false
            if settings.useExclusiveCapture {
                shielding = isolationManager.captureDisplay(targetID)
            } else {
                isolationManager.releaseCapturedDisplay()
            }
            outputController.show(on: targetID, config: cfg, shieldingLevel: shielding)
        } else {
            isolationManager.releaseCapturedDisplay()
            outputController.hide()
        }

        updateStatusSummary()
    }

    private func repositionOutputWindows() {
        guard isRunning, let settings = appliedSettings else { return }
        outputController.repositionIfNeeded(shieldingLevel: settings.useExclusiveCapture && isolationManager.isDisplayCaptured)
    }

    private func updateStatusSummary() {
        guard isRunning, let settings = appliedSettings else {
            statusMessage = "停止中"
            return
        }
        if let targetID = settings.targetDisplayID,
           let info = physicalDisplays.first(where: { $0.displayID == targetID }) {
            statusMessage = "稼働中（\(settings.preset.screens.count)画面）→ \(info.name)"
        } else {
            statusMessage = "稼働中（出力先なし）"
        }
    }

    // MARK: - Display Reconfiguration Callback

    private func registerDisplayReconfigurationCallback() {
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
            guard !flags.contains(.beginConfigurationFlag),
                  let userInfo = userInfo else { return }
            let controller = Unmanaged<AppController>.fromOpaque(userInfo).takeUnretainedValue()
            Task { @MainActor in
                controller.handleDisplayReconfiguration()
            }
        }
        CGDisplayRegisterReconfigurationCallback(callback, userInfo)
    }

    private func handleDisplayReconfiguration() {
        guard !isTransitioning, !isSuspendedForSystemEvent, !isSystemAsleep, !isScreenAsleep, !isScreenLocked else { return }
        reconfigTask?.cancel()
        reconfigTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled,
                  let self = self,
                  !self.isTransitioning,
                  !self.isSuspendedForSystemEvent,
                  !self.isSystemAsleep,
                  !self.isScreenAsleep,
                  !self.isScreenLocked else { return }

            // Clamshell transitions (lid close/open) or display hotplugs can cause macOS to
            // auto-mirror the external display with a virtual display. Break virtual-involved
            // mirroring FIRST so the physical display reappears in activeDisplayIDs().
            var didUnmirror = false
            if self.isRunning && self.virtualDisplayManager.hasUnwantedVirtualMirroring() {
                AppLogger.log("Detected unintended virtual display mirroring after reconfiguration; unmirroring")
                if (try? self.virtualDisplayManager.disableVirtualMirroring()) == true {
                    didUnmirror = true
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
            }

            guard !Task.isCancelled, !self.isTransitioning, !self.isSuspendedForSystemEvent else { return }
            self.refreshPhysicalDisplays()

            guard self.isRunning, var settings = self.appliedSettings else { return }

            // Re-resolve target display by name if its CGDirectDisplayID changed on reconnect
            if let currentTarget = settings.targetDisplayID,
               !self.physicalDisplays.contains(where: { $0.displayID == currentTarget }),
               let savedName = self.preferredTargetDisplayName,
               let matched = self.physicalDisplays.first(where: { $0.name == savedName }) {
                settings.targetDisplayID = matched.displayID
                self.appliedSettings = settings
                self.selectedTargetDisplayID = matched.displayID
            }

            let currentPhys = Set(self.physicalDisplays.map { $0.displayID })
            let physChanged = (currentPhys != self.lastArrangedPhysicalIDs)

            if didUnmirror {
                // Re-arrange and restart SCStreams in case macOS interrupted virtual surfaces during mirroring
                self.lastArrangedPhysicalIDs = currentPhys
                try? self.virtualDisplayManager.arrangeDisplays(preset: settings.preset, targetDisplayID: settings.targetDisplayID)
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, self.isRunning, !self.isSuspendedForSystemEvent else { return }
                let ids = self.virtualDisplayManager.orderedVirtualDisplayIDs
                if ids.count == settings.preset.screens.count {
                    try? await self.captureManager.startCapturing(
                        displayIDs: ids,
                        preset: settings.preset,
                        hiDPI: settings.useHiDPI,
                        fps: 60
                    )
                }
                self.applyOutputWindowsAndIsolation(using: settings, refreshDisplays: false)
            } else if physChanged {
                self.rearrangeAndApplyOutput(using: settings, refreshDisplays: false)
            } else {
                self.applyOutputWindowsAndIsolation(using: settings, refreshDisplays: false)
            }
        }
    }

    // MARK: - Sleep / Wake & Screen Lock / Unlock Lifecycle

    private static func isSessionScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) == true
    }

    private func setupSystemLifecycleObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        let dnc = DistributedNotificationCenter.default()

        let wsPairs: [(Notification.Name, () -> Void)] = [
            (NSWorkspace.willSleepNotification, { [weak self] in
                self?.isSystemAsleep = true
                self?.suspendSessionForSystemEvent(reason: "willSleep")
            }),
            (NSWorkspace.screensDidSleepNotification, { [weak self] in
                self?.isScreenAsleep = true
                self?.suspendSessionForSystemEvent(reason: "screensDidSleep")
            }),
            (NSWorkspace.sessionDidResignActiveNotification, { [weak self] in
                self?.isScreenLocked = true
                self?.suspendSessionForSystemEvent(reason: "sessionResignActive")
            }),
            (NSWorkspace.didWakeNotification, { [weak self] in
                self?.isSystemAsleep = false
                if DisplayDetector.activeDisplayIDs().contains(where: { CGDisplayIsAsleep($0) == 0 }) {
                    self?.isScreenAsleep = false
                }
                self?.scheduleResumeIfReady(reason: "didWake")
            }),
            (NSWorkspace.screensDidWakeNotification, { [weak self] in
                self?.isScreenAsleep = false
                self?.scheduleResumeIfReady(reason: "screensDidWake")
            }),
            (NSWorkspace.sessionDidBecomeActiveNotification, { [weak self] in
                self?.isScreenLocked = false
                self?.isSystemAsleep = false
                self?.isScreenAsleep = false
                self?.scheduleResumeIfReady(reason: "sessionBecomeActive")
            })
        ]

        for (name, handler) in wsPairs {
            let obs = ws.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in handler() }
            }
            workspaceObservers.append(obs)
        }

        let lockObs = dnc.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isScreenLocked = true
                self?.suspendSessionForSystemEvent(reason: "screenIsLocked")
            }
        }
        let unlockObs = dnc.addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isScreenLocked = false
                self?.isSystemAsleep = false
                self?.isScreenAsleep = false
                self?.scheduleResumeIfReady(reason: "screenIsUnlocked")
            }
        }
        distributedObservers.append(contentsOf: [lockObs, unlockObs])
    }

    private func suspendSessionForSystemEvent(reason: String) {
        resumeWorkItem?.cancel()
        resumeWorkItem = nil
        reconfigTask?.cancel()
        reconfigTask = nil

        guard isRunning, !isSuspendedForSystemEvent else { return }
        AppLogger.log("Suspending session for system event: \(reason)")
        isSuspendedForSystemEvent = true
        suspendedSettings = appliedSettings

        // Tear down virtual displays immediately so macOS presents the lock screen
        // cleanly on the real physical display rather than on a hidden virtual display.
        isolationManager.stopAll()
        outputController.hide()
        virtualDisplayManager.destroyAll()
        Task { [weak self] in
            await self?.captureManager.stopCapturing()
        }

        statusMessage = "待機中（ロック／スリープ）"
        onStateChanged?()
    }

    private func scheduleResumeIfReady(reason: String) {
        guard isRunning, isSuspendedForSystemEvent else { return }
        guard !isSystemAsleep, !isScreenAsleep, !isScreenLocked, !Self.isSessionScreenLocked() else {
            AppLogger.log("Deferring resume (\(reason)): still locked or asleep")
            return
        }

        resumeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                await self?.resumeSessionAfterSystemEvent()
            }
        }
        resumeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: item)
    }

    private func resumeSessionAfterSystemEvent() async {
        guard isRunning,
              isSuspendedForSystemEvent,
              !isTransitioning,
              !isSystemAsleep,
              !isScreenAsleep,
              !isScreenLocked,
              !Self.isSessionScreenLocked(),
              let saved = suspendedSettings ?? appliedSettings else {
            return
        }

        AppLogger.log("Resuming session after unlock/wake")
        await startSession(using: saved)
    }
}
