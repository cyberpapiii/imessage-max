import Darwin
import Foundation
import IMessageMaxContract

/// The helper reads the file as it stops, so a change applies to the running
/// helper.
public struct KeepRunningSetting: Sendable, Equatable {
  public let marker: URL

  public init(marker: URL) { self.marker = marker }

  public init(configuration: ServiceConfiguration) {
    self.init(marker: SettingMarker.url(ServiceDefaults.stayStoppedFileName, configuration))
  }

  public var isOn: Bool { !SettingMarker.exists(marker) }

  public func set(_ on: Bool) throws {
    try SettingMarker.set(marker, present: !on, setting: "Keep running")
  }
}

/// The running helper checks for the file every few seconds, so a change
/// needs no restart.
public struct KeepAwakeSetting: Sendable, Equatable {
  public let marker: URL

  public init(marker: URL) { self.marker = marker }

  public init(configuration: ServiceConfiguration) {
    self.init(marker: SettingMarker.url(ServiceDefaults.keepAwakeFileName, configuration))
  }

  public var isOn: Bool { SettingMarker.exists(marker) }

  public func set(_ on: Bool) throws {
    try SettingMarker.set(marker, present: on, setting: "Keep this Mac awake")
  }
}

enum SettingMarker {
  static func url(_ name: String, _ configuration: ServiceConfiguration) -> URL {
    configuration.tokenFile.deletingLastPathComponent().appendingPathComponent(name)
  }

  static func exists(_ marker: URL) -> Bool {
    var info = stat()
    return lstat(marker.path, &info) == 0
  }

  static func set(_ marker: URL, present: Bool, setting: String) throws {
    if !present {
      guard unlink(marker.path) == 0 || errno == ENOENT else { throw failure(setting, errno) }
      return
    }
    guard !exists(marker) else { return }
    do {
      try makeFolder(of: marker)
    } catch {
      throw CoreError.commandFailed("Could not change \(setting). \(error.localizedDescription)")
    }
    let fd = open(marker.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw failure(setting, errno) }
    close(fd)
  }

  /// The helper makes this folder 0700 on first start; match it.
  static func makeFolder(of file: URL) throws {
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
  }

  private static func failure(_ setting: String, _ code: Int32) -> CoreError {
    .commandFailed("Could not change \(setting). \(String(cString: strerror(code))).")
  }
}
