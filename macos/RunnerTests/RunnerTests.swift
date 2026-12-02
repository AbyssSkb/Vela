import Carbon
import Cocoa
import FlutterMacOS
import XCTest

@testable import Vela

class RunnerTests: XCTestCase {

  @MainActor
  func testSettingsShortcutReopensTheClosedMainWindow() throws {
    let menu = try XCTUnwrap(NSApp.mainMenu)
    let window = try XCTUnwrap(NSApp.windows.compactMap { $0 as? MainFlutterWindow }.first)
    let wasVisible = window.isVisible
    defer { if !wasVisible { window.hideWindow() } }
    window.performClose(nil)
    XCTAssertFalse(window.isVisible)
    let shortcut = try XCTUnwrap(NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
      windowNumber: 0, context: nil, characters: ",", charactersIgnoringModifiers: ",",
      isARepeat: false, keyCode: 43))
    XCTAssertTrue(menu.performKeyEquivalent(with: shortcut))
    XCTAssertTrue(window.isVisible)
  }

  func testIdleStatusMenuStartsWithActions() {
    let app = AppDelegate()
    app.setMenuLanguage("en")
    let menu = NSMenu()

    app.menuNeedsUpdate(menu)

    XCTAssertEqual(menu.items.map(\.title), ["Send files…", "Open received folder", "Open Vela", "Quit Vela"])
    XCTAssertTrue(menu.items.allSatisfy(\.isEnabled))
  }

  func testPairedDevicesAppearUnderRequestsAndClearOnNodeRestart() {
    let app = AppDelegate()
    app.setMenuLanguage("en")
    let menu = NSMenu()
    app.menuWillOpen(menu)
    app.setMenuDevices([
      ["name": "Phone", "presence": "reachable", "label": "Reachable"],
      ["name": "Tablet", "presence": "unavailable", "label": "Temporarily unreachable"],
      ["name": "Laptop", "presence": "unknown", "label": "Checking"],
    ])
    XCTAssertEqual(Array(menu.items.prefix(3).map(\.title)), ["Phone", "Tablet", "Laptop"])
    XCTAssertEqual(menu.items.first?.view?.accessibilityLabel(), "Phone, Reachable")
    XCTAssertTrue(menu.items.prefix(3).allSatisfy { $0.view != nil && $0.action == nil })
    XCTAssertTrue(menu.items[3].isSeparatorItem)
    app.setMenuOffer(["id": "request", "title": "Incoming file"]) { _, _ in }
    app.menuNeedsUpdate(menu)
    XCTAssertEqual(menu.items.first?.title, "Incoming file")
    app.menuDidClose(menu)
    app.setIncoming(false)
    app.setNodeStatus("starting")
    app.menuNeedsUpdate(menu)
    XCTAssertEqual(menu.items.first?.title, "Send files…")
  }

  func testFileTargetMenuShowsTheFileAndOffersPairedDevices() {
    let app = AppDelegate()
    app.setMenuLanguage("en")
    let url = URL(fileURLWithPath: "/tmp/Report.pdf")
    let files = [["path": url.path]]
    let empty = app.menuTargets(for: [url], files: files)
    XCTAssertEqual(empty.items.last?.title, "Add a device…")
    let pending = empty.items.last?.representedObject as? MenuFileSelection
    XCTAssertNil(pending?.peer)
    XCTAssertEqual(pending?.files.first?["path"] as? String, url.path)
    app.setMenuDevices([["id": "phone", "name": "Phone", "label": "Reachable"]])
    let menu = app.menuTargets(for: [url], files: files)
    XCTAssertEqual(menu.items.map(\.title), ["Send “Report.pdf” to", "Phone"])
    XCTAssertNotNil(menu.items.first?.view)
    XCTAssertFalse(menu.items[0].isEnabled)
    XCTAssertNotNil(menu.items.last?.action)
    XCTAssertEqual((menu.items.last?.representedObject as? MenuFileSelection)?.peer, "phone")
  }

  func testDropTargetsShowBatchCountAndAccessibleDevicePresence() {
    let app = AppDelegate()
    app.setMenuLanguage("zh")
    let urls = (1...3).map { URL(fileURLWithPath: "/tmp/Report\($0).pdf") }
    app.setMenuDevices([[
      "id": "phone", "name": "手机", "presence": "unavailable", "label": "暂时无法连接",
    ]])
    let menu = app.menuTargets(for: urls, files: urls.map { ["path": $0.path] }, showPresence: true)
    XCTAssertEqual(menu.items.map(\.title), ["发送 3 个文件到", "手机"])
    XCTAssertEqual(menu.items[1].toolTip, "手机, 暂时无法连接")
    XCTAssertNotNil(menu.items[1].image)
    XCTAssertTrue(menu.items[1].isEnabled)
  }

  func testReceivedItemsOfferOpenAndCopyWithNativeClipboardTypes() throws {
    let app = AppDelegate()
    app.setMenuLanguage("en")
    let menu = NSMenu()
    let board = NSPasteboard(name: NSPasteboard.Name(UUID().uuidString))
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer {
      try? FileManager.default.removeItem(at: directory)
      board.releaseGlobally()
    }

    let text = directory.appendingPathComponent("Message.txt")
    try "https://example.com\n".write(to: text, atomically: true, encoding: .utf8)
    let pdf = directory.appendingPathComponent("Report.pdf")
    try Data().write(to: pdf)
    let image = directory.appendingPathComponent("Screenshot.tiff")
    let bitmap = try XCTUnwrap(NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8,
      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
      bytesPerRow: 8, bitsPerPixel: 32))
    try XCTUnwrap(bitmap.tiffRepresentation).write(to: image)

    for (files, isText, type) in [
      ([text], true, NSPasteboard.PasteboardType.string),
      ([image], false, .tiff),
      ([pdf], false, .fileURL),
      ([image, pdf], false, .fileURL),
    ] {
      app.recordMenuReceipt(["title": "Newest receipt", "paths": files.map(\.path), "isText": isText],
                            inBackground: true)
      app.menuNeedsUpdate(menu)
      XCTAssertEqual(Array(menu.items.prefix(3).map(\.title)), ["Newest receipt", "Open", "Copy"])
      XCTAssertNotNil(menu.items.first?.view)
      XCTAssertTrue(menu.items[1].isEnabled && menu.items[2].isEnabled)
      XCTAssertNotNil(menu.items[1].image)
      XCTAssertNotNil(menu.items[2].image)
      XCTAssertTrue(app.copyCurrentReceipt(to: board))
      XCTAssertTrue(board.types?.contains(type) == true)
      if isText { XCTAssertEqual(board.string(forType: .string), "https://example.com\n") }
      if type == .fileURL { XCTAssertEqual(board.pasteboardItems?.count, files.count) }
    }
  }

  func testMenuOfferOnlyDecidesTheCurrentRequestOnce() throws {
    let app = AppDelegate()
    let menu = NSMenu()
    var decisions: [String] = []
    app.setMenuOffer(["id": "old"]) { _, _ in XCTFail("Decided a stale request") }
    app.menuNeedsUpdate(menu)
    let stale = try XCTUnwrap(menu.items.first { $0.representedObject as? String == "old" && $0.tag == 1 })
    app.setMenuOffer(["id": "current"]) { id, accepted in
      if accepted { decisions.append(id) }
    }
    app.menuNeedsUpdate(menu)
    let accept = try XCTUnwrap(menu.items.first { $0.representedObject as? String == "current" && $0.tag == 1 })
    XCTAssertTrue(accept.isEnabled)
    XCTAssertFalse(menu.items[0].isEnabled)
    for item in [stale, accept, accept] {
      let action = try XCTUnwrap(item.action)
      XCTAssertTrue(NSApplication.shared.sendAction(action, to: app, from: item))
    }
    XCTAssertEqual(decisions, ["current"])
  }

  func testMenuStatusPrioritizesNotificationsAndRestoresNodeState() {
    let app = AppDelegate()
    XCTAssertEqual(app.menuStatus, "starting")
    XCTAssertEqual(app.menuStatusColor, .systemGray)
    app.setNodeStatus("ready")
    XCTAssertEqual(app.menuStatusColor, .systemGreen)
    app.setTransferring(true)
    XCTAssertEqual(app.menuStatus, "transferring")
    XCTAssertEqual(app.menuStatusColor, .systemBlue)
    app.setIncoming(true)
    XCTAssertEqual(app.menuStatus, "notification")
    XCTAssertEqual(app.menuStatusColor, .systemOrange)
    app.setNodeStatus("failed")
    app.setIncoming(false)
    XCTAssertEqual(app.menuStatus, "transferring")
    app.setTransferring(false)
    XCTAssertEqual(app.menuStatus, "failed")
    XCTAssertEqual(app.menuStatusColor, .systemRed)
    app.setNodeStatus("unexpected")
    XCTAssertEqual(app.menuStatus, "failed")
  }

  func testBackgroundActivityStartsOnceAndStops() {
    let app = AppDelegate()
    defer { app.setBackgroundActive(false) }
    XCTAssertFalse(app.backgroundActive)
    app.setBackgroundActive(true)
    app.setBackgroundActive(true)
    XCTAssertTrue(app.backgroundActive)
    app.setBackgroundActive(false)
    app.setBackgroundActive(false)
    XCTAssertFalse(app.backgroundActive)
  }

  func testBackgroundCompletionLastsUntilTheWindowOpensOrAnotherTransferStarts() {
    let app = AppDelegate()
    app.setNodeStatus("ready")
    app.setTransferring(true)
    app.finishTransfer(inBackground: true)
    XCTAssertEqual(app.menuStatus, "completed")
    XCTAssertEqual(app.menuStatusColor, .systemPurple)
    app.clearTransferCompletion()
    XCTAssertEqual(app.menuStatus, "ready")
    app.finishTransfer(inBackground: true)
    app.setTransferring(true)
    XCTAssertEqual(app.menuStatus, "transferring")
    app.finishTransfer(inBackground: false)
    XCTAssertEqual(app.menuStatus, "ready")
  }

  func testOnlyLoginLaunchEventIsRecognized() {
    let event = NSAppleEventDescriptor(
      eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication),
      targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
      transactionID: AETransactionID(kAnyTransactionID))
    XCTAssertFalse(AppDelegate.isLoginLaunch(nil))
    XCTAssertFalse(AppDelegate.isLoginLaunch(event))
    event.setParam(
      NSAppleEventDescriptor(enumCode: keyAELaunchedAsLogInItem), forKeyword: keyAEPropData)
    XCTAssertTrue(AppDelegate.isLoginLaunch(event))
  }

  func testShareManifestReturnsNativePathsForCurrentAndLegacyManifests() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("VelaShares")
    let stage = UUID().uuidString
    let manifest = root.appendingPathComponent("\(stage).json")
    let paths = [root.appendingPathComponent("\(stage)/file.txt").path]
    let encodedPaths = String(decoding: try JSONEncoder().encode(paths), as: UTF8.self)
    for storedPaths: Any in [paths, encodedPaths] {
      let data = try JSONSerialization.data(withJSONObject: ["stage": stage, "paths": storedPaths])
      let decoded = try ShareInbox.decodeManifest(data, file: manifest, root: root)
      XCTAssertEqual(decoded["paths"] as? [String], paths)
    }

    let text = try JSONSerialization.data(withJSONObject: ["stage": stage, "text": "Hello"])
    XCTAssertEqual(
      try ShareInbox.decodeManifest(text, file: manifest, root: root)["text"] as? String,
      "Hello")
  }

  func testShareManifestRejectsInvalidPathsInCurrentAndLegacyManifests() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("VelaShares")
    let stage = UUID().uuidString
    let manifest = root.appendingPathComponent("\(stage).json")
    let outsidePaths = [root.appendingPathComponent("other/file.txt").path]
    let encodedOutsidePaths = String(decoding: try JSONEncoder().encode(outsidePaths), as: UTF8.self)
    for paths: Any in [outsidePaths, encodedOutsidePaths, "not json"] {
      let data = try JSONSerialization.data(withJSONObject: ["stage": stage, "paths": paths])
      XCTAssertThrowsError(try ShareInbox.decodeManifest(data, file: manifest, root: root))
    }
    let wrongStage = try JSONSerialization.data(
      withJSONObject: ["stage": UUID().uuidString, "text": "Hello"])
    XCTAssertThrowsError(
      try ShareInbox.decodeManifest(wrongStage, file: manifest, root: root))
  }

  func testShareManifestRejectsEmptyOversizedAndEscapingPaths() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("VelaShares")
    let stage = UUID().uuidString
    let manifest = root.appendingPathComponent("\(stage).json")
    let path = root.appendingPathComponent("\(stage)/file.txt").path
    for paths in [
      [String](), Array(repeating: path, count: 101),
      [root.appendingPathComponent("\(stage)/../outside.txt").path],
      [root.appendingPathComponent(stage).path],
    ] {
      let data = try JSONSerialization.data(withJSONObject: ["stage": stage, "paths": paths])
      XCTAssertThrowsError(try ShareInbox.decodeManifest(data, file: manifest, root: root))
    }
    let data = try JSONSerialization.data(
      withJSONObject: ["stage": stage, "paths": Array(repeating: path, count: 100)])
    XCTAssertEqual(
      try ShareInbox.decodeManifest(data, file: manifest, root: root)["paths"] as? [String],
      Array(repeating: path, count: 100))
  }

  func testMalformedShareDoesNotBlockLaterValidShare() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let inbox = ShareInbox(root: root)
    let stages = [UUID().uuidString, UUID().uuidString].sorted()
    let malformedStage = stages[0]
    let goodStage = stages[1]
    let malformed = root.appendingPathComponent("\(malformedStage).json")
    let staged = try ShareInbox(root: root).prepare(stage: malformedStage)
    let file = staged.appendingPathComponent("content")
    try Data("saved".utf8).write(to: file)
    try Data("invalid JSON".utf8).write(to: malformed)
    _ = try inbox.prepare(stage: goodStage)
    try inbox.publish(stage: goodStage, paths: [], text: "Hello")

    let taken = try inbox.take()
    XCTAssertEqual(taken?["stage"] as? String, goodStage)
    XCTAssertEqual(taken?["text"] as? String, "Hello")
    XCTAssertNil(try inbox.take())
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: malformed.appendingPathExtension("invalid").path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
  }

  func testWithdrawRemovesUnclaimedShareButPreservesClaimedStage() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let inbox = ShareInbox(root: root)
    let withdrawn = UUID().uuidString
    let first = try inbox.prepare(stage: withdrawn)
    try inbox.publish(stage: withdrawn, paths: [], text: "withdrawn")
    inbox.withdraw(stage: withdrawn)
    XCTAssertNil(try inbox.take())
    XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))

    let consumed = UUID().uuidString
    let second = try inbox.prepare(stage: consumed)
    let file = second.appendingPathComponent("content")
    try Data("saved".utf8).write(to: file)
    try inbox.publish(stage: consumed, paths: [file.path], text: nil)
    XCTAssertEqual(try inbox.take()?["stage"] as? String, consumed)
    inbox.withdraw(stage: consumed)
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    inbox.cleanup(stage: consumed)
    XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
  }

  func testClaimedShareRecoversAcrossConsumersButNotWhileLeased() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let producer = ShareInbox(root: root)
    let stage = UUID().uuidString
    let directory = try producer.prepare(stage: stage)
    let file = directory.appendingPathComponent("content")
    try Data("still pending".utf8).write(to: file)
    try producer.publish(stage: stage, paths: [file.path], text: nil)
    var first: ShareInbox? = ShareInbox(root: root)
    let second = ShareInbox(root: root)
    XCTAssertEqual(try first?.take()?["paths"] as? [String], [file.path])
    XCTAssertNil(try first?.take())
    XCTAssertNil(try second.take())
    first = nil
    XCTAssertEqual(try second.take()?["paths"] as? [String], [file.path])
    XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "still pending")
    second.cleanup(stage: stage)
    XCTAssertNil(try ShareInbox(root: root).take())
    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
  }

  func testInterruptedStagesAreReapedOnlyWhenUnleasedAndUnreferenced() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let consumer = ShareInbox(root: root)
    let producer = ShareInbox(root: root)
    let active = try producer.prepare(stage: UUID().uuidString)
    let abandoned = try ShareInbox(root: root).prepare(stage: UUID().uuidString)
    let legacy = root.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: false)
    let future = Date().addingTimeInterval(25 * 60 * 60)
    XCTAssertNil(try consumer.take(now: future))
    XCTAssertTrue(FileManager.default.fileExists(atPath: active.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))
  }

  func testMixedShareIsRejectedInsteadOfSilentlyDroppingText() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let inbox = ShareInbox(root: root)
    let stage = UUID().uuidString
    let directory = try inbox.prepare(stage: stage)
    let file = directory.appendingPathComponent("content")
    try Data("file".utf8).write(to: file)
    XCTAssertThrowsError(try inbox.publish(stage: stage, paths: [file.path], text: "also text"))
    XCTAssertNil(try inbox.take())
    inbox.cleanup(stage: stage)
  }

  func testSelectedReceiveBookmarkFollowsMoveAndRefreshesStaleData() throws {
    let suite = "VelaReceiveDirectoryTest-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let original = URL(fileURLWithPath: "/original")
    let relocated = URL(fileURLWithPath: "/relocated")
    let previous = URL(fileURLWithPath: "/previous")
    let old = Data([1]), refreshed = Data([2]), historical = Data([3])
    var started: [URL] = []
    var stopped: [URL] = []
    var operations = ReceiveDirectoryAccess.BookmarkOperations()
    operations.resolve = { data in
      if data == old { return (original, false) }
      return (previous, false)
    }
    operations.create = { url in url == original ? old : refreshed }
    operations.start = { started.append($0); return true }
    operations.stop = { stopped.append($0) }
    defaults.set([historical], forKey: "vela_save_directory_bookmarks")
    do {
      let access = ReceiveDirectoryAccess(defaults: defaults, operations: operations)
      try access.select(original)
      XCTAssertEqual(try access.currentDirectory(), original)
    }
    operations.resolve = { data in
      if data == old { return (relocated, true) }
      if data == refreshed { return (relocated, false) }
      return (previous, false)
    }
    do {
      let access = ReceiveDirectoryAccess(defaults: defaults, operations: operations)
      XCTAssertEqual(try access.currentDirectory(), relocated)
      XCTAssertEqual(defaults.array(forKey: "vela_save_directory_bookmarks") as? [Data],
                     [historical, refreshed])
      XCTAssertEqual(defaults.data(forKey: "vela_save_directory_active_bookmark"), refreshed)
      access.reset()
      XCTAssertEqual(try access.location()["isDefault"] as? Bool, true)
    }
    XCTAssertEqual(started, stopped)
  }

  func testUnresolvedLegacyReceiveBookmarkDoesNotSelectAnotherDirectory() throws {
    let suite = "VelaReceiveDirectoryTest-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let old = Data([1])
    defaults.set([old], forKey: "vela_save_directory_bookmarks")
    defaults.set("/original", forKey: "vela_save_directory")
    var operations = ReceiveDirectoryAccess.BookmarkOperations()
    operations.resolve = { _ in (URL(fileURLWithPath: "/different"), false) }
    operations.start = { _ in true }
    operations.stop = { _ in }
    let access = ReceiveDirectoryAccess(defaults: defaults, operations: operations)
    XCTAssertThrowsError(try access.currentDirectory())
    XCTAssertEqual(defaults.array(forKey: "vela_save_directory_bookmarks") as? [Data], [old])
  }

}
