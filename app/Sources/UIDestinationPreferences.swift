import AppKit
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

struct RememberedFolder: Codable, Sendable {
  let bookmark: Data
  let identity: FileIdentity?

  static func read(from key: String) -> Self? {
    guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
    return try? JSONDecoder().decode(Self.self, from: data)
  }

  func store(in key: String) throws {
    UserDefaults.standard.set(try JSONEncoder().encode(self), forKey: key)
  }

  static func rememberLast(_ job: TransferJob?) {
    guard let job, let bookmark = job.bookmark else { return }
    try? Self(bookmark: bookmark, identity: job.destinationIdentity).store(in: DestinationChoice.previousBookmark)
  }
}

enum DestinationChoice: String {
  case ask, previous, fixed
  static let preference = "suimyaku.destinationChoice"
  static let fixedBookmark = "suimyaku.defaultFolderBookmark"
  static let previousBookmark = "suimyaku.previousFolderBookmark"
  static let fixedName = "suimyaku.defaultFolderName"

  static func record(_ folder: URL) throws -> RememberedFolder {
    let access = folder.startAccessingSecurityScopedResource()
    defer { if access { folder.stopAccessingSecurityScopedResource() } }
    try TransferQueue.validateDestination(folder)
    return try RememberedFolder(
      bookmark: folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil),
      identity: DestinationVolume.identity(folder))
  }
}

struct TransferDestinationPicker: View {
  let job: TransferJob?
  @Binding var folder: URL?
  @Binding var identity: FileIdentity?
  @Binding var error: String?
  @State private var selection: URL?
  @State private var choosing = false
  @State private var pickedFolder = false

  var body: some View {
    HStack {
      Button { chooseFolder() } label: {
        Label("保存先を選択…", systemImage: "folder")
      }
      Text(folder?.path ?? "保存先フォルダを選んでください")
        .uiFont(.callout)
        .foregroundStyle(folder == nil ? .secondary : .primary)
        .lineLimit(1)
        .truncationMode(.middle)
      Spacer()
    }
    .disabled(choosing)
    .task(id: job?.id) {
      error = nil
      await restoreFolder()
    }
    .task(id: selection) {
      guard let url = selection else { return }
      defer { selection = nil; choosing = false }
      do {
        let value = try await BlockingIO.run { _ in try DestinationChoice.record(url) }
        try Task.checkCancellation()
        identity = value.identity
        folder = url
        error = nil
      } catch {
        guard !Task.isCancelled else { return }
        if let failure = error as? OperationFailure {
          self.error = "保存先を開けません。アクセス権を確認してください。\(failure.localizedDescription)"
        } else {
          self.error = (error as? TransferError)?.message ?? "保存先を記録できません。別のフォルダを選び直してください。（\((error as NSError).code)）"
        }
      }
    }
  }

  private func restoreFolder() async {
    guard !pickedFolder else { return }
    folder = nil
    identity = nil
    let defaults = UserDefaults.standard
    let choice = defaults.string(forKey: DestinationChoice.preference)
    let key: String?
    switch choice {
    case DestinationChoice.fixed.rawValue: key = DestinationChoice.fixedBookmark
    case DestinationChoice.previous.rawValue: key = DestinationChoice.previousBookmark
    default: key = nil
    }
    let jobFolder = job?.bookmark.map { RememberedFolder(bookmark: $0, identity: job?.destinationIdentity) }
    guard let remembered = jobFolder ?? key.flatMap(RememberedFolder.read) else { return }
    do {
      let (url, record) = try await BlockingIO.run { _ in
        let (url, stale) = try DestinationVolume.resolve(remembered.bookmark, expected: remembered.identity)
        let record = stale || remembered.identity == nil ? try DestinationChoice.record(url) : remembered
        return (url, record)
      }
      guard !Task.isCancelled, !pickedFolder else { return }
      error = nil
      identity = record.identity
      folder = url
      if job?.bookmark == nil, let key, record.bookmark != remembered.bookmark,
        RememberedFolder.read(from: key)?.bookmark == remembered.bookmark
      {
        try? record.store(in: key)
      }
    } catch {
      if !Task.isCancelled, !pickedFolder {
        self.error = "保存先を復元できません。ドライブを接続するか、保存先を選び直してください。"
      }
    }
  }

  private func chooseFolder() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.prompt = "保存先に指定"
    choosing = true
    panel.begin { result in
      guard result == .OK, let url = panel.url else { choosing = false; return }
      pickedFolder = true
      identity = nil
      folder = nil
      error = nil
      selection = url
    }
  }
}

struct DestinationPreferences: View {
  @AppStorage(DestinationChoice.preference) private var choice = DestinationChoice.ask.rawValue
  @AppStorage(DestinationChoice.fixedName) private var name = ""
  @State private var choosing = false
  @State private var candidate: URL?
  @State private var error: String?

  var body: some View {
    Section("新しい転送の保存先") {
      Picker("候補", selection: $choice) {
        Text("毎回選択").tag(DestinationChoice.ask.rawValue)
        Text("前回の保存先").tag(DestinationChoice.previous.rawValue)
        Text("指定フォルダ").tag(DestinationChoice.fixed.rawValue)
      }
      if choice == DestinationChoice.fixed.rawValue {
        LabeledContent(name.isEmpty ? "未設定" : name) {
          Button("フォルダを選択…") { choosing = true }
        }
      }
      if let error { Text(error).uiFont(.caption).foregroundStyle(.red) }
    }
    .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
      do {
        candidate = try result.get()
      } catch {
        if (error as NSError).code != NSUserCancelledError { self.error = "保存先を記録できませんでした。" }
      }
    }
    .task(id: candidate) {
      guard let url = candidate else { return }
      do {
        let value = try await BlockingIO.run { _ in try DestinationChoice.record(url) }
        try Task.checkCancellation()
        try value.store(in: DestinationChoice.fixedBookmark)
        name = url.lastPathComponent
        error = nil
      } catch {
        if !Task.isCancelled { self.error = (error as? TransferError)?.message ?? "保存先を記録できませんでした。" }
      }
      if !Task.isCancelled { candidate = nil }
    }
  }
}

struct NotificationPreference: View {
  @AppStorage(TransferNotifications.preference) private var enabled = false
  @Environment(\.scenePhase) private var phase
  @State private var requesting = false
  @State private var status: String?

  // Older SDKs do not mark UNNotificationSettings as Sendable.
  nonisolated private static func notificationsDenied() async -> Bool {
    let settings = await UNUserNotificationCenter.current().notificationSettings()
    return settings.authorizationStatus == .denied
  }

  var body: some View {
    Toggle("メタデータ取得・保存完了・エラー停止を通知", isOn: Binding(
      get: { enabled },
      set: { wantsNotifications in
        status = nil
        if wantsNotifications { requesting = true }
        else { enabled = false }
      }
    ))
    .disabled(requesting)
    .task(id: phase) {
      guard enabled, !requesting else { return }
      let denied = await Self.notificationsDenied()
      guard !Task.isCancelled, enabled, !requesting else { return }
      status = denied
        ? "システム設定の「通知」でSuimyakuの通知がオフになっています。" : nil
    }
    .task(id: requesting) {
      guard requesting else { return }
      defer { requesting = false }
      do {
        let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
        guard !Task.isCancelled else { return }
        enabled = allowed
        if !allowed { status = "システム設定の「通知」でSuimyakuの通知を許可してください。" }
      } catch {
        status = "通知の許可を確認できませんでした。"
      }
    }
    if let status { Text(status).uiFont(.caption).foregroundStyle(.secondary) }
  }
}
