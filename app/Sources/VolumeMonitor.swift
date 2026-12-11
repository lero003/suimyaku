import AppKit

final class VolumeMonitor {
  private var observers: [NSObjectProtocol] = []
  private let center: NotificationCenter

  @MainActor init(update: @escaping @MainActor @Sendable (URL, Bool) -> Void) {
    center = NSWorkspace.shared.notificationCenter
    for (name, mounted) in [
      (NSWorkspace.didMountNotification, true), (NSWorkspace.willUnmountNotification, false),
      (NSWorkspace.didUnmountNotification, false),
    ] {
      let token = center.addObserver(forName: name, object: nil, queue: .main) { note in
        guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
        Task { @MainActor in update(url, mounted) }
      }
      observers.append(token)
    }
  }

  deinit { for token in observers { center.removeObserver(token) } }
}
