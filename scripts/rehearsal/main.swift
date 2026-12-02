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
let quality = Box<ImageQualityProblem?>(nil)
let notices = Box<[String]>([])
func listen(_ session: GPhotoSession) {
    Task { for await s in session.progressStream() { statuses.mutate { $0.append(s) }; print("    status: \(s)") } }
    Task { for await u in session.captureStream() { captures.mutate { $0.append(u) } } }
    Task { for await p in session.imageQualityStream() { quality.mutate { $0 = p } } }
    Task { for await n in session.cameraNoticesStream() { notices.mutate { $0 = n } } }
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
    let connected = await waitFor(300) { appLog().contains("found camera at") && text("commands.log").contains("CMD get-config /main/imgsettings/imageformat") }
    check(connected, "connected (allowing time for the firewall prompt a rebuild brings)")
    check(appLog().contains("ssdp: Canon camera alive from \(macIP)"), "heard the camera's announcement")
    check(appLog().contains("found camera at \(macIP)"), "connected to the announced address \(macIP)")
    check(text("commands.log").contains("LAUNCH --keep --keep-raw --port ptpip:\(macIP) --shell"), "gphoto2 launched with --keep-raw")
    check(text("commands.log").contains("CMD set-config /main/settings/capturetarget=Memory card"), "capture target switched to the card")
    check(statuses.value.contains { $0.hasPrefix("Pairing — press OK on the camera") }, "told to press OK on the camera for a first pairing")
    _ = try? await connect.value
    check(await session.link == .wifi, "connection recognised as Wi-Fi (review only)")
    check(appLog().contains("link: Wi-Fi via "), "noted which network the Mac reached the camera on")
    check(appLog().contains("power: autopoweroff = 60"), "read the camera's Auto power off")
    check(notices.value.contains { $0.contains("Auto power off is on") }, "Auto power off shown in the camera banner")
    check(appLog().contains("camera exposes "), "logged the camera's config paths for later")

    print("1b. Live view over Wi-Fi: rear-screen-only output is switched to include the computer")
    let frames = Box(0)
    Task { for await _ in session.liveViewStream() { frames.mutate { $0 += 1 } } }
    await session.startLiveView()
    let streaming = await waitFor(15) { frames.value >= 2 }
    check(text("commands.log").contains("CMD set-config output=TFT + PC"), "output set to TFT + PC")
    check(!text("commands.log").contains("PREVIEW refused"), "no preview was refused")
    check(streaming, "live view frames arrive (\(frames.value))")
    await session.stopLiveView()
    try? await Task.sleep(nanoseconds: 1_500_000_000)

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
    check(quality.value == nil, "no image-quality banner on RAW+JPEG")

    print("3b. Link drops, three shots are taken, link returns → the missed shots are fetched")
    let beforeDrop = captures.value.count
    let progress = Box<[CatchUpProgress?]>([])
    Task { for await p in session.catchUpStream() { progress.mutate { $0.append(p) } } }
    write("drop", "")
    let caught = await waitFor(60) { captures.value.count >= beforeDrop + 3 }
    check(text("commands.log").contains("DROPPED"), "the link dropped")
    check(caught, "three missed shots arrived after reconnecting (\(captures.value.count - beforeDrop))")
    let fetched = text("commands.log").split(separator: "\n").filter { $0.hasPrefix("FETCHED") }.map { String($0.dropFirst(8)) }
    check(fetched == ["IMG_0003.JPG", "IMG_0004.JPG", "IMG_0005.JPG"], "fetched exactly the missed JPEGs, in order (\(fetched))")
    check(!text("commands.log").contains("FETCHED IMG_0001") && !text("commands.log").contains("FETCHED IMG_0002"),
          "nothing already received was fetched again")
    check(projectFiles().filter { $0.hasSuffix(".CR3") }.isEmpty, "no RAW fetched in JPEG-only transfer")
    check(progress.value.contains { $0 == CatchUpProgress(done: 3, total: 3, finished: true) }, "catch-up reported done 3 of 3")
    // A second drop with nothing shot meanwhile fetches nothing.
    write("offline_shots", "0")
    write("drop", "")
    _ = await waitFor(60) { text("commands.log").components(separatedBy: "DROPPED").count > 2
                            && appLog().components(separatedBy: "catch-up: mark").count > 2 }
    check(text("commands.log").components(separatedBy: "FETCHED").count == 4, "a drop with nothing missed fetches nothing")
    check(text("commands.log").components(separatedBy: "CMD ls /").count > 1, "the card was listed")

    print("4. Body set to RAW only → warning")
    write("quality", "RAW")
    write("shoot", "")
    let warned = await waitFor(25) { statuses.value.contains { $0.contains("saving RAW only") } }
    check(warned, "warned that nothing will reach the Mac")
    check(quality.value == .rawOnly, "RAW-only banner raised")

    print("5. Turn JPEG-only off mid-session → shell restarts, RAW comes over again")
    write("quality", "RAW + Large Fine JPEG")
    defaults.set(false, forKey: CameraTransferSetting.jpegOnlyKey)
    let before = captures.value.count
    let summariesBefore = text("commands.log").components(separatedBy: "CMD summary").count
    await session.refreshCaptureTarget()
    let relaunched = await waitFor(40) { text("commands.log").components(separatedBy: "LAUNCH --keep --port").count > 1 }
    check(relaunched, "gphoto2 relaunched without --keep-raw")
    _ = await waitFor(20) { text("commands.log").components(separatedBy: "CMD summary").count > summariesBefore }
    try? await session.capture()
    _ = await waitFor(8) { captures.value.count >= before + 2 }
    let newExts = Set(captures.value.dropFirst(before).map { $0.pathExtension })
    check(newExts == ["CR3", "JPG"], "both RAW and JPEG delivered (\(newExts.sorted()))")
    check(quality.value == nil, "banner cleared once RAW+JPEG and JPEG-only off")
    check(statuses.value.filter { $0.hasPrefix("Pairing — press OK") }.count == 1, "pairing advice not repeated on a reconnect to the paired camera")

    print("6. JPEG-only on with the body on JPEG only → warning at connect")
    write("quality", "Large Fine JPEG")
    defaults.set(true, forKey: CameraTransferSetting.jpegOnlyKey)
    await session.refreshCaptureTarget()
    let jpegWarn = await waitFor(40) { statuses.value.contains { $0.contains("JPEG only, so no RAW") } }
    check(jpegWarn, "warned that no RAW is being kept")
    check(quality.value == .jpegOnly, "JPEG-only banner raised")
    try? await Task.sleep(nanoseconds: 3_000_000_000)
    // Several warnings can be raised (Auto power off is on here too); what matters is that one of
    // them is showing rather than a bare "Connected" having replaced it.
    check(statuses.value.last.map { $0 != "Connected" && ($0.contains("JPEG only") || $0.contains("Auto power off")) } == true,
          "a warning still showing once connected, not \"Connected\" (last: \(statuses.value.last ?? "-"))")

    print("7. Typed camera address, no announcement")
    announcer.terminate(); _ = announcer
    write("quality", "RAW + Large Fine JPEG")
    write("autopoweroff", "0")
    defaults.set("127.0.0.1", forKey: CameraAddress.userDefaultsKey)
    let typed = GPhotoSession()
    listen(typed)
    let typedConnect = Task { try await typed.connect() }
    check(await waitFor(30) { appLog().contains("found camera at 127.0.0.1") }, "connected to the typed address")
    try? await Task.sleep(nanoseconds: 1_500_000_000)
    check(statuses.value.last == "Connected", "plain \"Connected\" when nothing is wrong")
    check(notices.value.isEmpty, "no camera banner with Auto power off disabled (\(notices.value))")
    _ = try? await typedConnect.value

    print("\nstaging leftovers: \(((try? fm.contentsOfDirectory(atPath: env["CANONTETHER_STAGING"]!)) ?? []).filter { !$0.hasPrefix(".") })")
    print("project: \(projectFiles())")
    print("\n\(passed) passed, \(failed) failed")
    listener.terminate()
    exit(failed == 0 ? 0 : 1)
}
dispatchMain()
