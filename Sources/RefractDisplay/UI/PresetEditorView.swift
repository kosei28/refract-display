import SwiftUI

struct PresetEditorView: View {
    @Environment(\.dismiss) private var dismiss

    let isEditingExistingCustom: Bool
    @State var draft: DisplayPreset
    @State private var selectedScreenIndex: Int = 0
    @State private var draggingIndex: Int?
    @State private var dragTranslation: CGSize = .zero

    let onSave: (DisplayPreset) -> Void
    let onDelete: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header + Name
            HStack(spacing: 10) {
                Text(isEditingExistingCustom ? "プリセット編集" : "新規プリセット")
                    .font(.headline)
                Spacer()
                Text("\(draft.totalCanvasWidth)×\(draft.totalCanvasHeight)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            HStack(spacing: 8) {
                Text("名前")
                    .frame(width: 56, alignment: .leading)
                TextField("プリセット名", text: $draft.name)
                    .textFieldStyle(.roundedBorder)

                if draft.screens.count > 1 {
                    Menu("整列") {
                        Button("横一列") { draft.arrangeHorizontalRow() }
                        Button("縦一列") { draft.arrangeVerticalColumn() }
                        Button("2列グリッド") { draft.arrangeGrid(columns: 2) }
                        Button("3列グリッド") { draft.arrangeGrid(columns: 3) }
                    }
                    .frame(width: 72)
                }
            }

            // 2D Drag & Snap Canvas
            interactiveCanvas2D

            // Screen list card
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("ディスプレイ")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    if draft.screens.count < DisplayPreset.maxScreenCount {
                        Button(action: addScreen) {
                            Image(systemName: "plus")
                        }
                        .buttonStyle(.borderless)
                        .help("ディスプレイを追加")
                    }
                }

                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(Array(draft.screens.enumerated()), id: \.element.id) { index, _ in
                            screenRow(index: index)
                        }
                    }
                }
                .frame(minHeight: 110, maxHeight: 200)
            }
            .padding(12)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))

            // Footer
            HStack {
                if isEditingExistingCustom, let onDelete = onDelete {
                    Button("削除", role: .destructive) {
                        onDelete()
                        dismiss()
                    }
                }

                Spacer()

                Button("キャンセル") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("保存") {
                    var finalDraft = draft
                    finalDraft.repairConnectivity()
                    onSave(finalDraft)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(draft.screens.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 540)
    }

    // MARK: - 2D Interactive Drag & Snap Canvas

    private var interactiveCanvas2D: some View {
        GeometryReader { geo in
            let bbox = draft.boundingBox
            let padding: CGFloat = 18
            let availW = max(1, geo.size.width - padding * 2)
            let availH = max(1, geo.size.height - padding * 2)
            let scale = min(availW / max(1, bbox.width * 1.15), availH / max(1, bbox.height * 1.15))

            let scaledW = bbox.width * scale
            let scaledH = bbox.height * scale
            let originX = (geo.size.width - scaledW) * 0.5
            let originY = (geo.size.height - scaledH) * 0.5

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.primary.opacity(0.03))

                ForEach(Array(draft.screens.enumerated()), id: \.element.id) { index, screen in
                    let isPrimary = index == draft.safePrimaryIndex
                    let isSelected = index == selectedScreenIndex
                    let isDragging = index == draggingIndex

                    let w = max(36, CGFloat(screen.width) * scale)
                    let h = max(28, CGFloat(screen.height) * scale)
                    let baseX = originX + (CGFloat(screen.x) - bbox.minX) * scale
                    let baseY = originY + (CGFloat(screen.y) - bbox.minY) * scale
                    let dx = isDragging ? dragTranslation.width : 0
                    let dy = isDragging ? dragTranslation.height : 0

                    ZStack {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(
                                isPrimary
                                    ? Color.accentColor.opacity(isDragging ? 0.34 : 0.22)
                                    : (isSelected ? Color.primary.opacity(0.14) : Color.primary.opacity(0.08))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(
                                        isPrimary ? Color.accentColor : (isSelected ? Color.primary.opacity(0.55) : Color.primary.opacity(0.22)),
                                        lineWidth: (isPrimary || isSelected) ? 1.5 : 1
                                    )
                            )
                            .shadow(color: isDragging ? Color.black.opacity(0.22) : .clear, radius: 6, y: 3)

                        VStack(spacing: 2) {
                            HStack(spacing: 3) {
                                if isPrimary {
                                    Image(systemName: "star.fill")
                                        .font(.system(size: 8))
                                        .foregroundStyle(Color.accentColor)
                                }
                                Text("\(index + 1)")
                                    .font(.caption.weight(.semibold))
                            }
                            Text(screen.resolutionLabel)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        .padding(4)
                    }
                    .frame(width: w, height: h)
                    .position(x: baseX + w * 0.5 + dx, y: baseY + h * 0.5 + dy)
                    .zIndex(isDragging ? 10 : (isSelected ? 5 : 1))
                    .onTapGesture(count: 2) {
                        draft.primaryIndex = index
                        draft.normalizeToPrimaryOrigin()
                        selectedScreenIndex = index
                    }
                    .onTapGesture {
                        selectedScreenIndex = index
                    }
                    .gesture(
                        DragGesture(minimumDistance: 2)
                            .onChanged { value in
                                selectedScreenIndex = index
                                draggingIndex = index
                                dragTranslation = value.translation
                            }
                            .onEnded { value in
                                let logicalDX = Int(round(value.translation.width / max(scale, 0.001)))
                                let logicalDY = Int(round(value.translation.height / max(scale, 0.001)))
                                let desiredX = screen.x + logicalDX
                                let desiredY = screen.y + logicalDY
                                draggingIndex = nil
                                dragTranslation = .zero
                                draft.snapScreen(at: index, desiredX: desiredX, desiredY: desiredY)
                            }
                    )
                    .help("ドラッグで配置変更・ダブルクリックでメインに設定")
                }
            }
        }
        .frame(height: 196)
    }

    // MARK: - Screen Row

    private func screenRow(index: Int) -> some View {
        let isPrimary = index == draft.safePrimaryIndex
        let isSelected = index == selectedScreenIndex

        return HStack(spacing: 8) {
            Button(action: {
                draft.primaryIndex = index
                draft.normalizeToPrimaryOrigin()
            }) {
                Image(systemName: isPrimary ? "star.fill" : "star")
                    .foregroundStyle(isPrimary ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.borderless)
            .help("メインディスプレイに設定")

            Text("\(index + 1)")
                .font(.callout.monospacedDigit().weight(.medium))
                .frame(width: 18, alignment: .leading)

            TextField(
                "幅",
                value: Binding(
                    get: { Int(draft.screens[index].width) },
                    set: { newVal in
                        draft.screens[index].width = UInt32(min(max(newVal, 640), 5120))
                        draft.repairConnectivity()
                    }
                ),
                format: .number.grouping(.never)
            )
            .textFieldStyle(.roundedBorder)
            .frame(width: 72)
            .monospacedDigit()

            Text("×")
                .foregroundStyle(.secondary)

            TextField(
                "高さ",
                value: Binding(
                    get: { Int(draft.screens[index].height) },
                    set: { newVal in
                        draft.screens[index].height = UInt32(min(max(newVal, 480), 3200))
                        draft.repairConnectivity()
                    }
                ),
                format: .number.grouping(.never)
            )
            .textFieldStyle(.roundedBorder)
            .frame(width: 72)
            .monospacedDigit()

            Menu("解像度") {
                ForEach(ResolutionOption.common) { opt in
                    Button(opt.label) {
                        draft.screens[index].width = opt.width
                        draft.screens[index].height = opt.height
                        draft.repairConnectivity()
                    }
                }
            }
            .controlSize(.small)
            .frame(width: 84)

            Spacer()

            if draft.screens.count > DisplayPreset.minScreenCount {
                Button(role: .destructive, action: { removeScreen(at: index) }) {
                    Image(systemName: "xmark")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("削除")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            isSelected ? Color.accentColor.opacity(0.10) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            selectedScreenIndex = index
        }
    }

    private func addScreen() {
        guard draft.screens.count < DisplayPreset.maxScreenCount else { return }
        let template = draft.screens.last ?? VirtualScreenConfig(x: 0, y: 0, width: 1920, height: 1080)
        let bbox = draft.boundingBox
        let newScreen = VirtualScreenConfig(
            x: Int(bbox.maxX),
            y: template.y,
            width: template.width,
            height: template.height
        )
        draft.screens.append(newScreen)
        let newIdx = draft.screens.count - 1
        draft.snapScreen(at: newIdx, desiredX: newScreen.x, desiredY: newScreen.y)
        selectedScreenIndex = newIdx
    }

    private func removeScreen(at index: Int) {
        guard draft.screens.count > DisplayPreset.minScreenCount,
              index >= 0 && index < draft.screens.count else { return }
        draft.screens.remove(at: index)
        if draft.primaryIndex == index {
            draft.primaryIndex = min(index, draft.screens.count - 1)
        } else if draft.primaryIndex > index {
            draft.primaryIndex -= 1
        }
        draft.repairConnectivity()
        selectedScreenIndex = min(selectedScreenIndex, draft.screens.count - 1)
    }
}
