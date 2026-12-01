import Foundation

public struct CurveEngine {
    private struct FanState {
        var temperature: Double
        var lastIncrease: Double
        var rpm: Double
    }

    private var state: [Int: FanState] = [:]
    private var lastTick: Double?
    public init() {}

    public mutating func targets(profile: Profile, mode: ControlMode,
                                 snapshot: HardwareSnapshot, now: Double) -> [Int: Double]? {
        guard mode != .system, let selected = snapshot.temperature(profile.source),
              let hottest = snapshot.temperature(.hottest) else { return nil }
        let elapsed = min(4, max(0, now - (lastTick ?? now - 1)))
        lastTick = now
        var output: [Int: Double] = [:]
        for fan in snapshot.fans {
            guard let limits = fan.limits, let actual = fan.actual, let target = fan.target else { return nil }
            let settings = profile.setting(for: fan.id)
            let width = limits.upperBound - limits.lowerBound
            let clamp: (Double) -> Double = { min(limits.upperBound, max(limits.lowerBound, $0)) }
            var previous = state[fan.id] ?? FanState(temperature: selected, lastIncrease: now,
                                                      rpm: clamp(target > 0 ? target : actual))
            let temperature = selected
            if temperature >= previous.temperature {
                if temperature > previous.temperature { previous.lastIncrease = now }
                previous.temperature = temperature
            } else if now - previous.lastIncrease >= profile.response.cooldown &&
                        previous.temperature - temperature >= profile.response.hysteresis {
                previous.temperature = temperature
            }

            let requested = mode == .fixed
                ? Double(settings.fixedRPM)
                : limits.lowerBound + width * settings.speed(at: previous.temperature)
            let delta = clamp(requested) - previous.rpm
            let stepped = mode == .fixed ? requested
                : previous.rpm + min(profile.response.riseRate * elapsed, max(-profile.response.fallRate * elapsed, delta))

            // Keep the upper temperature range conservative even in Fixed mode.
            let safetyFloor = hottest < 80 ? limits.lowerBound
                : limits.lowerBound + width * min(1, 0.60 + (hottest - 80) * 0.04)
            previous.rpm = clamp(max(safetyFloor, stepped))
            state[fan.id] = previous
            output[fan.id] = clamp(previous.rpm.rounded())
        }
        return output
    }
}
