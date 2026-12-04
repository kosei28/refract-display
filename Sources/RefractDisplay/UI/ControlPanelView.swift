import SwiftUI
import AppKit
import MetalKit

struct LivePreviewRepresentable: NSViewRepresentable {
    let device: MTLDevice
    let frameStore: FrameStore
    let config: CompositorConfig

    func makeNSView(context: Context) -> MetalCompositorView {
        MetalCompositorView(
            frame: .zero,
            device: device,
            frameStore: frameStore,
            config: config,
            useTimerDrivenLoop: true
        )
    }

    func updateNSView(_ nsView: MetalCompositorView, context: Context) {
        nsView.updateConfig(config)
    }
}

private struct PresetEditorContext: Identifiable {
    let id = UUID()
    let preset: DisplayPreset
    let isEditingExistingCustom: Bool
}

struct ControlPanelView: View {
    @ObservedObject var controller: AppController
    @State private var editorContext: PresetEditorContext?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerSection
            previewSection
            permissionsSection
            settingsSection
        }
        .padding(16)
        .frame(width: 640)
        .sheet(item: $editorContext) { ctx in
            PresetEditorView(
                isEditingExistingCustom: ctx.isEditingExistingCustom,
                draft: ctx.preset,
                onSave: { updated in
                    controller.saveCustomPreset(updated, select: true)
                },
                onDelete: ctx.isEditingExistingCustom ? {
                    controller.deleteCustomPreset(id: ctx.preset.id)
                } : nil
            )
        }
    }

    private var headerSection: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(controller.isRunning ? Color.green : Color.gray)
                .frame(width: 10, height: 10)

            VStack(alignment: .leading, spacing: 2) {
                Text("Refract Display")
                    .font(.headline)
                Text(controller.statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if controller.isRunning && controller.hasPendingChanges {
                Button("適用") {
                    Task { await controller.applyPendingChanges() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(controller.isTransitioning)
            }

            Button(action: {
                Task {
                    if controller.isRunning {
                        await controller.stopSession()
                    } else {
                        await controller.startSession()
                    }
                }
            }) {
                Text(controller.isTransitioning ? "処理中..." : (controller.isRunning ? "停止 (⌃⌥⌘Esc)" : "開始"))
                    .frame(minWidth: 72)
            }
            .buttonStyle(.borderedProminent)
            .tint(controller.isRunning ? .red : .accentColor)
            .disabled(controller.isTransitioning)
        }
    }

    private var targetDisplayAspectRatio: CGFloat {
        guard let target = controller.previewTargetDisplay,
              target.width > 0, target.height > 0 else {
            return 16.0 / 9.0
        }
        return CGFloat(target.width) / CGFloat(target.height)
    }

    private var previewSection: some View {
        HStack {
            Spacer(minLength: 0)
            LivePreviewRepresentable(
                device: controller.metalDevice,
                frameStore: controller.frameStore,
                config: controller.previewCompositorConfig
            )
            .aspectRatio(targetDisplayAspectRatio, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.primary.opacity(0.18), lineWidth: 1)
            )
            Spacer(minLength: 0)
        }
        .frame(height: 220)
    }

    @ViewBuilder
    private var permissionsSection: some View {
        if !controller.hasScreenRecordingPermission || !controller.hasAccessibilityPermission {
            HStack(spacing: 12) {
                permissionItem(
                    title: "画面収録",
                    granted: controller.hasScreenRecordingPermission,
                    action: { controller.requestScreenRecordingPermission() }
                )
                permissionItem(
                    title: "アクセシビリティ",
                    granted: controller.hasAccessibilityPermission,
                    action: { controller.requestAccessibilityPermission() }
                )
            }
            .padding(10)
            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        }

        if let err = controller.errorMessage {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                Spacer()
                Button("閉じる") { controller.errorMessage = nil }
                    .font(.caption)
                    .buttonStyle(.borderless)
            }
            .padding(10)
            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func permissionItem(title: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Image(systemName: granted ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(granted ? .green : .orange)
            Text(title)
                .font(.caption)
            Spacer()
            if !granted {
                Button("許可", action: action)
                    .font(.caption)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var settingsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 1. Target output display
            HStack(spacing: 8) {
                Text("出力先ディスプレイ")
                    .frame(width: 130, alignment: .leading)
                Picker("", selection: $controller.selectedTargetDisplayID) {
                    ForEach(controller.physicalDisplays) { disp in
                        Text(disp.summary).tag(Optional(disp.displayID))
                    }
                }
                .labelsHidden()
                .disabled(controller.physicalDisplays.isEmpty)
            }

            // 2. Preset
            HStack(spacing: 8) {
                Text("プリセット")
                    .frame(width: 130, alignment: .leading)
                Picker("", selection: $controller.selectedPresetID) {
                    ForEach(DisplayPreset.builtInPresets) { preset in
                        Text(preset.name).tag(preset.id)
                    }
                    if !controller.customPresets.isEmpty {
                        Divider()
                        ForEach(controller.customPresets) { preset in
                            Text(preset.name).tag(preset.id)
                        }
                    }
                }
                .labelsHidden()

                if !controller.selectedPreset.isBuiltIn {
                    Button("編集") {
                        editorContext = PresetEditorContext(
                            preset: controller.selectedPreset,
                            isEditingExistingCustom: true
                        )
                    }
                }

                Button(action: openNewPresetEditor) {
                    Image(systemName: "plus")
                }
                .help("新規プリセットを作成")
            }

            // 3. Screen gap
            HStack(spacing: 8) {
                Text("画面間の間隔")
                    .frame(width: 130, alignment: .leading)
                Slider(value: $controller.bezelGapPixels, in: 0...40, step: 2)
                Text("\(Int(controller.bezelGapPixels)) px")
                    .monospacedDigit()
                    .frame(width: 44, alignment: .trailing)
            }

            Divider()

            // 4. Options
            HStack(spacing: 24) {
                Toggle("HiDPI (2x)", isOn: $controller.useHiDPI)
                Toggle("排他キャプチャ (実験的)", isOn: $controller.useExclusiveCapture)
                Spacer(minLength: 0)
            }
            .font(.callout)
        }
        .padding(12)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private func openNewPresetEditor() {
        let fresh = DisplayPreset.makeEmptyCustom(existingNames: controller.allPresets.map(\.name))
        editorContext = PresetEditorContext(
            preset: fresh,
            isEditingExistingCustom: false
        )
    }
}
