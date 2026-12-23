import Foundation
import IMessageMaxContract

/// `SMAppService.register()` on an agent that is already registered keeps the
/// definition launchd loaded first, so a plist an update changed takes effect
/// only after an unregister and a register.
public struct RegisteredAgent: Sendable, Equatable {
  public let file: URL
  /// The bundled plist's SHA-256, in hex.
  public let bundledDigest: String

  public init(file: URL, bundledDigest: String) {
    self.file = file
    self.bundledDigest = bundledDigest
  }

  public init(configuration: ServiceConfiguration) {
    self.init(
      file: configuration.tokenFile.deletingLastPathComponent()
        .appendingPathComponent(ServiceDefaults.registeredAgentFileName),
      bundledDigest: configuration.plistDigest)
  }

  /// No record means a build from before the record registered the helper, so
  /// launchd may hold any earlier plist (2.0.0's differs).
  public var isCurrent: Bool {
    guard let data = try? Data(contentsOf: file) else { return false }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      == bundledDigest
  }

  public func save() throws {
    let folder = file.deletingLastPathComponent()
    // The helper makes this folder 0700 on first start; match it.
    try FileManager.default.createDirectory(
      at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try Data("\(bundledDigest)\n".utf8).write(to: file, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
  }

  public func remove() {
    try? FileManager.default.removeItem(at: file)
  }
}
