import Cocoa
import CryptoKit
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private let workspaceChannelName = "ai.leaf.vision/workspace"
  private var instanceProfileId = "default"
  private var instanceProfileName = "Default"
  private var launchWorkspacePath: String?
  private var webContainerId: String?
  private var webStorageIsolationSupported = false
  private var activeWorkspaceURLs: [String: URL] = [:]

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    configureInstanceProfile()
    if instanceProfileId != "default" {
      self.title = "Vision — \(instanceProfileName)"
    }

    let workspaceChannel = FlutterMethodChannel(
      name: workspaceChannelName,
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    workspaceChannel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterError(code: "unavailable", message: "Vision window is unavailable.", details: nil))
        return
      }
      switch call.method {
      case "getInstanceConfig":
        var configuration: [String: Any] = [
          "profileId": self.instanceProfileId,
          "profileName": self.instanceProfileName,
        ]
        configuration["webContainerId"] = self.webContainerId
        configuration["launchWorkspacePath"] = self.launchWorkspacePath
        configuration["webStorageIsolationSupported"] = self.webStorageIsolationSupported
        configuration["nativeWorkspaceSupported"] = true
        result(configuration)
      case "chooseWorkspace":
        self.chooseWorkspace(arguments: call.arguments, result: result)
      case "restoreWorkspace":
        self.restoreWorkspace(arguments: call.arguments, result: result)
      case "clearWorkspace":
        self.clearWorkspace(arguments: call.arguments, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    RegisterGeneratedPlugins(registry: flutterViewController)
    super.awakeFromNib()
  }

  private func configureInstanceProfile() {
    let arguments = ProcessInfo.processInfo.arguments
    let explicitProfile = argumentValue(named: "--profile", in: arguments)
    launchWorkspacePath = argumentValue(named: "--workspace", in: arguments)

    if let explicitProfile = explicitProfile, !explicitProfile.isEmpty {
      instanceProfileName = explicitProfile
      instanceProfileId = Self.safeIdentifier(explicitProfile)
    } else if let path = launchWorkspacePath, !path.isEmpty {
      let standardizedPath = URL(fileURLWithPath: path).standardizedFileURL.path
      let digest = SHA256.hash(data: Data(standardizedPath.utf8))
      let suffix = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
      instanceProfileId = "workspace-\(suffix)"
      instanceProfileName = URL(fileURLWithPath: standardizedPath).lastPathComponent
    }

    // Keep the original default WebKit store for existing installations.
    // Named profiles receive a stable persistent WKWebsiteDataStore on macOS 14+.
    webStorageIsolationSupported = ProcessInfo.processInfo.isOperatingSystemAtLeast(
      OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0)
    )
    guard instanceProfileId != "default", webStorageIsolationSupported else {
      webContainerId = nil
      return
    }
    let key = "vision.instance.\(instanceProfileId).webkitContainerId"
    let defaults = UserDefaults.standard
    if let existing = defaults.string(forKey: key), UUID(uuidString: existing) != nil {
      webContainerId = existing
    } else {
      // Derive the first identifier deterministically so two processes
      // launched simultaneously with the same profile cannot race and create
      // separate WebKit stores for what is meant to be one shared profile.
      let generated = Self.stableWebContainerIdentifier(for: instanceProfileId)
      defaults.set(generated, forKey: key)
      defaults.synchronize()
      webContainerId = generated
    }
  }

  private static func stableWebContainerIdentifier(for profileId: String) -> String {
    var bytes = Array(SHA256.hash(data: Data(("vision-web-profile:\(profileId)").utf8)).prefix(16))
    bytes[6] = (bytes[6] & 0x0f) | 0x50
    bytes[8] = (bytes[8] & 0x3f) | 0x80
    let hex = bytes.map { String(format: "%02x", $0) }.joined()
    let parts = [
      String(hex.prefix(8)),
      String(hex.dropFirst(8).prefix(4)),
      String(hex.dropFirst(12).prefix(4)),
      String(hex.dropFirst(16).prefix(4)),
      String(hex.suffix(12)),
    ]
    return parts.joined(separator: "-").uppercased()
  }

  private func argumentValue(named name: String, in arguments: [String]) -> String? {
    if let equalsArgument = arguments.first(where: { $0.hasPrefix(name + "=") }) {
      return String(equalsArgument.dropFirst(name.count + 1))
    }
    guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else {
      return nil
    }
    return arguments[index + 1]
  }

  private static func safeIdentifier(_ value: String) -> String {
    let lowered = value.lowercased()
    let mapped = lowered.map { character -> Character in
      if character.isLetter || character.isNumber || character == "-" || character == "_" {
        return character
      }
      return "-"
    }
    let collapsed = String(mapped).split(separator: "-").joined(separator: "-")
    let trimmed = String(collapsed.prefix(48)).trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
    return trimmed.isEmpty ? "profile" : trimmed
  }

  private func bookmarkKey(for tabId: String) -> String {
    "vision.instance.\(instanceProfileId).tab.\(tabId).workspaceBookmark"
  }

  private func chooseWorkspace(arguments: Any?, result: @escaping FlutterResult) {
    let values = arguments as? [String: Any] ?? [:]
    guard let tabId = values["tabId"] as? String,
          tabId.range(of: #"^tab-[0-9]+$"#, options: .regularExpression) != nil else {
      result(FlutterError(code: "invalid_tab", message: "A valid tab identifier is required.", details: nil))
      return
    }

    let panel = NSOpenPanel()
    panel.title = "Choose Workspace for This Tab"
    panel.message = "Vision will remember this folder for the selected browser tab."
    panel.prompt = "Use Workspace"
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = false
    panel.allowsMultipleSelection = false
    if let initialPath = values["initialPath"] as? String {
      let initialURL = URL(fileURLWithPath: initialPath).standardizedFileURL
      if FileManager.default.fileExists(atPath: initialURL.path) {
        panel.directoryURL = initialURL
      }
    }

    panel.beginSheetModal(for: self) { [weak self] response in
      guard let self = self else {
        result(FlutterError(code: "unavailable", message: "Vision window is unavailable.", details: nil))
        return
      }
      guard response == .OK, let selectedURL = panel.url else {
        result(nil)
        return
      }
      do {
        let bookmark = try selectedURL.bookmarkData(
          options: [.withSecurityScope],
          includingResourceValuesForKeys: nil,
          relativeTo: nil
        )
        let key = self.bookmarkKey(for: tabId)
        if let previous = self.activeWorkspaceURLs.removeValue(forKey: key) {
          previous.stopAccessingSecurityScopedResource()
        }
        guard selectedURL.startAccessingSecurityScopedResource() else {
          result(FlutterError(code: "workspace_access_denied", message: "macOS did not grant access to the selected folder.", details: nil))
          return
        }
        self.activeWorkspaceURLs[key] = selectedURL
        UserDefaults.standard.set(bookmark, forKey: key)
        result(["path": selectedURL.standardizedFileURL.path])
      } catch {
        result(FlutterError(code: "workspace_bookmark_failed", message: error.localizedDescription, details: nil))
      }
    }
  }

  private func restoreWorkspace(arguments: Any?, result: FlutterResult) {
    let values = arguments as? [String: Any] ?? [:]
    guard let tabId = values["tabId"] as? String else {
      result(FlutterError(code: "invalid_tab", message: "A tab identifier is required.", details: nil))
      return
    }
    let key = bookmarkKey(for: tabId)
    guard let bookmark = UserDefaults.standard.data(forKey: key) else {
      result(nil)
      return
    }

    do {
      var stale = false
      let url = try URL(
        resolvingBookmarkData: bookmark,
        options: [.withSecurityScope, .withoutUI],
        relativeTo: nil,
        bookmarkDataIsStale: &stale
      )
      if !url.startAccessingSecurityScopedResource() {
        result(nil)
        return
      }
      if let previous = activeWorkspaceURLs.updateValue(url, forKey: key) {
        previous.stopAccessingSecurityScopedResource()
      }
      if stale {
        let refreshed = try url.bookmarkData(
          options: [.withSecurityScope],
          includingResourceValuesForKeys: nil,
          relativeTo: nil
        )
        UserDefaults.standard.set(refreshed, forKey: key)
      }
      result(["path": url.standardizedFileURL.path])
    } catch {
      result(FlutterError(code: "workspace_restore_failed", message: error.localizedDescription, details: nil))
    }
  }

  private func clearWorkspace(arguments: Any?, result: FlutterResult) {
    let values = arguments as? [String: Any] ?? [:]
    guard let tabId = values["tabId"] as? String else {
      result(FlutterError(code: "invalid_tab", message: "A tab identifier is required.", details: nil))
      return
    }
    let key = bookmarkKey(for: tabId)
    if let previous = activeWorkspaceURLs.removeValue(forKey: key) {
      previous.stopAccessingSecurityScopedResource()
    }
    UserDefaults.standard.removeObject(forKey: key)
    result(true)
  }
}
