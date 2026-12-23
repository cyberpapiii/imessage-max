import Foundation
import IMessageMaxContract
import Testing

@testable import MaxCore

@Suite struct KeepRunningSettingTests {
  private let home = FileManager.default.temporaryDirectory
    .appendingPathComponent("keep-running-\(UUID().uuidString)")

  @Test func theFileSitsBesideTheTokenTheHelperReads() throws {
    let standard = KeepRunningSetting(configuration: try configuration(home: home))
    #expect(
      standard.marker
        == home.appendingPathComponent(ServiceDefaults.tokenPath).deletingLastPathComponent()
        .appendingPathComponent(ServiceDefaults.stayStoppedFileName))

    let variant = KeepRunningSetting(
      configuration: try configuration(extraArguments: ["--token-file", "/tmp/imax-test/token"], home: home))
    #expect(variant.marker.path == "/tmp/imax-test/\(ServiceDefaults.stayStoppedFileName)")
  }

  @Test func onByDefaultAndOffOnlyWhileTheFileExists() throws {
    defer { try? FileManager.default.removeItem(at: home) }
    let setting = KeepRunningSetting(configuration: try configuration(home: home))
    #expect(setting.isOn)

    // The helper has not made its folder yet: turning off makes it 0700.
    try setting.set(false)
    #expect(!setting.isOn)
    let folder = try FileManager.default.attributesOfItem(
      atPath: setting.marker.deletingLastPathComponent().path)
    #expect((folder[.posixPermissions] as? Int) == 0o700)
    let file = try FileManager.default.attributesOfItem(atPath: setting.marker.path)
    #expect((file[.posixPermissions] as? Int) == 0o600)

    try setting.set(false)
    #expect(!setting.isOn)
    try setting.set(true)
    #expect(setting.isOn)
    #expect(!FileManager.default.fileExists(atPath: setting.marker.path))
    try setting.set(true)
    #expect(setting.isOn)
  }

  @Test func keepAwakeIsOffByDefaultAndOnOnlyWhileItsFileExists() throws {
    defer { try? FileManager.default.removeItem(at: home) }
    let config = try configuration(home: home)
    let setting = KeepAwakeSetting(configuration: config)
    #expect(
      setting.marker
        == KeepRunningSetting(configuration: config).marker.deletingLastPathComponent()
        .appendingPathComponent(ServiceDefaults.keepAwakeFileName))
    #expect(!setting.isOn)

    try setting.set(true)
    #expect(setting.isOn)
    let folder = try FileManager.default.attributesOfItem(
      atPath: setting.marker.deletingLastPathComponent().path)
    #expect((folder[.posixPermissions] as? Int) == 0o700)
    let file = try FileManager.default.attributesOfItem(atPath: setting.marker.path)
    #expect((file[.posixPermissions] as? Int) == 0o600)
    // The two settings are separate files.
    #expect(KeepRunningSetting(configuration: config).isOn)

    try setting.set(true)
    try setting.set(false)
    #expect(!setting.isOn)
    try setting.set(false)
    #expect(!FileManager.default.fileExists(atPath: setting.marker.path))
  }
}
