import FanCore
import Foundation

@MainActor
enum ProfileWorkflowChecks {
    static func run(in directory: URL) throws {
        let scratch = directory.appendingPathComponent("profile-check-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let preferences = scratch.appendingPathComponent("profiles.json")
        let exported = scratch.appendingPathComponent("curve.json")
        let editor = AppModel(demo: false, observe: false, profilesFile: preferences)
        let original = editor.draft.id
        editor.create(copying: true)
        let edited = editor.draft.id
        try require(original != edited && editor.profiles.count == 4, "Duplicate must create a distinct profile.")

        editor.rename(to: "Release check curve")
        editor.draft.linked = false
        editor.draft.left.points[0].temperature = 39
        editor.draft.right.fixedRPM = 2700
        editor.select(original)
        editor.select(edited)
        try require(editor.isDirty && editor.draft.left.points[0].temperature == 39,
                    "Switching profiles must preserve unsaved edits.")
        editor.save()
        try require(!editor.isDirty && editor.message == nil, "Valid edits must save.")

        let reopened = AppModel(demo: false, observe: false, profilesFile: preferences)
        reopened.select(edited)
        try require(reopened.draft.name == "Release check curve" &&
                    reopened.draft.left.points[0].temperature == 39 &&
                    reopened.draft.right.fixedRPM == 2700,
                    "Saved settings must survive a new app model.")

        reopened.export(reopened.draft, to: exported)
        reopened.importProfile(from: exported)
        try require(reopened.message == nil && reopened.profiles.count == 5 &&
                    reopened.draft.id != edited && reopened.draft.name != "Release check curve" &&
                    reopened.draft.right == editor.draft.right,
                    "Import must preserve fan settings and create a distinct profile.")

        let imported = reopened.draft.id
        reopened.delete()
        let afterDeletion = AppModel(demo: false, observe: false, profilesFile: preferences)
        try require(afterDeletion.profiles.count == 4 && !afterDeletion.profiles.contains { $0.id == imported },
                    "Deleted profiles must stay deleted after reopening.")

        try Data("invalid".utf8).write(to: exported)
        reopened.importProfile(from: exported)
        try require(reopened.message != nil && reopened.profiles.count == 4,
                    "An invalid import must leave saved profiles intact.")
        print("PASS create, duplicate, rename, edit, save, reopen, export, import, and delete profiles")
    }

    private static func require(_ result: Bool, _ message: String) throws {
        if !result { throw ProfileError.invalid(message) }
    }
}
