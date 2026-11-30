import Foundation
import CanonTetherCore

// Rehearsal: the app's real GPhotoSession against a stand-in R5 (fake-gphoto2), with discovery
// heard from a stand-in SSDP announcement. Isolated: own defaults domain, project, staging, log.
let env = ProcessInfo.processInfo.environment
let root = URL(fileURLWithPath: env["REHEARSAL_ROOT"]!)
let state = root.appendingPathComponent("state")
let project = root.appendingPathComponent("project")
let macIP = env["REHEARSAL_IP"]!
let fm = FileManager.default

final class Box<T> { private let l = NSLock(); private var v: T; init(_ v: T) { self.v = v }
    func mutate(_ f: (inout T) -> Void) { l.lock(); f(&v); l.unlock() }
    var value: T { l.lock(); defer { l.unlock() }; return v } }
let statuses = Box<[String]>([]), captures = Box<[URL]>([])
var passed = 0, failed = 0
func check(_ ok: Bool, _ what: String) { if ok { passed += 1; print("  ✓ \(what)") } else { failed += 1; print("  ✗ \(what)") } }
func text(_ name: String) -> String { (try? String(contentsOf: state.appendingPathComponent(name))) ?? "" }
func write(_ name: String, _ value: String) { try? value.write(to: state.appendingPathComponent(name), atomically: true, encoding: .utf8) }
func appLog() -> String { (try? String(contentsOfFile: env["CANONTETHER_LOG"]!)) ?? "" }
func waitFor(_ seconds: Double, _ cond: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { if cond() { return true }; try? await Task.sleep(nanoseconds: 200_000_000) }
    return cond()
}
func projectFiles() -> [String] { ((try? fm.contentsOfDirectory(atPath: project.path)) ?? []).sorted() }
func launch(_ args: [String]) -> Process {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/local/bin/python3"); p.arguments = ["-I"] + args
    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice; try! p.run(); return p
}
func listen(_ session: GPhotoSession) {
    Task { for await s in session.progressStream() { statuses.mutate { $0.append(s) }; print("    status: \(s)") } }
    Task { for await u in session.captureStream() { captures.mutate { $0.append(u) } } }
}

let defaults = UserDefaults.standard
defaults.set(project.path, forKey: CaptureLocation.userDefaultsKey)
defaults.set(true, forKey: CameraTransferSetting.jpegOnlyKey)

Task {
    let listener = launch([root.appendingPathComponent("ptpip-listener.py").path])
    var announcer = launch([root.appendingPathComponent("announce.py").path, macIP])

    print("1. Wi-Fi discovery + connect, JPEG-only on")
    let session = GPhotoSession()
    listen(session)
    let connect = Task { try await session.connect() }
    let connected = await waitFor(60) { appLog().contains("found camera at") && text("commands.log").contains("CMD get-config /main/imgsettings/imageformat") }
    check(connected, "connected within 60 s")
    check(appLog().contains("ssdp: Canon camera alive from \(macIP)"), "heard the camera's announcement")
    check(appLog().contains("found camera at \(macIP)"), "connected to the announced address \(macIP)")
    check(text("commands.log").contains("LAUNCH --keep --keep-raw --port ptpip:\(macIP) --shell"), "gphoto2 launched with --keep-raw")
    check(text("commands.log").contains("CMD set-config /main/settings/capturetarget=Memory card"), "capture target switched to the card")
    _ = try? await connect.value

    print("2. App shutter: JPEG comes over, RAW stays on the card")
    try? await session.capture()
    _ = await waitFor(5) { captures.value.count >= 1 }
    check(captures.value.map(\.pathExtension) == ["JPG"], "one JPEG delivered to the gallery")
    check(projectFiles().filter { $0.hasSuffix(".CR3") }.isEmpty, "no RAW in the project folder")
    check(text("commands.log").contains("KEPT IMG_0001.CR3"), "the RAW was left on the card")

    print("3. Camera's own shutter")
    write("shoot", "")
    let body = await waitFor(8) { captures.value.count >= 2 }
    check(body && captures.value.last?.pathExtension == "JPG", "body-shutter JPEG delivered")
    check(text("commands.log").contains("KEPT IMG_0002.CR3"), "its RAW was left on the card")
    check(!statuses.value.contains { $0.contains("RAW only") || $0.contains("JPEG only") }, "no false image-quality warning on RAW+JPEG")

    print("4. Body set to RAW only → warning")
    write("quality", "RAW")
    write("shoot", "")
    let warned = await waitFor(25) { statuses.value.contains { $0.contains("saving RAW only") } }
    check(warned, "warned that nothing will reach the Mac")

    print("5. Turn JPEG-only off mid-session → shell restarts, RAW comes over again")
    write("quality", "RAW + Large Fine JPEG")
    defaults.set(false, forKey: CameraTransferSetting.jpegOnlyKey)
    let before = captures.value.count
    await session.refreshCaptureTarget()
    let relaunched = await waitFor(40) { text("commands.log").components(separatedBy: "LAUNCH --keep --port").count > 1 }
    check(relaunched, "gphoto2 relaunched without --keep-raw")
    _ = await waitFor(20) { text("commands.log").components(separatedBy: "CMD summary").count > 2 }
    try? await session.capture()
    _ = await waitFor(8) { captures.value.count >= before + 2 }
    let newExts = Set(captures.value.dropFirst(before).map { $0.pathExtension })
    check(newExts == ["CR3", "JPG"], "both RAW and JPEG delivered (\(newExts.sorted()))")

    print("6. JPEG-only on with the body on JPEG only → warning at connect")
    write("quality", "Large Fine JPEG")
    defaults.set(true, forKey: CameraTransferSetting.jpegOnlyKey)
    await session.refreshCaptureTarget()
    let jpegWarn = await waitFor(40) { statuses.value.contains { $0.contains("JPEG only, so no RAW") } }
    check(jpegWarn, "warned that no RAW is being kept")
    try? await Task.sleep(nanoseconds: 3_000_000_000)
    check(statuses.value.last?.contains("JPEG only, so no RAW") == true, "warning still showing once connected (last: \(statuses.value.last ?? "-"))")

    print("7. Typed camera address, no announcement")
    announcer.terminate(); _ = announcer
    write("quality", "RAW + Large Fine JPEG")
    defaults.set("127.0.0.1", forKey: CameraAddress.userDefaultsKey)
    let typed = GPhotoSession()
    listen(typed)
    let typedConnect = Task { try await typed.connect() }
    check(await waitFor(30) { appLog().contains("found camera at 127.0.0.1") }, "connected to the typed address")
    try? await Task.sleep(nanoseconds: 1_500_000_000)
    check(statuses.value.last == "Connected", "plain \"Connected\" when nothing is wrong")
    _ = try? await typedConnect.value

    print("\nstaging leftovers: \(((try? fm.contentsOfDirectory(atPath: env["CANONTETHER_STAGING"]!)) ?? []).filter { !$0.hasPrefix(".") })")
    print("project: \(projectFiles())")
    print("\n\(passed) passed, \(failed) failed")
    listener.terminate()
    exit(failed == 0 ? 0 : 1)
}
dispatchMain()
