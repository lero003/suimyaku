import AppKit
import Darwin

// LaunchServices waits for the application to check in before returning its PID.
// Keep that PID and the sandbox when replacing this bootstrap with the Go engine.
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
app.finishLaunching()
let engine = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/suimyaku-worker").path
runEngine(engine)

func runEngine(_ path: String) -> Never {
  guard let user = getpwuid(getuid()), setenv("SUIMYAKU_ACCOUNT_HOME", user.pointee.pw_dir, 1) == 0
  else { exit(1) }
  if let group = Bundle.main.object(forInfoDictionaryKey: "SuimyakuGroup") as? String {
    guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group),
      setenv("SUIMYAKU_GROUP", url.path, 1) == 0 else { exit(1) }
  } else { unsetenv("SUIMYAKU_GROUP") }
  var args: [UnsafeMutablePointer<CChar>?] = [strdup(path), nil]
  args.withUnsafeMutableBufferPointer { _ = execv(path, $0.baseAddress!) }
  exit(1)
}
