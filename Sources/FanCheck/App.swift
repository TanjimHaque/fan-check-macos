import AppKit
import FanCore
import SwiftUI

private struct MenuControls: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var model: AppModel

    var body: some View {
        Button("Open Fan Check") {
            openWindow(id: "dashboard")
            NSApp.activate(ignoringOtherApps: true)
        }
        Divider()
        Button("Use macOS control") { model.selectMode(.system) }
            .disabled(!model.canReturnToSystem)
        Menu("Apply profile") {
            ForEach(model.profiles) { profile in
                Button(profile.name) { model.applyFromMenu(profile) }
            }
        }
        .disabled(!model.canApply)
        Divider()
        Text(status)
        Button("Quit Fan Check") { NSApp.terminate(nil) }
    }

    private var status: String {
        if let name = model.state.control.profileName { return "\(name) · \(model.state.control.mode.title)" }
        return model.state.control.detail
    }
}

private struct FanCheckApplication: App {
    @StateObject private var model = AppModel(demo: CommandLine.arguments.contains("--demo"))

    var body: some Scene {
        Window("Fan Check", id: "dashboard") {
            Dashboard(model: model)
        }
        .defaultSize(width: 760, height: 625)
        .windowResizability(.contentMinSize)

        MenuBarExtra("Fan Check", systemImage: "fan") {
            MenuControls(model: model)
        }
    }
}

@main
enum FanCheckMain {
    @MainActor
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.count == 3, arguments[1] == "--check-profile-workflows" {
            do {
                try ProfileWorkflowChecks.run(in: URL(fileURLWithPath: arguments[2], isDirectory: true))
            } catch {
                fputs("Profile workflow check failed: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        } else if arguments.count == 3, arguments[1] == "--render-screenshots" {
            NSApplication.shared.setActivationPolicy(.prohibited)
            do { try renderScreenshots(to: URL(fileURLWithPath: arguments[2], isDirectory: true)) }
            catch {
                fputs("Could not render screenshots: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        } else {
            FanCheckApplication.main()
        }
    }

    @MainActor
    private static func renderScreenshots(to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (scheme, appearance, name) in [
            (ColorScheme.light, NSAppearance.Name.aqua, "fan-check-light.png"),
            (ColorScheme.dark, NSAppearance.Name.darkAqua, "fan-check-dark.png")
        ] {
            let model = AppModel(demo: true, observe: false)
            let view = Dashboard(model: model)
                .frame(width: 760, height: 625)
                .environment(\.colorScheme, scheme)
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: appearance)
            host.frame = NSRect(x: 0, y: 0, width: 760, height: 625)
            host.layoutSubtreeIfNeeded()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                throw CocoaError(.fileWriteUnknown)
            }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try png.write(to: directory.appendingPathComponent(name), options: .atomic)
        }
    }
}
