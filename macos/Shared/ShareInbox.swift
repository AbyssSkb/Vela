import Darwin
import Foundation

final class ShareInbox {
  let root: URL
  private var leases: [String: Int32] = [:]

  init(root: URL) { self.root = root }

  deinit {
    for fd in leases.values { Darwin.close(fd) }
  }

  private func acquire(stage: String) -> Bool {
    guard leases[stage] == nil else { return false }
    let lock = root.appendingPathComponent(stage).appendingPathComponent(".vela-lease")
    let fd = Darwin.open(lock.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { return false }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      Darwin.close(fd)
      return false
    }
    leases[stage] = fd
    return true
  }

  private func release(stage: String) {
    if let fd = leases.removeValue(forKey: stage) { Darwin.close(fd) }
  }

  static func open() throws -> ShareInbox {
    guard let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir else {
      throw NSError(
        domain: "Vela", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Unable to locate user home"])
    }
    let root = URL(fileURLWithPath: String(cString: dir), isDirectory: true)
      .appendingPathComponent("Library/Application Support/Vela/Shares", isDirectory: true)
    return ShareInbox(root: root)
  }

  func prepare(stage: String) throws -> URL {
    guard UUID(uuidString: stage) != nil else { throw NSError(domain: "Vela", code: 1) }
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
    let directory = root.appendingPathComponent(stage, isDirectory: true)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard acquire(stage: stage) else {
      throw NSError(domain: "Vela", code: 1)
    }
    return directory
  }

  func publish(stage: String, paths: [String], text: String?) throws {
    guard paths.isEmpty != (text == nil) else {
      throw NSError(domain: "Vela", code: 3)
    }
    var value: [String: Any] = ["stage": stage]
    if !paths.isEmpty {
      value["paths"] = paths
    } else if let text {
      value["text"] = text
    }
    let file = root.appendingPathComponent("\(stage).json")
    let data = try JSONSerialization.data(withJSONObject: value)
    _ = try Self.decodeManifest(data, file: file, root: root)
    try data.write(to: file, options: .atomic)
    release(stage: stage)
  }

  func take(now: Date = Date()) throws -> [String: Any]? {
    let entries =
      (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
    reapInterruptedStages(entries: entries, now: now)
    for file in entries.filter({ ["json", "claimed"].contains($0.pathExtension) }).sorted(by: {
      $0.lastPathComponent < $1.lastPathComponent
    }) {
      let stage = file.deletingPathExtension().lastPathComponent
      guard UUID(uuidString: stage) != nil, acquire(stage: stage) else { continue }
      var claimed = false
      defer { if !claimed { release(stage: stage) } }
      let data: Data
      do {
        data = try Data(contentsOf: file)
      } catch {
        NSLog("Vela could not read a queued share manifest")
        continue
      }
      let value: [String: Any]
      do {
        value = try Self.decodeManifest(data, file: file, root: root)
      } catch {
        // Preserve the staged content for recovery without blocking later shares.
        try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("invalid"))
        NSLog("Vela skipped a malformed share manifest")
        continue
      }
      // Rename to a durable claim, retaining the original payload through crashes.
      // The lease prevents re-delivery while its current consumer is alive.
      do {
        if file.pathExtension == "json" {
          try FileManager.default.moveItem(at: file, to: file.deletingPathExtension().appendingPathExtension("claimed"))
        }
        claimed = true
        return value
      } catch {
        NSLog("Vela could not claim a queued share")
      }
    }
    return nil
  }

  private func reapInterruptedStages(entries: [URL], now: Date) {
    let manager = FileManager.default
    for directory in entries {
      let stage = directory.lastPathComponent
      guard UUID(uuidString: stage) != nil,
        let attributes = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
        attributes.isDirectory == true, attributes.isSymbolicLink != true
      else { continue }
      // Only new-format stages have a lease file. Unknown legacy data and
      // quarantined manifests are deliberately not removed.
      let lock = directory.appendingPathComponent(".vela-lease")
      guard let values = try? lock.resourceValues(forKeys: [.creationDateKey]),
        let created = values.creationDate, now.timeIntervalSince(created) >= 24 * 60 * 60,
        acquire(stage: stage)
      else { continue }
      defer { release(stage: stage) }
      guard ["json", "claimed", "json.invalid", "claimed.invalid"].allSatisfy({
        !manager.fileExists(atPath: root.appendingPathComponent("\(stage).\($0)").path)
      }) else { continue }
      do {
        try manager.removeItem(at: directory)
      } catch {
        NSLog("Vela could not remove an interrupted share stage")
      }
    }
  }

  func withdraw(stage: String) {
    guard UUID(uuidString: stage) != nil else { return }
    let manifest = root.appendingPathComponent("\(stage).json")
    // Only remove staged data if the publisher still owns the manifest.
    // If the main app has already taken it, the main app owns its cleanup.
    do {
      try FileManager.default.removeItem(at: manifest)
      cleanup(stage: stage)
    } catch {}
  }

  func cleanup(stage: String) {
    guard UUID(uuidString: stage) != nil else { return }
    defer { release(stage: stage) }
    let claim = root.appendingPathComponent("\(stage).claimed")
    if FileManager.default.fileExists(atPath: claim.path) {
      do {
        try FileManager.default.removeItem(at: claim)
      } catch {
        NSLog("Vela could not remove a completed share claim")
        return
      }
    }
    try? FileManager.default.removeItem(at: root.appendingPathComponent(stage, isDirectory: true))
  }

  static func decodeManifest(_ data: Data, file: URL, root: URL) throws -> [String: Any] {
    guard var value = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let stage = value["stage"] as? String, UUID(uuidString: stage) != nil,
      file.deletingPathExtension().lastPathComponent == stage
    else { throw NSError(domain: "Vela", code: 1) }
    if let encodedPaths = value["paths"] as? String {
      value["paths"] = try JSONDecoder().decode([String].self, from: Data(encodedPaths.utf8))
    }
    if let rawPaths = value["paths"] {
      guard value["text"] == nil else { throw NSError(domain: "Vela", code: 3) }
      let prefix =
        root.appendingPathComponent(stage, isDirectory: true).resolvingSymlinksInPath().path + "/"
      guard let paths = rawPaths as? [String], !paths.isEmpty, paths.count <= 100,
        paths.allSatisfy({
          URL(fileURLWithPath: $0).resolvingSymlinksInPath().path.hasPrefix(prefix)
        })
      else { throw NSError(domain: "Vela", code: 2) }
    } else if value["text"] as? String == nil {
      throw NSError(domain: "Vela", code: 3)
    }
    return value
  }
}
