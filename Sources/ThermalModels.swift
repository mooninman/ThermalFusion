import SwiftUI

enum ThermalPalette: String, CaseIterable, Identifiable {
    case ironbow = "鐵紅"
    case rainbow = "彩虹"
    case whiteHot = "白熱"
    case blackHot = "黑熱"
    case lava = "熔岩"
    case original = "原始"

    var id: String { rawValue }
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
    var hasRadiometricData: Bool = false
    var minTempC: Float = 0
    var maxTempC: Float = 0
    var centerTempC: Float = 0
    var spotTempC: Float? = nil
    /// Normalized coordinates (0...1, top-left origin)
    var minPoint: CGPoint = CGPoint(x: 0.5, y: 0.5)
    var maxPoint: CGPoint = CGPoint(x: 0.5, y: 0.5)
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

    private let defaults = UserDefaults.standard

    init() {
        self.offsetX = defaults.object(forKey: "tf_offsetX") as? Double ?? 0.0
        self.offsetY = defaults.object(forKey: "tf_offsetY") as? Double ?? 0.0
        // Default scale slightly zoomed in because T2-Search is a telephoto lens vs iPad wide camera
        self.visibleScale = defaults.object(forKey: "tf_visibleScale") as? Double ?? 2.0
        self.thermalRotation = defaults.object(forKey: "tf_thermalRotation") as? Int ?? 0
        self.mirrorThermal = defaults.object(forKey: "tf_mirrorThermal") as? Bool ?? false
        self.blendOpacity = defaults.object(forKey: "tf_blendOpacity") as? Double ?? 0.55
        self.edgeIntensity = defaults.object(forKey: "tf_edgeIntensity") as? Double ?? 6.0
        self.edgeOpacity = defaults.object(forKey: "tf_edgeOpacity") as? Double ?? 0.75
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
    }
}
