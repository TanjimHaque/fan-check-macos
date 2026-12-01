import Foundation

public enum FanCheckService {
    public static let serviceName = "io.fancheck.macos.controller"
    public static let appID = "io.fancheck.macos"
    public static let helperID = "io.fancheck.macos.helper"
    public static let support = URL(fileURLWithPath: "/Library/Application Support/Fan Check", isDirectory: true)
    public static let identityFile = support.appendingPathComponent("Identity.plist")
    public static let journalFile = support.appendingPathComponent("Recovery.pending")

    public struct Identity: Decodable {
        public var appHash: String
        public var helperHash: String
    }

    public static func identity() -> Identity? {
        // The installer only writes to this root-owned directory.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: identityFile.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              attributes[.ownerAccountID] as? Int == 0,
              let permissions = attributes[.posixPermissions] as? Int, permissions & 0o022 == 0,
              let data = try? Data(contentsOf: identityFile), data.count <= 4096,
              let identity = try? PropertyListDecoder().decode(Identity.self, from: data),
              validHash(identity.appHash), validHash(identity.helperHash) else { return nil }
        return identity
    }

    private static func validHash(_ hash: String) -> Bool {
        hash.utf8.count == 40 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    public static func requirement(identifier: String, hash: String) -> String {
        "identifier \"\(identifier)\" and cdhash H\"\(hash)\""
    }
}

@objc public protocol FanCheckXPC {
    func request(_ data: NSData, withReply reply: @escaping (NSData) -> Void)
}
