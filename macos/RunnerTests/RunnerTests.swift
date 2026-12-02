import Carbon
import Cocoa
import FlutterMacOS
import XCTest

@testable import Vela

private final class ReceiptTestDelegate: AppDelegate {
  let board = NSPasteboard(name: NSPasteboard.Name(UUID().uuidString))
  var opened: URL?
  var revealed: [URL] = []
  override var receiptPasteboard: NSPasteboard { board }
  override func openReceiptURL(_ url: URL) -> Bool { opened = url; return true }
  override func revealReceiptFiles(_ urls: [URL]) { revealed = urls }
}

private final class MenuSendTestDelegate: AppDelegate {
  var panel: NSOpenPanel?
  var finishPanel: (([URL]?) -> Void)?
  var sent: [MenuFileSelection] = []

  override func presentMenuFilePanel(_ panel: NSOpenPanel, completion: @escaping ([URL]?) -> Void) {
    self.panel = panel
    finishPanel = completion
  }
  override func sendMenuFiles(_ selection: MenuFileSelection) { sent.append(selection) }
}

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

    XCTAssertEqual(menu.items.first?.title, "Add a device…")
    XCTAssertTrue(menu.items.first?.isEnabled == true)
    XCTAssertTrue(menu.item(withTitle: "Send files…")?.isEnabled == true)
  }

  func testPairedDevicesAppearUnderRequestsAndClearOnNodeRestart() {
    let app = AppDelegate()
    app.setMenuLanguage("en")
    let menu = NSMenu()
    app.menuWillOpen(menu)
    app.setMenuDevices([
      ["id": "a", "name": "Phone", "presence": "reachable", "label": "Reachable"],
      ["id": "b", "name": "Tablet", "presence": "unavailable", "label": "Temporarily unreachable"],
      ["id": "c", "name": "Laptop", "presence": "unknown", "label": "Checking"],
    ])
    XCTAssertEqual(Array(menu.items.prefix(4).map(\.title)), ["Send files to", "Phone…", "Tablet…", "Laptop…"])
    XCTAssertEqual(menu.items[1].accessibilityHelp(), "Reachable")
    XCTAssertTrue(menu.items[1...3].allSatisfy { $0.image != nil && $0.isEnabled && $0.action != nil })
    XCTAssertTrue(menu.items[4].isSeparatorItem)
    app.setMenuOffer(["id": "request", "title": "Incoming file"]) { _, _ in }
    app.menuNeedsUpdate(menu)
    XCTAssertEqual(menu.items.first?.title, "Incoming file")
    app.menuDidClose(menu)
    app.setIncoming(false)
    app.setNodeStatus("starting")
    app.menuNeedsUpdate(menu)
    XCTAssertEqual(menu.items.first?.title, "Add a device…")
  }

  @MainActor
  func testDeviceFirstSendWaitsForConfirmationAndKeepsTheChosenPeer() throws {
    let app = MenuSendTestDelegate()
    let menu = NSMenu()
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data("Meeting notes".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    app.setMenuLanguage("zh")
    app.setMenuDevices([
      ["id": "office", "name": "办公平板"], ["id": "home", "name": "客厅平板"],
    ])
    app.menuNeedsUpdate(menu)
    let item = try XCTUnwrap(menu.item(withTitle: "客厅平板…"))
    let action = try XCTUnwrap(item.action)
    XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
    XCTAssertEqual(app.panel?.message, "发送给「客厅平板」")
    XCTAssertEqual(app.panel?.prompt, "发送")
    try XCTUnwrap(app.finishPanel)(nil)
    XCTAssertTrue(app.sent.isEmpty)

    XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
    XCTAssertTrue(app.sent.isEmpty)
    try XCTUnwrap(app.finishPanel)([file])
    XCTAssertEqual(app.sent.map(\.peer), ["home"])
    XCTAssertEqual(app.sent.first?.files.first?["path"] as? String, file.path)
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

  @MainActor
  func testReceivedItemsOfferOpenAndCopyWithNativeClipboardTypes() throws {
    let app = ReceiptTestDelegate()
    let menu = NSMenu()
    let board = app.board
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

    let invalidImage = directory.appendingPathComponent("Broken.png")
    try Data("not an image".utf8).write(to: invalidImage)
    let link = "https://example.com"
    let cases: [([URL], Bool, String?, String, String, String, String, NSPasteboard.PasteboardType)] = [
      ([text], true, link, "Open link", "打开链接", "Copy text", "复制文本", .string),
      ([text], false, link, "Open link", "打开链接", "Copy file", "复制文件", .fileURL),
      ([text], true, "https:/missing-host", "Open text file", "打开文本文件", "Copy text", "复制文本", .string),
      ([text], true, "file:///tmp/no", "Open text file", "打开文本文件", "Copy text", "复制文本", .string),
      ([text], true, nil, "Open text file", "打开文本文件", "Copy text", "复制文本", .string),
      ([pdf], false, nil, "Open file", "打开文件", "Copy file", "复制文件", .fileURL),
      ([image], false, nil, "Open image", "打开图像", "Copy image", "复制图像", .tiff),
      ([invalidImage], false, nil, "Open file", "打开文件", "Copy file", "复制文件", .fileURL),
      ([image, pdf], false, nil, "Show files in Finder", "在访达中显示文件", "Copy files", "复制多个文件", .fileURL),
    ]
    for zh in [false, true] {
      app.setMenuLanguage(zh ? "zh" : "en")
      let accept = zh ? "接受" : "Accept", decline = zh ? "拒绝" : "Decline"
      app.setMenuOffer(["id": "pending", "title": "Sender", "accept": accept, "reject": decline]) { _, _ in }
      for (files, isText, candidate, openEN, openZH, copyEN, copyZH, type) in cases {
        let stale = menu.items.first { $0.title == (zh ? "复制文本" : "Copy text") }
        var args: [String: Any] = ["title": "Newest receipt", "paths": files.map(\.path), "isText": isText]
        args["link"] = candidate
        app.recordMenuReceipt(args, inBackground: true)
        app.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.items.prefix(8).map(\.title), [
          "Sender", accept, decline, "", "Newest receipt", zh ? openZH : openEN, zh ? copyZH : copyEN, "",
        ])
        XCTAssertNotNil(menu.items[4].view)
        let open = menu.items[5], copy = menu.items[6]
        XCTAssertNotEqual(open.action, menu.item(withTitle: zh ? "显示 Vela" : "Show Vela")?.action)
        XCTAssertTrue(open.isEnabled && copy.isEnabled)
        XCTAssertNotNil(open.image)
        XCTAssertNotNil(copy.image)
        app.opened = nil
        app.revealed = []
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(open.action), to: open.target, from: open))
        if files.count > 1 {
          XCTAssertNil(app.opened)
          XCTAssertEqual(app.revealed, files)
        } else {
          XCTAssertEqual(app.opened, candidate == link ? URL(string: link) : files[0])
          XCTAssertTrue(app.revealed.isEmpty)
        }
        board.clearContents()
        if let stale {
          XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(stale.action), to: stale.target, from: stale))
          XCTAssertTrue(board.types?.isEmpty ?? true)
        }
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(copy.action), to: copy.target, from: copy))
        XCTAssertTrue(board.types?.contains(type) == true)
        if isText { XCTAssertEqual(board.string(forType: .string), "https://example.com\n") }
        if type == .tiff {
          let copied = try XCTUnwrap(board.data(forType: .tiff).flatMap(NSBitmapImageRep.init(data:)))
          XCTAssertEqual(copied.pixelsWide, 2)
          XCTAssertEqual(copied.pixelsHigh, 2)
        }
        if type == .fileURL {
          XCTAssertEqual(board.readObjects(forClasses: [NSURL.self], options: nil) as? [URL], files)
        }
      }
      let missing = directory.appendingPathComponent("Deleted.pdf")
      app.recordMenuReceipt(["title": "Deleted", "paths": [missing.path]], inBackground: false)
      app.menuNeedsUpdate(menu)
      let copy = try XCTUnwrap(menu.item(withTitle: zh ? "复制文件" : "Copy file"))
      let before = board.changeCount
      XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(copy.action), to: copy.target, from: copy))
      XCTAssertEqual(board.changeCount, before)
      app.menuNeedsUpdate(menu)
      XCTAssertEqual(menu.items[7].title, zh ? "无法处理接收内容" : "Could not access received content")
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
    app.setBackgroundActive(true)
    defer { app.setBackgroundActive(false) }
    app.setNodeStatus("ready")
    XCTAssertEqual(app.menuStatus, "ready")
    app.setTransferring(true)
    XCTAssertEqual(app.menuStatus, "transferring")
    app.setIncoming(true)
    XCTAssertEqual(app.menuStatus, "notification")
    app.setNodeStatus("failed")
    app.setIncoming(false)
    XCTAssertEqual(app.menuStatus, "transferring")
    app.setTransferring(false)
    XCTAssertEqual(app.menuStatus, "failed")
    app.setNodeStatus("unexpected")
    XCTAssertEqual(app.menuStatus, "failed")
  }

  @MainActor
  func testTemplateStatusMarksHaveDistinctMenuBarSilhouettes() throws {
    let app = AppDelegate()
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    defer { NSStatusBar.system.removeStatusItem(item) }
    let button = try XCTUnwrap(item.button)
    let states = [
      ("starting", "Starting", "正在启动"), ("ready", "Ready to receive", "可以接收"),
      ("notification", "Incoming request", "接收请求"), ("failed", "Could not start", "启动失败"),
      ("paused", "Receiving paused", "接收已暂停"), ("transferring", "Transferring", "正在传输"),
      ("completed", "Transfer complete", "传输完成"),
    ]
    app.setMenuLanguage("en")
    app.updateStatusButton(button, status: "sendFailed")
    XCTAssertEqual(button.toolTip, "Vela — Send failed")
    app.setMenuLanguage("zh")
    app.updateStatusButton(button, status: "sendFailed")
    XCTAssertEqual(button.accessibilityLabel(), "Vela — 发送失败")
    for name: NSAppearance.Name in [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua] {
      let appearance = try XCTUnwrap(NSAppearance(named: name))
      var silhouettes = Set<Data>()
      button.appearance = appearance
      for (state, en, zh) in states {
        for (language, label) in [("en", en), ("zh", zh)] {
          app.setMenuLanguage(language)
          app.updateStatusButton(button, status: state)
          XCTAssertEqual(button.toolTip, "Vela — \(label)")
          XCTAssertEqual(button.accessibilityLabel(), button.toolTip)
        }
        let image = try XCTUnwrap(button.image)
        XCTAssertTrue(image.isTemplate)
        // Render at 1x; compare alpha only so different colors cannot pass.
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
          bitmapDataPlanes: nil, pixelsWide: 33, pixelsHigh: 18, bitsPerSample: 8,
          samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
          bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        appearance.performAsCurrentDrawingAppearance {
          NSGraphicsContext.saveGraphicsState()
          NSGraphicsContext.current = context
          image.draw(in: NSRect(origin: .zero, size: image.size), from: .zero, operation: .copy, fraction: 1)
          NSGraphicsContext.restoreGraphicsState()
        }
        var mask = Data()
        for y in 0..<18 {
          for x in 18..<33 {
            mask.append((bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) >= 0.5 ? 1 : 0)
          }
        }
        XCTAssertTrue(mask.contains(1), "\(name): \(state) mark missing")
        XCTAssertTrue(silhouettes.insert(mask).inserted, "\(name): \(state) looks like another state")
      }
    }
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
    XCTAssertEqual(AppDelegate.statusMark(for: app.menuStatus), "checkmark")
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
