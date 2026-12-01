import FanCore
import SwiftUI

private struct GraphSpace {
    let rect: CGRect

    func position(_ point: CurvePoint) -> CGPoint {
        let x = min(1, max(0, (point.temperature - 25) / 70))
        let y = min(1, max(0, point.speed / 100))
        return CGPoint(x: rect.minX + x * rect.width, y: rect.maxY - y * rect.height)
    }

    func values(at point: CGPoint) -> (Double, Double) {
        let x = Double((point.x - rect.minX) / rect.width)
        let y = Double((rect.maxY - point.y) / rect.height)
        return ((25 + x * 70).rounded(), min(100, max(0, (y * 100).rounded())))
    }
}

private final class CurveEditorState: ObservableObject {
    @Published var selected: UUID?
    @Published var dragging: UUID?
    @Published var showValues = false
}

struct CurveEditor: View {
    @Binding var points: [CurvePoint]
    let liveTemperature: Double?
    @StateObject private var viewState = CurveEditorState()

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            GeometryReader { geometry in
                let space = GraphSpace(rect: CGRect(
                    x: 39, y: 15, width: max(1, geometry.size.width - 56), height: max(1, geometry.size.height - 40)
                ))
                Canvas { context, _ in draw(context, in: space) }
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { event in drag(from: event.startLocation, to: event.location, in: space) }
                        .onEnded { _ in viewState.dragging = nil })
                    .accessibilityHidden(true)
            }
            .frame(height: 220)

            HStack {
                Button(viewState.showValues ? "Hide exact values" : "Edit exact values") { viewState.showValues.toggle() }
                    .buttonStyle(.plain)
                    .foregroundStyle(FanStyle.accent)
                Spacer()
                if let liveTemperature {
                    Text("Live \(Int(liveTemperature.rounded()))°C")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .help("The dashed line shows the current temperature.")
                }
                Button(action: addPoint) { Image(systemName: "plus") }
                    .help("Add curve point")
                    .accessibilityLabel("Add curve point")
                    .disabled(points.count >= Profile.pointCount.upperBound || largestGap == nil)
                Button(action: removePoint) { Image(systemName: "minus") }
                    .help("Remove selected curve point")
                    .accessibilityLabel("Remove selected curve point")
                    .disabled(viewState.selected == nil || points.count <= Profile.pointCount.lowerBound)
            }
            .font(.callout.weight(.medium))

            if viewState.showValues {
                Grid(alignment: .trailing, horizontalSpacing: 13, verticalSpacing: 5) {
                    GridRow {
                        Text("Point").gridColumnAlignment(.leading)
                        Text("Temperature (°C)")
                        Text("Speed (%)")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    ForEach(Array(points.indices), id: \.self) { index in
                        GridRow {
                            Button("Point \(index + 1)") { viewState.selected = points[index].id }
                                .buttonStyle(.plain)
                                .foregroundStyle(viewState.selected == points[index].id ? FanStyle.accent : .primary)
                            TextField("Temperature for point \(index + 1)", value: $points[index].temperature, format: .number)
                                .accessibilityLabel("Temperature for point \(index + 1) in Celsius")
                                .frame(width: 106)
                            TextField("Speed for point \(index + 1)", value: $points[index].speed, format: .number)
                                .accessibilityLabel("Fan speed for point \(index + 1) in percent")
                                .frame(width: 88)
                        }
                        .font(.callout)
                        .monospacedDigit()
                    }
                }
                Text("0% corresponds to the firmware minimum.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onChange(of: points.map(\.id)) { _, ids in
            if let current = viewState.selected, !ids.contains(current) { viewState.selected = nil }
        }
    }

    private var largestGap: (Int, Double)? {
        guard points.count >= 2 else { return nil }
        return (0..<(points.count - 1)).compactMap { index -> (Int, Double)? in
            let width = points[index + 1].temperature - points[index].temperature
            return width >= 2 ? (index, width) : nil
        }.max { $0.1 < $1.1 }
    }

    private func addPoint() {
        guard points.count < Profile.pointCount.upperBound, let (index, width) = largestGap else { return }
        let left = points[index]
        let right = points[index + 1]
        let point = CurvePoint((left.temperature + width / 2).rounded(), ((left.speed + right.speed) / 2).rounded())
        points.insert(point, at: index + 1)
        viewState.selected = point.id
    }

    private func removePoint() {
        guard points.count > Profile.pointCount.lowerBound,
              let index = points.firstIndex(where: { $0.id == viewState.selected }) else { return }
        points.remove(at: index)
        viewState.selected = points[min(index, points.count - 1)].id
    }

    private func drag(from start: CGPoint, to destination: CGPoint, in space: GraphSpace) {
        if viewState.dragging == nil {
            guard let point = points.min(by: { distance(space.position($0), start) < distance(space.position($1), start) }),
                  distance(space.position(point), start) < 22 else { return }
            viewState.dragging = point.id
            viewState.selected = point.id
        }
        guard let index = points.firstIndex(where: { $0.id == viewState.dragging }) else { return }
        let (temperature, speed) = space.values(at: destination)
        let low = index == 0 ? 25 : points[index - 1].temperature + 1
        let high = index == points.count - 1 ? 95 : points[index + 1].temperature - 1
        if low <= high { points[index].temperature = min(high, max(low, temperature)) }
        points[index].speed = speed
    }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x - b.x, a.y - b.y) }

    private func draw(_ context: GraphicsContext, in space: GraphSpace) {
        let rect = space.rect
        var grid = Path()
        for speed in [0, 25, 50, 75, 100] {
            let y = space.position(.init(25, Double(speed))).y
            grid.move(to: CGPoint(x: rect.minX, y: y))
            grid.addLine(to: CGPoint(x: rect.maxX, y: y))
            context.draw(Text("\(speed)%").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary),
                         at: CGPoint(x: rect.minX - 8, y: y), anchor: .trailing)
        }
        for temperature in [25, 40, 55, 70, 85, 95] {
            let x = space.position(.init(Double(temperature), 0)).x
            grid.move(to: CGPoint(x: x, y: rect.minY))
            grid.addLine(to: CGPoint(x: x, y: rect.maxY))
            context.draw(Text("\(temperature)°").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary),
                         at: CGPoint(x: x, y: rect.maxY + 16))
        }
        context.stroke(grid, with: .color(Color.primary.opacity(0.10)), lineWidth: 1)

        let validPoints = points.filter { $0.temperature.isFinite && $0.speed.isFinite }
        if let first = validPoints.first, let last = validPoints.last {
            var line = Path()
            line.move(to: CGPoint(x: rect.minX, y: space.position(first).y))
            for point in validPoints { line.addLine(to: space.position(point)) }
            line.addLine(to: CGPoint(x: rect.maxX, y: space.position(last).y))
            var fill = line
            fill.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            fill.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            fill.closeSubpath()
            context.fill(fill, with: .color(FanStyle.accent.opacity(0.08)))
            context.stroke(line, with: .color(FanStyle.accent), style: StrokeStyle(lineWidth: 2.6, lineJoin: .round))
        }
        if let temperature = liveTemperature, (25...95).contains(temperature) {
            let x = space.position(.init(temperature, 0)).x
            var marker = Path()
            marker.move(to: CGPoint(x: x, y: rect.minY))
            marker.addLine(to: CGPoint(x: x, y: rect.maxY))
            context.stroke(marker, with: .color(FanStyle.accent.opacity(0.72)), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
        }
        for point in validPoints {
            let center = space.position(point)
            let radius = viewState.selected == point.id ? 6.5 : 4.5
            let circle = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                                width: radius * 2, height: radius * 2))
            context.fill(circle, with: .color(FanStyle.accent))
            context.stroke(circle, with: .color(FanStyle.surface.opacity(0.9)), lineWidth: 1.5)
        }
    }
}
