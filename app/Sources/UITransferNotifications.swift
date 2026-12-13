import AppKit
import UserNotifications

@MainActor
final class DockCompletionBadge {
  private var unseen = Set<UUID>()
  var viewingTransfers = false {
    didSet {
      guard viewingTransfers, !unseen.isEmpty else { return }
      unseen.removeAll()
      NSApp.dockTile.badgeLabel = nil
    }
  }

  func record(_ id: UUID, _ event: TransferEvent) {
    guard event == .saved, !viewingTransfers, unseen.insert(id).inserted else { return }
    NSApp.dockTile.badgeLabel = String(unseen.count)
  }
}

@MainActor
final class TransferNotifications: NSObject, UNUserNotificationCenterDelegate {
  static let preference = "suimyaku.transferNotifications"
  private let queue: TransferQueue
  private let commands: AppCommandsState
  private let center = UNUserNotificationCenter.current()

  init(queue: TransferQueue, commands: AppCommandsState) {
    self.queue = queue
    self.commands = commands
    super.init()
  }

  func register() {
    center.delegate = self
    let show = UNNotificationAction(identifier: "showJob", title: "転送を表示", options: [.foreground])
    let finder = UNNotificationAction(identifier: "reveal", title: "Finderで表示", options: [.foreground])
    center.setNotificationCategories([
      UNNotificationCategory(identifier: "transfer", actions: [show], intentIdentifiers: []),
      UNNotificationCategory(identifier: "saved", actions: [show, finder], intentIdentifiers: []),
    ])
    queue.onEvent = { [weak self] id, event in self?.post(id, event) }
  }

  private func post(_ id: UUID, _ event: TransferEvent) {
    commands.dockBadge.record(id, event)
    guard UserDefaults.standard.bool(forKey: Self.preference) else { return }
    if event == .saved, !NSApp.isActive, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      NSApp.requestUserAttention(.informationalRequest)
    }
    let content = UNMutableNotificationContent()
    content.title = "Suimyaku"
    content.categoryIdentifier = "transfer"
    switch event {
    case .metadataReady: content.body = "メタデータを取得しました。ファイルと保存先を選んでください。"
    case .saved:
      content.body = "検証と保存が完了しました。"
      content.categoryIdentifier = "saved"
    case .failed: content.body = "転送が停止しました。対象の転送を開いて理由を確認してください。"
    }
    // A notification can appear on the lock screen. Keep paths, names and tracker data local to the app.
    let request = UNNotificationRequest(identifier: id.uuidString, content: content, trigger: nil)
    center.add(request) { _ in }
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification
  ) async -> UNNotificationPresentationOptions {
    [.banner, .list]
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
  ) async {
    guard let id = UUID(uuidString: response.notification.request.identifier) else { return }
    let action = response.actionIdentifier
    guard action == UNNotificationDefaultActionIdentifier || action == "showJob" || action == "reveal"
    else { return }
    await open(id, inFinder: action == "reveal")
  }

  private func open(_ id: UUID, inFinder: Bool) {
    queue.load()
    if inFinder, queue.job(id)?.published == true {
      queue.revealInFinder(id) { [commands] in
        commands.notificationJobID = id
        commands.openMainWindow?()
      }
    } else {
      commands.notificationJobID = id
      commands.openMainWindow?()
    }
  }
}
