import Foundation

public enum ControlMode: String, CaseIterable, Codable, Identifiable {
    case system, fixed, curve
    public var id: Self { self }
    public var title: String { rawValue.capitalized }
}

public enum TemperatureSource: String, CaseIterable, Codable, Identifiable {
    case cpu, gpu, hottest
    public var id: Self { self }
    public var title: String {
        switch self {
        case .cpu: return "CPU"
        case .gpu: return "GPU"
        case .hottest: return "Hotter of CPU or GPU"
        }
    }
}

public struct CurvePoint: Codable, Equatable, Identifiable {
    public var id: UUID
    public var temperature: Double
    public var speed: Double

    public init(_ temperature: Double, _ speed: Double, id: UUID = UUID()) {
        self.id = id
        self.temperature = temperature
        self.speed = speed
    }
}

public struct FanSetting: Codable, Equatable {
    public var points: [CurvePoint]
    public var fixedRPM: Int

    public init(points: [CurvePoint], fixedRPM: Int = 2500) {
        self.points = points
        self.fixedRPM = fixedRPM
    }

    public func speed(at temperature: Double) -> Double {
        guard let first = points.first, let last = points.last else { return 1 }
        if temperature <= first.temperature { return first.speed / 100 }
        for (lower, upper) in zip(points, points.dropFirst()) where temperature <= upper.temperature {
            let fraction = (temperature - lower.temperature) / (upper.temperature - lower.temperature)
            return (lower.speed + (upper.speed - lower.speed) * fraction) / 100
        }
        return last.speed / 100
    }
}

public struct ResponseSettings: Codable, Equatable {
    public var hysteresis: Double = 2
    public var cooldown: Double = 8
    public var riseRate: Double = 1500
    public var fallRate: Double = 300
    public init() {}
}

public struct Profile: Codable, Equatable, Identifiable {
    public static let pointCount = 2...8
    public static let temperatureRange = 25.0...95.0
    public static let speedRange = 0.0...100.0

    public var id: UUID
    public var name: String
    public var source: TemperatureSource
    public var linked: Bool
    public var left: FanSetting
    public var right: FanSetting
    public var response: ResponseSettings

    public init(id: UUID = UUID(), name: String, points: [CurvePoint]) {
        self.id = id
        self.name = name
        source = .hottest
        linked = true
        left = FanSetting(points: points)
        right = left
        response = ResponseSettings()
    }

    public func setting(for fan: Int) -> FanSetting { linked || fan == 0 ? left : right }

    public func validated() throws -> Profile {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.utf8.count <= 80,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ProfileError.invalid("Use a profile name from 1 to 80 bytes without control characters.")
        }
        for setting in [left, right] {
            guard Self.pointCount.contains(setting.points.count), (500...10000).contains(setting.fixedRPM),
                  Set(setting.points.map(\.id)).count == setting.points.count else {
                throw ProfileError.invalid("Use 2–8 distinct curve points and a valid fixed RPM.")
            }
            var previous = -Double.infinity
            for point in setting.points {
                guard Self.temperatureRange.contains(point.temperature), Self.speedRange.contains(point.speed),
                      point.temperature - previous >= 1 else {
                    throw ProfileError.invalid("Keep points at least 1°C apart and within the graph.")
                }
                previous = point.temperature
            }
        }
        guard (0...8).contains(response.hysteresis), (0...45).contains(response.cooldown),
              (250...4000).contains(response.riseRate), (50...2500).contains(response.fallRate) else {
            throw ProfileError.invalid("One of the advanced response settings is outside its range.")
        }
        return self
    }

    public func duplicate(named name: String) -> Profile {
        var copy = self
        copy.id = UUID()
        copy.name = name
        return copy
    }

    public static let presets = [
        Profile(id: UUID(uuidString: "430391AD-A2F5-4735-8AC5-C1B77965334B")!, name: "Quiet",
                points: [.init(35, 0), .init(60, 8), .init(73, 32), .init(86, 86), .init(92, 100)]),
        Profile(id: UUID(uuidString: "9D954E63-6F04-488F-B880-09C43F892C91")!, name: "Balanced",
                points: [.init(35, 0), .init(50, 15), .init(64, 42), .init(77, 72), .init(90, 100)]),
        Profile(id: UUID(uuidString: "3EAE27E9-67EB-43B6-AE18-B07813357ACA")!, name: "Performance",
                points: [.init(35, 22), .init(48, 46), .init(62, 70), .init(75, 90), .init(85, 100)])
    ]
}

public enum ProfileError: LocalizedError {
    case invalid(String)
    public var errorDescription: String? {
        switch self { case .invalid(let message): return message }
    }
}

public struct ProfileDocument: Codable {
    public static let byteLimit = 65_536
    public var version = 1
    public var profile: Profile
    public init(profile: Profile) { self.profile = profile }

    public static func decode(_ data: Data) throws -> Profile {
        guard data.count <= byteLimit else { throw ProfileError.invalid("The profile file exceeds 64 KB.") }
        let document = try JSONDecoder().decode(Self.self, from: data)
        guard document.version == 1 else { throw ProfileError.invalid("This profile version is unsupported.") }
        return try document.profile.validated()
    }
}
