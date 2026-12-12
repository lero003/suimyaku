import AppKit

final class VolumeMonitor {
  private var observers: [NSObjectProtocol] = []
  private let center: NotificationCenter

  @MainActor init(wake: @escaping @MainActor @Sendable () -> Void, update: @escaping @MainActor @Sendable (URL, Bool) -> Void) {
    center = NSWorkspace.shared.notificationCenter
    observers.append(center.addObserver(
      forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
    ) { _ in
      MainActor.assumeIsolated { wake() }
    })
    for (name, mounted) in [
      (NSWorkspace.didMountNotification, true), (NSWorkspace.willUnmountNotification, false),
      (NSWorkspace.didUnmountNotification, false),
    ] {
      let token = center.addObserver(forName: name, object: nil, queue: .main) { note in
        guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
        MainActor.assumeIsolated { update(url, mounted) }
      }
      observers.append(token)
    }
  }

  deinit { for token in observers { center.removeObserver(token) } }
}
