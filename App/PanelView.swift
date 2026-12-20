import AVFoundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct PanelView: View {
    @ObservedObject var pipeline: Pipeline
    @ObservedObject var library: BackgroundLibrary
    @ObservedObject var installer: ExtensionInstaller
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Replace background").font(.headline)
                Spacer()
                Toggle("Replace background", isOn: $pipeline.effectOn)
                    .toggleStyle(.switch)
                    .labelsHidden()
            }
            PreviewView(pipeline: pipeline)
            if pipeline.systemBackgroundOn {
                SystemEffectWarning()
            }
            HStack {
                Text("Camera")
                Spacer()
                if pipeline.cameras.isEmpty {
                    Text("No camera found").foregroundStyle(.secondary)
                } else {
                    Picker("Camera", selection: $pipeline.cameraID) {
                        ForEach(pipeline.cameras, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                }
            }
            PictureControls(pipeline: pipeline, library: library)
            Divider()
            CameraStatusRow(pipeline: pipeline, installer: installer)
            Divider()
            HStack(spacing: 4) {
                Button {
                    dismiss()
                    showSettings()
                } label: {
                    Label("Settings...", systemImage: "gearshape")
                }
                .keyboardShortcut(",")
                Spacer()
                Button {
                    NSApp.terminate(nil)
                } label: {
                    Label("Quit Backdrop", systemImage: "power")
                }
                .keyboardShortcut("q")
            }
            .buttonStyle(.borderless)
            .labelStyle(.titleAndIcon)
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(width: 320)
        .onAppear { pipeline.panelVisible = true }
        .onDisappear { pipeline.panelVisible = false }
    }
}

extension PanelView {
    func showSettings() {
        NSApp.activate(ignoringOtherApps: true)
        openSettings()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            NSApp.windows.first { $0.identifier?.rawValue == "com_apple_SwiftUI_Settings_window" }?.makeKeyAndOrderFront(nil)
        }
    }
}

/// Everything that changes the picture. The panel and the Settings window both show it.
struct PictureControls: View {
    @ObservedObject var pipeline: Pipeline
    @ObservedObject var library: BackgroundLibrary

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Background")
                    .foregroundStyle(pipeline.effectOn ? .primary : .secondary)
                Spacer()
                Picker("Background", selection: $pipeline.style) {
                    ForEach(BackgroundStyle.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            .disabled(!pipeline.effectOn)
            if pipeline.style == .image {
                BackgroundGrid(pipeline: pipeline, library: library)
                    .disabled(!pipeline.effectOn)
                    .opacity(pipeline.effectOn ? 1 : 0.5)
            }
            EffectControls(pipeline: pipeline)
            Divider()
            TouchUpControls(touchUp: $pipeline.touchUp)
                .disabled(!pipeline.effectOn)
                .opacity(pipeline.effectOn ? 1 : 0.5)
            Divider()
            LayerList(stack: pipeline.layerStack)
                .disabled(!pipeline.effectOn)
                .opacity(pipeline.effectOn ? 1 : 0.5)
        }
    }
}

struct EffectControls: View {
    @ObservedObject var pipeline: Pipeline

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
            Group {
                if pipeline.style == .blur {
                    slider("Blur", value: $pipeline.blurStrength, in: 0...1)
                } else if pipeline.backgroundURL != nil {
                    slider("Blur", value: $pipeline.imageBlur, in: 0...1)
                }
                slider("Edge softness", value: $pipeline.softness, in: 0...4)
                row("Cutout") {
                    Picker("Cutout", selection: $pipeline.matteQuality) {
                        ForEach(MatteQuality.available) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .help("My room is trained on you and your room. Best keeps headphones and other things you wear. Fast has the lowest delay.")
                }
                row("Cut by distance") {
                    Toggle("Cut by distance", isOn: $pipeline.usesDistance)
                        .toggleStyle(.switch)
                        .help("Keeps things well behind you out of your outline. Turn off for the lowest delay.")
                }
            }
            .disabled(!pipeline.effectOn)
            .foregroundStyle(pipeline.effectOn ? .primary : .secondary)
            row("Frame rate") {
                Picker("Frame rate", selection: $pipeline.frameRate) {
                    ForEach([15, 24, 30], id: \.self) { Text("\($0)").tag($0) }
                }
                .pickerStyle(.segmented)
            }
        }
        .controlSize(.small)
    }

    private func slider(_ title: String, value: Binding<Double>, in range: ClosedRange<Double>) -> some View {
        row(title) { Slider(value: value, in: range).accessibilityLabel(title) }
    }

    private func row<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        GridRow {
            Text(title).font(.body)
            control()
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}

struct TouchUpControls: View {
    @Binding var touchUp: TouchUp

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Touch up")
                Spacer()
                Toggle("Touch up", isOn: $touchUp.isOn)
                    .toggleStyle(.switch)
                    .labelsHidden()
            }
            if touchUp.isOn {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    slider("Smooth skin", $touchUp.skin)
                    slider("Light", $touchUp.light)
                    slider("Warmth", $touchUp.warmth, from: -1)
                    slider("Color", $touchUp.color)
                    slider("Sharpness", $touchUp.sharpness)
                }
                .font(.callout)
            }
        }
        .controlSize(.small)
    }

    private func slider(_ title: String, _ value: Binding<Double>, from low: Double = 0) -> some View {
        GridRow {
            Text(title)
            Slider(value: value, in: low...1).accessibilityLabel(title)
        }
    }
}

struct PreviewView: View {
    @ObservedObject var pipeline: Pipeline
    @State private var dragStart: CGPoint?

    private func moveLayer(_ drag: DragGesture.Value) {
        let stack = pipeline.layerStack
        guard let index = stack.layers.firstIndex(where: { $0.id == stack.selected }) else { return }
        let start = dragStart ?? CGPoint(x: stack.layers[index].x, y: stack.layers[index].y)
        dragStart = start
        var layer = stack.layers[index]
        layer.x = min(1, max(0, start.x + drag.translation.width / 292))
        layer.y = min(1, max(0, start.y + drag.translation.height / (292 * 9 / 16)))
        stack.layers[index] = layer
    }

    var body: some View {
        Color.black.opacity(0.85)
            .frame(width: 292, height: 292 * 9 / 16)
            .overlay {
                if let image = pipeline.preview {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    placeholder
                }
            }
            .overlay(alignment: .bottomLeading) {
                if pipeline.preview != nil, !pipeline.stats.isEmpty {
                    Text(pipeline.stats)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.black.opacity(0.55), in: Capsule())
                        .padding(6)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2).onChanged(moveLayer).onEnded { _ in dragStart = nil })
            .accessibilityLabel("Preview of Backdrop Camera")
    }

    @ViewBuilder private var placeholder: some View {
        switch pipeline.cameraState {
        case .starting, .running:
            ProgressView { Text("Starting camera...").foregroundStyle(.white.opacity(0.8)) }
                .controlSize(.small)
        case .noCamera:
            Text("No camera found.\nConnect your iPhone or a camera.")
                .multilineTextAlignment(.center)
                .font(.callout)
                .foregroundStyle(.white.opacity(0.8))
        case .denied:
            VStack(spacing: 8) {
                Text("Backdrop needs camera access.")
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.85))
                Button("Open Privacy Settings", action: pipeline.openPrivacySettings)
                    .controlSize(.small)
            }
        }
    }
}

struct BackgroundGrid: View {
    @ObservedObject var pipeline: Pipeline
    @ObservedObject var library: BackgroundLibrary

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 4)

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(library.items) { item in
                    Button {
                        pipeline.backgroundURL = item.url
                    } label: {
                        Thumbnail(image: item.thumbnail, selected: pipeline.backgroundURL == item.url)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.url.deletingPathExtension().lastPathComponent)
                    .accessibilityAddTraits(pipeline.backgroundURL == item.url ? .isSelected : [])
                    .contextMenu {
                        Button("Remove") {
                            if pipeline.backgroundURL == item.url { pipeline.backgroundURL = nil }
                            library.remove(item)
                        }
                    }
                }
                Button(action: addImage) {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.secondary.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .overlay(Image(systemName: "plus").foregroundStyle(.secondary))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add a picture, GIF or video")
                .help("Add a picture, GIF or video")
            }
            if library.items.isEmpty {
                Text("Add a picture, GIF or video")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func addImage() {
        if let url = MediaPanel.choose("Choose a picture, GIF or video"), let copied = library.add(url) {
            pipeline.backgroundURL = copied
        }
    }
}

enum MediaPanel {
    static func choose(_ message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = MediaFile.contentTypes
        panel.message = message
        NSApp.activate(ignoringOtherApps: true)
        return panel.runModal() == .OK ? panel.url : nil
    }
}

struct LayerList: View {
    @ObservedObject var stack: LayerStack

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Layers")
                Spacer()
                Button {
                    if let url = MediaPanel.choose("Choose a picture, GIF or video for a new layer") { stack.add(url) }
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Add a layer")
                .help("Add a picture, GIF or video behind or in front of you")
            }
            // The front layer is on top, as in image editors.
            ForEach(stack.layers.reversed()) { layer in
                if let index = stack.layers.firstIndex(where: { $0.id == layer.id }) {
                    row(layer, $stack.layers[index])
                }
            }
        }
    }

    private func row(_ layer: Layer, _ binding: Binding<Layer>) -> some View {
        let selected = stack.selected == layer.id
        return VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    stack.selected = selected ? nil : layer.id
                } label: {
                    HStack(spacing: 8) {
                        Thumbnail(image: stack.thumbnails[layer.id], selected: selected).frame(width: 44)
                        Text(layer.file.deletingPathExtension().lastPathComponent)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                icon(layer.visible ? "eye" : "eye.slash", layer.visible ? "Hide" : "Show") { binding.wrappedValue.visible.toggle() }
                icon("trash", "Remove") { stack.remove(layer) }
            }
            if selected {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    GridRow {
                        Text("Place")
                        HStack(spacing: 6) {
                            Picker("Place", selection: binding.inFront) {
                                Text("Behind me").tag(false)
                                Text("In front").tag(true)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            icon("arrow.up", "Move up") { stack.move(layer, by: 1) }.disabled(stack.layers.last?.id == layer.id)
                            icon("arrow.down", "Move down") { stack.move(layer, by: -1) }.disabled(stack.layers.first?.id == layer.id)
                        }
                    }
                    GridRow {
                        Text("Size")
                        Slider(value: binding.size, in: 0.05...1).accessibilityLabel("Size")
                    }
                    GridRow {
                        Text("Opacity")
                        Slider(value: binding.opacity, in: 0.1...1).accessibilityLabel("Opacity")
                    }
                }
                .font(.callout)
                .controlSize(.small)
                Text("Drag it in the preview to move it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func icon(_ name: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name).frame(width: 18, height: 18) }
            .buttonStyle(.borderless)
            .accessibilityLabel(title)
            .help(title)
    }
}

struct Thumbnail: View {
    let image: CGImage?
    let selected: Bool

    var body: some View {
        Color.secondary.opacity(0.2)
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.1), lineWidth: selected ? 2 : 1)
            }
            .contentShape(Rectangle())
    }
}

struct CameraStatusRow: View {
    @ObservedObject var pipeline: Pipeline
    @ObservedObject var installer: ExtensionInstaller

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Circle()
                .fill(pipeline.virtualCameraConnected ? Color.green : Color.secondary.opacity(0.6))
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            action.controlSize(.small)
        }
    }

    private var title: String {
        if pipeline.virtualCameraConnected { return "Backdrop Camera is ready" }
        return installer.state == .needsApproval ? "Approve Backdrop Camera" : "Backdrop Camera is not installed"
    }

    private var detail: String {
        if pipeline.virtualCameraConnected { return "Choose it as the camera in your video app." }
        switch installer.state {
        case .working: return "Installing..."
        case .needsApproval: return "Allow Backdrop in System Settings > General > Login Items & Extensions."
        case .needsRestart: return "Restart your Mac to finish installing."
        case .failed(let message): return message
        case .idle: return "Install it to use Backdrop in video apps."
        }
    }

    @ViewBuilder private var action: some View {
        if pipeline.virtualCameraConnected {
            EmptyView()
        } else if installer.state == .needsApproval {
            Button("Open", action: installer.openApprovalSettings)
        } else if installer.state == .working {
            ProgressView().controlSize(.small)
        } else {
            Button("Install", action: installer.install).buttonStyle(.borderedProminent)
        }
    }
}

struct SystemEffectWarning: View {
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
            VStack(alignment: .leading, spacing: 2) {
                Text("macOS Background is on")
                    .font(.callout.weight(.medium))
                Text("It replaces your background before Backdrop does. Turn off Background in Video Effects.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button("Open") {
                AVCaptureDevice.showSystemUserInterface(.videoEffects)
            }
            .controlSize(.small)
        }
    }
}
