import AppKit
import XCTest

@testable import Vela

@MainActor
final class UpdaterTests: XCTestCase {
  func testAboutPanelDisplaysInstalledReleaseAndBuild() throws {
    let appMenu = try XCTUnwrap(NSApp.mainMenu?.items.first?.submenu)
    let index = appMenu.indexOfItem(withTarget: NSApp.delegate, andAction: NSSelectorFromString("showVelaAboutPanel:"))
    XCTAssertGreaterThanOrEqual(index, 0)
    guard index >= 0 else { return }
    let release = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "VelaReleaseVersion") as? String)
    let build = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
    appMenu.performActionForItem(at: index)

    func showsVersion(_ view: NSView) -> Bool {
      if let field = view as? NSTextField,
        field.stringValue.contains("\(release) (\(build))") { return true }
      return view.subviews.contains(where: showsVersion)
    }
    let panel = try XCTUnwrap(NSApp.windows.first {
      $0.isVisible && $0.contentView.map(showsVersion) == true
    }, "The native About panel did not display \(release) (\(build))")
    panel.close()
  }

  func testOnlyPrivateLoopbackFeedsAreAccepted() async {
    let nonce = String(repeating: "a", count: 64)
    XCTAssertNotNil(VelaUpdater.localFeed("http://127.0.0.1:49152/\(nonce)/appcast.xml"))
    for value in [
      "https://example.com:49152/\(nonce)/appcast.xml",
      "http://localhost:49152/\(nonce)/appcast.xml",
      "http://127.0.0.1/\(nonce)/appcast.xml",
      "http://127.0.0.1:0/\(nonce)/appcast.xml",
      "http://127.0.0.1:49152/appcast.xml",
      "http://127.0.0.1:49152/\(nonce)/appcast.xml?feed=external",
      "http://user@127.0.0.1:49152/\(nonce)/appcast.xml",
      "file:///tmp/\(nonce)/appcast.xml",
    ] {
      XCTAssertNil(VelaUpdater.localFeed(value), value)
    }
  }
}
