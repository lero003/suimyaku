import Foundation
import os

/// POSIX poll, clone, hash and volume I/O may block. The caller waits for
/// teardown before its task finishes, even if cancellation arrives mid-call.
enum BlockingIO {
  typealias Check = @Sendable () throws -> Void
  static func run<T: Sendable>(_ body: @escaping @Sendable (Check) throws -> T) async throws -> T {
    let cancelled = OSAllocatedUnfairLock(initialState: false)
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .utility).async {
          let check: Check = {
            if cancelled.withLock({ $0 }) { throw CancellationError() }
          }
          continuation.resume(
            with: Result {
              try check()
              return try body(check)
            })
        }
      }
    } onCancel: {
      cancelled.withLock { $0 = true }
    }
  }
}

struct OperationFailure: LocalizedError, Sendable {
  let step: String
  let code: Int
  let domain: String
  init(_ step: String, _ code: Int32 = errno) {
    self.step = step
    self.code = Int(code)
    self.domain = "errno"
  }
  private init(_ step: String, error: NSError) {
    let cause = (error.userInfo[NSUnderlyingErrorKey] as? NSError) ?? error
    self.step = step
    self.code = cause.code
    switch cause.domain {
    case NSPOSIXErrorDomain: domain = "errno"
    case NSCocoaErrorDomain: domain = "Cocoa"
    case NSOSStatusErrorDomain: domain = "OSStatus"
    default: domain = "system"
    }
  }
  static func performing<T>(_ step: String, _ body: () throws -> T) throws -> T {
    do { return try body() } catch { throw OperationFailure(step, error: error as NSError) }
  }
  var errorDescription: String? { "処理に失敗しました（\(step), \(domain) \(code)）。" }
}
