import Foundation

final class ReceiveDirectoryAccess {
  struct BookmarkOperations {
    var resolve: (Data) throws -> (URL, Bool) = { data in
      var stale = false
      let url = try URL(
        resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil,
        bookmarkDataIsStale: &stale)
      return (url, stale)
    }
    var create: (URL) throws -> Data = { url in
      try url.bookmarkData(
        options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
    }
    var start: (URL) -> Bool = { $0.startAccessingSecurityScopedResource() }
    var stop: (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }
  }

  private let defaults: UserDefaults
  private let operations: BookmarkOperations
  private var directories: [(url: URL, bookmark: Data)] = []
  private let bookmarksKey = "vela_save_directory_bookmarks"
  private let activeKey = "vela_save_directory"
  private let activeBookmarkKey = "vela_save_directory_active_bookmark"

  init(defaults: UserDefaults = .standard, operations: BookmarkOperations = .init()) {
    self.defaults = defaults
    self.operations = operations
    let activePath = defaults.string(forKey: activeKey)
    let activeBookmark = defaults.data(forKey: activeBookmarkKey)
    var bookmarks = defaults.array(forKey: bookmarksKey) as? [Data] ?? []
    if let activeBookmark, !bookmarks.contains(activeBookmark) {
      bookmarks.append(activeBookmark)
    }
    for index in bookmarks.indices {
      let old = bookmarks[index]
      guard let (url, stale) = try? operations.resolve(old), operations.start(url) else {
        continue
      }
      let bookmark = stale ? ((try? operations.create(url)) ?? old) : old
      bookmarks[index] = bookmark
      directories.append((url, bookmark))
      // The stored bookmark identifies a moved directory. Legacy path-only
      // selections can be migrated only when their original path still matches.
      if activePath != nil &&
        (activeBookmark == old || (activeBookmark == nil && url.path == activePath))
      {
        defaults.set(url.path, forKey: activeKey)
        defaults.set(bookmark, forKey: activeBookmarkKey)
      }
    }
    defaults.set(bookmarks, forKey: bookmarksKey)
  }

  deinit {
    for directory in directories { operations.stop(directory.url) }
  }

  func currentDirectory() throws -> URL {
    if let path = defaults.string(forKey: activeKey) {
      let activeBookmark = defaults.data(forKey: activeBookmarkKey)
      guard let url = directories.first(where: {
        if let activeBookmark { return $0.bookmark == activeBookmark }
        return $0.url.path == path
      })?.url else {
        throw NSError(
          domain: "VelaStorage", code: 1,
          userInfo: [NSLocalizedDescriptionKey: "The selected folder is unavailable"])
      }
      return url
    }
    guard let url = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    else { throw NSError(domain: "VelaStorage", code: 2) }
    return url
  }

  func location() throws -> [String: Any] {
    let path = try currentDirectory().path
    return [
      "displayPath": path,
      "directoryPath": path,
      "isDefault": defaults.string(forKey: activeKey) == nil,
    ]
  }

  func select(_ url: URL) throws {
    let bookmark: Data
    if let existing = directories.first(where: { $0.url.path == url.path }) {
      bookmark = existing.bookmark
    } else {
      bookmark = try operations.create(url)
      guard operations.start(url) else {
        throw NSError(domain: "VelaStorage", code: 3)
      }
      directories.append((url, bookmark))
      var bookmarks = defaults.array(forKey: bookmarksKey) as? [Data] ?? []
      bookmarks.append(bookmark)
      defaults.set(bookmarks, forKey: bookmarksKey)
    }
    defaults.set(url.path, forKey: activeKey)
    defaults.set(bookmark, forKey: activeBookmarkKey)
  }

  func reset() {
    defaults.removeObject(forKey: activeKey)
    defaults.removeObject(forKey: activeBookmarkKey)
  }
}
