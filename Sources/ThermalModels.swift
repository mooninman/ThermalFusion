import SwiftUI

enum ThermalPalette: String, CaseIterable, Identifiable {
    case ironbow = "鐵紅"
    case rainbow = "彩虹"
    case whiteHot = "白熱"
    case blackHot = "黑熱"
    case lava = "熔岩"
    case arctic = "北極藍"
    case hotAlert = "高溫警示"
    case original = "原始"

    var id: String { rawValue }

    /// Normalized color stops (t, r, g, b) from cold (0) to hot (1)
    var colorStops: [(Float, Float, Float, Float)] {
        switch self {
        case .ironbow:
            return [
                (0.00, 0.00, 0.00, 0.14),
                (0.20, 0.25, 0.00, 0.48),
                (0.45, 0.74, 0.06, 0.42),
                (0.70, 0.96, 0.45, 0.05),
                (0.88, 1.00, 0.85, 0.15),
                (1.00, 1.00, 1.00, 0.96)
            ]
        case .rainbow:
            return [
                (0.00, 0.00, 0.00, 0.55),
                (0.20, 0.00, 0.42, 1.00),
                (0.40, 0.00, 0.95, 0.85),
                (0.60, 0.15, 0.95, 0.15),
                (0.80, 1.00, 0.90, 0.00),
                (1.00, 1.00, 0.10, 0.05)
            ]
        case .whiteHot:
            return [(0.0, 0.0, 0.0, 0.0), (1.0, 1.0, 1.0, 1.0)]
        case .blackHot:
            return [(0.0, 1.0, 1.0, 1.0), (1.0, 0.0, 0.0, 0.0)]
        case .lava:
            return [
                (0.00, 0.00, 0.00, 0.04),
                (0.28, 0.45, 0.00, 0.05),
                (0.58, 0.95, 0.24, 0.00),
                (0.84, 1.00, 0.76, 0.06),
                (1.00, 1.00, 1.00, 0.92)
            ]
        case .arctic:
            return [
                (0.00, 0.02, 0.05, 0.24),
                (0.30, 0.00, 0.36, 0.76),
                (0.55, 0.16, 0.82, 0.92),
                (0.75, 0.92, 0.95, 0.88),
                (0.90, 1.00, 0.62, 0.10),
                (1.00, 1.00, 0.96, 0.82)
            ]
        case .hotAlert:
            return [
                (0.00, 0.05, 0.05, 0.07),
                (0.45, 0.42, 0.42, 0.45),
                (0.80, 0.78, 0.78, 0.80),
                (0.85, 0.95, 0.15, 0.05),
                (0.94, 1.00, 0.45, 0.00),
                (1.00, 1.00, 0.92, 0.20)
            ]
        case .original:
            return [(0.0, 0.1, 0.1, 0.1), (1.0, 0.95, 0.95, 0.95)]
        }
    }

    /// SwiftUI gradient stops from COLD (leading) to HOT (trailing) for top horizontal scale bar
    var horizontalGradientStops: [Gradient.Stop] {
        colorStops.map { stop in
            Gradient.Stop(
                color: Color(red: Double(stop.1), green: Double(stop.2), blue: Double(stop.3)),
                location: CGFloat(stop.0)
            )
        }
    }
}

enum FusionMode: String, CaseIterable, Identifiable {
    case msx = "MSX 輪廓"
    case blend = "疊加融合"
    case thermalOnly = "純熱像"
    case visibleOnly = "純實景"
    case pip = "畫中畫"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .msx: return "sparkles.rectangle.stack"
        case .blend: return "square.2.layers.3d.top.filled"
        case .thermalOnly: return "flame.fill"
        case .visibleOnly: return "camera.fill"
        case .pip: return "pip.fill"
        }
    }
}

struct TemperatureStats {
    var hasLiveTracking: Bool = false
    var hasRadiometricData: Bool = false
    var minTempC: Float = 0
    var maxTempC: Float = 0
    var centerTempC: Float = 0
    var spotTempC: Float? = nil
    /// Normalized display coordinates (0...1, top-left origin, matching rotated/mirrored image)
    var minPoint: CGPoint = CGPoint(x: 0.5, y: 0.5)
    var maxPoint: CGPoint = CGPoint(x: 0.5, y: 0.5)
    /// Real-time manual focus assist metrics
    var focusScore: Double = 0
    var focusPeak: Double = 0
    var focusRatio: Double = 0
    /// Telemetry / radiometry diagnostic summary
    var telemetrySummary: String = "等待熱像串流..."

    func formatValue(_ value: Float) -> String {
        if hasRadiometricData {
            return String(format: "%.1f°C", value)
        } else {
            return String(format: "%.0f%%", min(max(0, value), 100))
        }
    }

    func formatCompact(_ value: Float) -> String {
        if hasRadiometricData {
            return String(format: "%.1f°", value)
        } else {
            return String(format: "%.0f%%", min(max(0, value), 100))
        }
    }
}

struct AlignmentSnapshot {
    let offsetX: Double
    let offsetY: Double
    let visibleScale: Double
    let thermalRotation: Int
    let mirrorThermal: Bool
    let blendOpacity: Double
    let edgeIntensity: Double
    let edgeOpacity: Double
    let sharpenLevel: Double
    let focusAssistEnabled: Bool
    let tempOffsetC: Double
    let preferMultiCam: Bool
}

struct DiagnosticInfo {
    var externalName: String = "未偵測到"
    var sessionMode: String = "尚未啟動"
    var thermalResolution: String = "-"
    var thermalPixelFormat: String = "-"
    var visibleResolution: String = "-"
    var fps: Double = 0
    var isMultiCamHardwareSupported: Bool = false
    var multiCamSetsSummary: String = "-"
    var hardwareCost: Float = 0
    var systemPressureCost: Float = 0
    var externalFormats: [String] = []
    var telemetryDetail: String = "-"
    var lastError: String? = nil
}

final class AlignmentSettings: ObservableObject {
    @Published var offsetX: Double { didSet { save() } }
    @Published var offsetY: Double { didSet { save() } }
    @Published var visibleScale: Double { didSet { save() } }
    @Published var thermalRotation: Int { didSet { save() } }
    @Published var mirrorThermal: Bool { didSet { save() } }
    @Published var blendOpacity: Double { didSet { save() } }
    @Published var edgeIntensity: Double { didSet { save() } }
    @Published var edgeOpacity: Double { didSet { save() } }
    @Published var sharpenLevel: Double { didSet { save() } }
    @Published var focusAssistEnabled: Bool { didSet { save() } }
    @Published var tempOffsetC: Double { didSet { save() } }
    @Published var preferMultiCam: Bool { didSet { save() } }
    @Published var burnInHUD: Bool { didSet { save() } }

    private let defaults = UserDefaults.standard

    init() {
        self.offsetX = defaults.object(forKey: "tf_offsetX") as? Double ?? 0.0
        self.offsetY = defaults.object(forKey: "tf_offsetY") as? Double ?? 0.0
        self.visibleScale = defaults.object(forKey: "tf_visibleScale") as? Double ?? 2.0
        self.thermalRotation = defaults.object(forKey: "tf_thermalRotation") as? Int ?? 0
        self.mirrorThermal = defaults.object(forKey: "tf_mirrorThermal") as? Bool ?? false
        self.blendOpacity = defaults.object(forKey: "tf_blendOpacity") as? Double ?? 0.55
        self.edgeIntensity = defaults.object(forKey: "tf_edgeIntensity") as? Double ?? 6.0
        self.edgeOpacity = defaults.object(forKey: "tf_edgeOpacity") as? Double ?? 0.75
        self.sharpenLevel = defaults.object(forKey: "tf_sharpenLevel") as? Double ?? 0.85
        self.focusAssistEnabled = defaults.object(forKey: "tf_focusAssistEnabled") as? Bool ?? false
        self.tempOffsetC = defaults.object(forKey: "tf_tempOffsetC") as? Double ?? 0.0
        self.preferMultiCam = defaults.object(forKey: "tf_preferMultiCam") as? Bool ?? true
        self.burnInHUD = defaults.object(forKey: "tf_burnInHUD") as? Bool ?? true
    }

    func snapshot() -> AlignmentSnapshot {
        AlignmentSnapshot(
            offsetX: offsetX,
            offsetY: offsetY,
            visibleScale: visibleScale,
            thermalRotation: thermalRotation,
            mirrorThermal: mirrorThermal,
            blendOpacity: blendOpacity,
            edgeIntensity: edgeIntensity,
            edgeOpacity: edgeOpacity,
            sharpenLevel: sharpenLevel,
            focusAssistEnabled: focusAssistEnabled,
            tempOffsetC: tempOffsetC,
            preferMultiCam: preferMultiCam
        )
    }

    func reset() {
        offsetX = 0.0
        offsetY = 0.0
        visibleScale = 2.0
        thermalRotation = 0
        mirrorThermal = false
        blendOpacity = 0.55
        edgeIntensity = 6.0
        edgeOpacity = 0.75
        sharpenLevel = 0.85
    }

    private func save() {
        defaults.set(offsetX, forKey: "tf_offsetX")
        defaults.set(offsetY, forKey: "tf_offsetY")
        defaults.set(visibleScale, forKey: "tf_visibleScale")
        defaults.set(thermalRotation, forKey: "tf_thermalRotation")
        defaults.set(mirrorThermal, forKey: "tf_mirrorThermal")
        defaults.set(blendOpacity, forKey: "tf_blendOpacity")
        defaults.set(edgeIntensity, forKey: "tf_edgeIntensity")
        defaults.set(edgeOpacity, forKey: "tf_edgeOpacity")
        defaults.set(sharpenLevel, forKey: "tf_sharpenLevel")
        defaults.set(focusAssistEnabled, forKey: "tf_focusAssistEnabled")
        defaults.set(tempOffsetC, forKey: "tf_tempOffsetC")
        defaults.set(preferMultiCam, forKey: "tf_preferMultiCam")
        defaults.set(burnInHUD, forKey: "tf_burnInHUD")
    }
}
