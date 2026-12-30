import Photos
import SwiftUI

struct ContentView: View {
    @StateObject private var alignment = AlignmentSettings()
    @StateObject private var camera: DualCameraManager

    @State private var showCalibration = false
    @State private var saveToast: String? = nil

    init() {
        let align = AlignmentSettings()
        _alignment = StateObject(wrappedValue: align)
        _camera = StateObject(wrappedValue: DualCameraManager(alignment: align))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Main Live Fused View
            GeometryReader { geo in
                ZStack {
                    if let img = camera.compositeImage {
                        Image(uiImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .contentShape(Rectangle())
                            .gesture(
                                SpatialTapGesture().onEnded { value in
                                    let nx = min(max(0, value.location.x / max(1, geo.size.width)), 1)
                                    let ny = min(max(0, value.location.y / max(1, geo.size.height)), 1)
                                    camera.tapPoint = CGPoint(x: nx, y: ny)
                                }
                            )
                            .overlay(temperatureOverlay(in: geo.size))
                    } else {
                        VStack(spacing: 12) {
                            ProgressView()
                                .tint(.orange)
                            Text(camera.statusText)
                                .font(.headline)
                                .foregroundColor(.white.opacity(0.85))
                            Text("將 InfiRay T2-Search 插入 iPad USB-C 即可開始")
                                .font(.subheadline)
                                .foregroundColor(.gray)
                        }
                    }
                }
            }

            // Top Status HUD
            VStack {
                topBar
                Spacer()
                if showCalibration {
                    calibrationPanel
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }
                bottomBar
            }

            // Save Confirmation Toast
            if let toast = saveToast {
                VStack {
                    Text(toast)
                        .font(.callout.bold())
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.top, 70)
                    Spacer()
                }
                .transition(.opacity)
            }
        }
        .onAppear { camera.start() }
        .onDisappear { camera.stop() }
    }

    @ViewBuilder
    private func temperatureOverlay(in size: CGSize) -> some View {
        ZStack {
            // Center crosshair
            Image(systemName: "plus")
                .font(.system(size: 20, weight: .light))
                .foregroundColor(.white.opacity(0.8))
                .position(x: size.width / 2, y: size.height / 2)

            if camera.stats.hasRadiometricData {
                // Center temperature label
                Text(String(format: "%.1f°C", camera.stats.centerTempC))
                    .font(.caption.monospacedDigit().bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.6), in: Capsule())
                    .foregroundColor(.white)
                    .position(x: size.width / 2, y: size.height / 2 - 22)

                // Max Hotspot (Red)
                markerView(
                    point: camera.stats.maxPoint,
                    size: size,
                    color: .red,
                    label: String(format: "MAX %.1f°C", camera.stats.maxTempC)
                )

                // Min Coldspot (Cyan)
                markerView(
                    point: camera.stats.minPoint,
                    size: size,
                    color: .cyan,
                    label: String(format: "MIN %.1f°C", camera.stats.minTempC)
                )

                // User Tap Spot (Yellow)
                if let tap = camera.tapPoint, let spotC = camera.stats.spotTempC {
                    markerView(
                        point: tap,
                        size: size,
                        color: .yellow,
                        label: String(format: "%.1f°C", spotC)
                    )
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func markerView(point: CGPoint, size: CGSize, color: Color, label: String) -> some View {
        let px = point.x * size.width
        let py = point.y * size.height
        return VStack(spacing: 2) {
            Circle()
                .stroke(color, lineWidth: 2)
                .frame(width: 14, height: 14)
            Text(label)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Color.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 4))
                .foregroundColor(color)
        }
        .position(x: px, y: py)
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(camera.externalCameraName != nil ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(camera.statusText)
                    .font(.caption.bold())
                    .lineLimit(1)
                if !camera.frameInfo.isEmpty {
                    Text(camera.frameInfo)
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.gray)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.ultraThinMaterial, in: Capsule())

            Spacer()

            if camera.stats.hasRadiometricData {
                Text(String(format: "%.1f° ~ %.1f°C", camera.stats.minTempC, camera.stats.maxTempC))
                    .font(.caption.monospacedDigit().bold())
                    .foregroundColor(.orange)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(.ultraThinMaterial, in: Capsule())
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }

    private var calibrationPanel: some View {
        VStack(spacing: 10) {
            HStack {
                Text("雙鏡頭對齊校正（已自動記憶）")
                    .font(.subheadline.bold())
                Spacer()
                Button("重設") { alignment.reset() }
                    .font(.caption.bold())
                    .foregroundColor(.orange)
            }

            HStack(spacing: 16) {
                sliderRow("實景縮放", value: $alignment.visibleScale, range: 0.8...4.0, fmt: "%.2f×")
                sliderRow("X 偏移", value: $alignment.offsetX, range: -250...250, fmt: "%.0f")
                sliderRow("Y 偏移", value: $alignment.offsetY, range: -250...250, fmt: "%.0f")
            }

            HStack(spacing: 16) {
                if camera.fusionMode == .msx {
                    sliderRow("輪廓強度", value: $alignment.edgeIntensity, range: 1...15, fmt: "%.1f")
                    sliderRow("輪廓透明度", value: $alignment.edgeOpacity, range: 0.1...1.0, fmt: "%.0%%", percent: true)
                } else {
                    sliderRow("融合透明度", value: $alignment.blendOpacity, range: 0...1, fmt: "%.0%%", percent: true)
                }

                HStack(spacing: 8) {
                    Button {
                        alignment.thermalRotation = (alignment.thermalRotation + 90) % 360
                    } label: {
                        Label("\(alignment.thermalRotation)°", systemImage: "rotate.right")
                            .font(.caption.bold())
                    }
                    .buttonStyle(.bordered)

                    Toggle("鏡像", isOn: $alignment.mirrorThermal)
                        .toggleStyle(.button)
                        .font(.caption.bold())
                }
            }
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, fmt: String, percent: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.caption2).foregroundColor(.gray)
                Spacer()
                Text(String(format: fmt, percent ? value.wrappedValue * 100 : value.wrappedValue))
                    .font(.caption2.monospacedDigit())
            }
            Slider(value: value, in: range)
                .tint(.orange)
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 10) {
            // Fusion Modes
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(FusionMode.allCases) { m in
                        Button {
                            camera.fusionMode = m
                        } label: {
                            Label(m.rawValue, systemImage: m.icon)
                                .font(.caption.bold())
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(camera.fusionMode == m ? Color.orange : Color.white.opacity(0.12), in: Capsule())
                                .foregroundColor(camera.fusionMode == m ? .black : .white)
                        }
                    }
                }
            }

            // Palette Menu
            Menu {
                ForEach(ThermalPalette.allCases) { p in
                    Button {
                        camera.palette = p
                    } label: {
                        HStack {
                            Text(p.rawValue)
                            if camera.palette == p { Image(systemName: "checkmark") }
                        }
                    }
                }
            } label: {
                Label(camera.palette.rawValue, systemImage: "paintpalette.fill")
                    .font(.caption.bold())
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.15), in: Capsule())
            }

            // Calibration Toggle
            Button {
                withAnimation { showCalibration.toggle() }
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.body.bold())
                    .padding(9)
                    .background(showCalibration ? Color.orange : Color.white.opacity(0.15), in: Circle())
                    .foregroundColor(showCalibration ? .black : .white)
            }

            // Capture Button
            Button(action: saveSnapshot) {
                Image(systemName: "camera.circle.fill")
                    .font(.system(size: 38))
                    .foregroundColor(.white)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
        .padding(.horizontal, 14)
        .padding(.bottom, 14)
    }

    private func saveSnapshot() {
        guard let img = camera.compositeImage else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                showToast("請允許相簿寫入權限")
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: img)
            }) { ok, _ in
                showToast(ok ? "已儲存融合照片至相簿" : "儲存失敗")
            }
        }
    }

    private func showToast(_ text: String) {
        DispatchQueue.main.async {
            withAnimation { saveToast = text }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                withAnimation { saveToast = nil }
            }
        }
    }
}
