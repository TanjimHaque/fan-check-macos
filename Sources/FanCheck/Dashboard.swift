import AppKit
import FanCore
import SwiftUI
import UniformTypeIdentifiers

enum FanStyle {
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor(srgbRed: 0.44, green: 0.83, blue: 0.76, alpha: 1)
        }
        return NSColor(srgbRed: 0.08, green: 0.41, blue: 0.36, alpha: 1)
    })
    static let background = Color(nsColor: .windowBackgroundColor)
    static let surface = Color(nsColor: .controlBackgroundColor)
    static let line = Color.primary.opacity(0.10)
}

private extension View {
    func panel() -> some View {
        background(FanStyle.surface, in: RoundedRectangle(cornerRadius: 13))
            .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(FanStyle.line, lineWidth: 1) }
    }
}

private final class DashboardState: ObservableObject {
    @Published var advanced = false
    @Published var importing = false
    @Published var confirmingDelete = false
    @Published var showingSetup = false
    @Published var renaming = false
    @Published var newName = ""
}

struct Dashboard: View {
    @ObservedObject var model: AppModel
    @StateObject private var viewState = DashboardState()

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            heading
            readings
            Divider()
            controls
            ScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    if model.editingMode == .system {
                        systemPanel
                    } else {
                        editingSurface
                        if let issue = model.validation {
                            Label(issue, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
                .padding(.bottom, 3)
            }
            HStack(spacing: 12) {
                statusLine
                if model.editingMode != .system { profileActions }
            }
            if let result = model.state.control.lastTest {
                Label(result.summary, systemImage: result.passed ? "checkmark.circle" : "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(result.passed ? FanStyle.accent : .orange)
                    .accessibilityIdentifier("fan-check-test-result")
            }
        }
        .padding(.horizontal, 25)
        .padding(.vertical, 21)
        .frame(minWidth: 650, minHeight: 590)
        .background(FanStyle.background)
        .tint(FanStyle.accent)
        .fileImporter(isPresented: $viewState.importing, allowedContentTypes: [.json]) { result in
            if case .success(let url) = result { model.importProfile(from: url) }
            if case .failure(let error) = result { model.message = error.localizedDescription }
        }
        .alert("Fan Check", isPresented: Binding(
            get: { model.message != nil }, set: { if !$0 { model.message = nil } }
        )) {
            Button("OK", role: .cancel) { model.message = nil }
        } message: { Text(model.message ?? "") }
        .confirmationDialog("Delete “\(model.draft.name)”?", isPresented: $viewState.confirmingDelete) {
            Button("Delete profile", role: .destructive) { model.delete() }
        }
        .alert("Rename profile", isPresented: $viewState.renaming) {
            TextField("Profile name", text: $viewState.newName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { model.rename(to: viewState.newName) }
        }
        .sheet(isPresented: $viewState.showingSetup) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Enable fan control").font(.title2.weight(.semibold))
                Text("From the Fan Check source folder, run these commands in Terminal. The setup script asks for administrator approval.")
                Text("./Scripts/build.sh\nsudo ./Scripts/install.sh").font(.system(.body, design: .monospaced))
                    .textSelection(.enabled).padding(12).background(FanStyle.line, in: RoundedRectangle(cornerRadius: 7))
                Text("Open the installed Fan Check app from Applications after setup.")
                    .foregroundStyle(.secondary)
                Button("Done") { viewState.showingSetup = false }.keyboardShortcut(.defaultAction)
            }
            .padding(24)
            .frame(width: 420)
        }
    }

    private var heading: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Fan Check").font(.system(size: 23, weight: .semibold))
                Text(hardwareName).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if model.demo {
                Text("Demo data").font(.caption).foregroundStyle(.secondary)
            }
            Button {
                model.submit(.init(model.isTesting ? .cancelTest : .test))
            } label: {
                Label(model.isTesting ? "Stop max test" : "Max test",
                      systemImage: model.isTesting ? "stop.circle" : "bolt")
            }
            .disabled(!model.canApply)
            .help("Run both fans at maximum for 10 seconds.")
        }
    }

    private var hardwareName: String {
        if model.state.hardware.model == SMCFanHardware.initialModel { return "MacBook Pro · 16-inch M1 Max" }
        return model.state.hardware.model.isEmpty ? "Reading this Mac" : model.state.hardware.model
    }

    private var readings: some View {
        let fans = model.state.hardware.fans
        return HStack(spacing: 0) {
            metric("CPU", value: temperature(model.state.hardware.cpu), definition: "Hottest mapped CPU core")
            metric("GPU", value: temperature(model.state.hardware.gpu), definition: "Hottest mapped GPU reading", separated: true)
            if fans.isEmpty {
                metric("Fans", value: "—", footer: "RPM unavailable", separated: true)
            } else {
                ForEach(fans.primaryPair) { fan in
                    metric(fan.id == 0 ? "Fan 1" : "Fan 2", value: rpm(fan.actual), unit: "RPM",
                           footer: fan.target.map { "Target \(rpm($0))" } ?? "Target unavailable",
                           definition: "Actual and target speed in RPM", separated: true)
                }
            }
        }
    }

    private func metric(_ title: String, value: String, unit: String = "", footer: String? = nil,
                        definition: String = "", separated: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value).font(.system(size: 21, weight: .medium)).monospacedDigit()
                if !unit.isEmpty { Text(unit).font(.caption).foregroundStyle(.secondary) }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.65)
            if let footer { Text(footer).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
        }
        .padding(.leading, separated ? 18 : 0)
        .frame(maxWidth: .infinity, minHeight: 57, alignment: .topLeading)
        .overlay(alignment: .leading) {
            if separated { Rectangle().fill(FanStyle.line).frame(width: 1).padding(.vertical, 4) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([title, "\(value) \(unit)", footer.map { "\($0) \(unit)" }].compactMap { $0 }.joined(separator: ", "))
        .help(definition)
    }

    private var controls: some View {
        HStack(spacing: 11) {
            Picker("Fan mode", selection: Binding(get: { model.editingMode }, set: { model.selectMode($0) })) {
                ForEach(ControlMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Fan mode")
            .frame(width: 220)
            Spacer()
            Picker("Profile", selection: Binding(get: { model.draft.id }, set: { model.select($0) })) {
                ForEach(model.profiles) { Text($0.name).tag($0.id) }
            }
            .labelsHidden()
            .accessibilityLabel("Profile")
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: 190)
            Menu {
                Button("New profile") { model.create(copying: false) }
                Button("Duplicate profile") { model.create(copying: true) }
                Button("Rename profile…") {
                    viewState.newName = model.draft.name
                    viewState.renaming = true
                }
                Divider()
                Button("Import profile…") { viewState.importing = true }
                Button("Export profile…", action: export)
                    .disabled(model.validation != nil)
                Divider()
                Button("Delete profile…", role: .destructive) { viewState.confirmingDelete = true }
                    .disabled(model.profiles.count <= 1 || model.state.control.profileID == model.draft.id)
            } label: {
                Image(systemName: "ellipsis.circle").accessibilityLabel("Manage profiles")
            }
            .accessibilityLabel("Manage profiles")
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    private var systemPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("System control", systemImage: "fan").font(.headline)
            Text("macOS adjusts both fans automatically and can stop them entirely at idle.")
                .foregroundStyle(.secondary)
            Button("Edit a fan curve") { model.editingMode = .curve }
        }
        .frame(maxWidth: .infinity, minHeight: 180, alignment: .leading)
        .padding(20)
        .panel()
    }

    private var profileActions: some View {
        HStack(spacing: 8) {
            if model.isDirty {
                Button("Save changes") { model.save() }.disabled(model.validation != nil)
            }
            Button(model.editingMode == .curve ? "Apply curve" : "Apply speed") { model.apply() }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canApply || model.validation != nil)
        }
    }

    private var editingSurface: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 16) {
                Text(model.editingMode == .curve ? "Fan curve" : "Fixed speed").font(.headline)
                Spacer()
                if model.editingMode == .curve {
                    Picker("Temperature source", selection: $model.draft.source) {
                        ForEach(TemperatureSource.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .accessibilityLabel("Temperature source")
                    .fixedSize()
                }
                Toggle("Link fans", isOn: $model.draft.linked).toggleStyle(.switch)
            }

            if !model.draft.linked {
                Picker("Fan to edit", selection: $model.selectedFan) {
                    Text("Fan 1").tag(0)
                    Text("Fan 2").tag(1)
                }
                .labelsHidden()
                .accessibilityLabel("Fan to edit")
                .pickerStyle(.segmented)
                .frame(width: 150)
            }
            if model.editingMode == .curve {
                CurveEditor(points: selectedSetting.points, liveTemperature: model.state.hardware.temperature(model.draft.source))
                    .id(model.selectedFan == 1 && !model.draft.linked ? 1 : 0)
            } else {
                HStack {
                    TextField("Target RPM", value: selectedSetting.fixedRPM, format: .number)
                        .textFieldStyle(.roundedBorder).frame(width: 110)
                    Text("RPM").foregroundStyle(.secondary)
                    Spacer()
                }
                Text("Targets stay within each fan’s firmware-reported range.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            if model.editingMode == .curve {
                Divider()
                DisclosureGroup("Advanced", isExpanded: $viewState.advanced) {
                    Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 10) {
                        GridRow {
                            setting("Hysteresis (°C)", value: $model.draft.response.hysteresis)
                            setting("Cooldown delay (seconds)", value: $model.draft.response.cooldown)
                        }
                        GridRow {
                            setting("Ramp up (RPM/s)", value: $model.draft.response.riseRate)
                            setting("Ramp down (RPM/s)", value: $model.draft.response.fallRate)
                        }
                    }
                    .padding(.top, 10)
                }
                .font(.callout)
            }
        }
        .padding(15)
        .panel()
    }

    private var selectedSetting: Binding<FanSetting> {
        model.selectedFan == 1 && !model.draft.linked ? $model.draft.right : $model.draft.left
    }

    private func setting(_ name: String, value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            TextField(name, value: value, format: .number).frame(width: 125).accessibilityLabel(name)
        }
    }

    private var statusLine: some View {
        HStack(spacing: 7) {
            Circle().fill(statusColor).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(statusLabel).font(.callout.weight(.medium))
            if model.state.control.phase != .active {
                Text(model.state.control.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            if !model.helperReady && model.state.hardware.canControl {
                Button("Setup…") { viewState.showingSetup = true }.font(.callout)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var statusLabel: String {
        switch model.state.control.phase {
        case .system: return model.helperReady ? "System" : "Monitor"
        case .waiting: return "Waiting"
        case .active: return [model.state.control.mode.title, model.state.control.profileName].compactMap { $0 }.joined(separator: " · ")
        case .testing: return model.state.control.secondsRemaining.map { "Max test · \($0)s" } ?? "Max test"
        case .paused: return "Paused"
        case .suspended: return "System"
        case .recovering: return "Recovering"
        }
    }

    private var statusColor: Color {
        switch model.state.control.phase {
        case .active, .testing: return FanStyle.accent
        case .waiting, .recovering, .suspended: return .orange
        default: return .secondary
        }
    }

    private func temperature(_ reading: Double?) -> String { reading.map { "\(Int($0.rounded()))°C" } ?? "—" }
    private func rpm(_ reading: Double?) -> String { reading.map { Int($0.rounded()).formatted() } ?? "—" }

    private func export() {
        let profile = model.draft
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "\(profile.name).json"
        panel.begin { event in
            if event == .OK, let url = panel.url { model.export(profile, to: url) }
        }
    }
}

private extension Array where Element == FanReading {
    var primaryPair: [FanReading] { Array(prefix(2)) }
}
