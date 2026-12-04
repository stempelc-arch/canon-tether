# Canon 1DX Mark II Tether App

## Goal
A lightweight, easy-to-use tethered-shooting macOS app for a Canon EOS-1D X Mark II, replacing Canon's clunky legacy software/drivers. No Apple Developer account and no Canon EDSDK developer registration — the app will be **unsigned** (right-click → Open to bypass Gatekeeper) and must use non-Canon-SDK tooling.

## Decided approach
**libgphoto2** (open source, no credentials needed) via Homebrew (`brew install libgphoto2 gphoto2`), driving the camera over **USB** using standard PTP. This is the proven path — the same library Linux tools like entangle/digiKam use, and the 1D X Mark II is well supported by it over USB.

## Ethernet/wired-LAN path: investigated and shelved (2026-07-22)
Spent a full session trying to get the camera's built-in wired-LAN "EOS Utility" pairing mode working so gphoto2 could connect over `ptpip:`, on a different Mac than this one. Findings:

- The 1D X Mark II's wired Ethernet uses PTP/IP, but wrapped in a proprietary Canon pairing/discovery layer (UPnP service `urn:schemas-canon-com:service:ICPO-WFTEOSSystemService:1`), not plain PTP/IP — `libgphoto2`'s `ptpip:` driver alone gets `Connection refused` because it never completes this handshake.
- An existing open-source helper (`reyalpchdk/ptpip-canon-helpers` on GitHub) does a similar UPnP pairing dance, but it's built for Canon **PowerShot/CHDK** cameras' Wi-Fi "Add a Device" flow — a different protocol/service than the EOS DSLR wired-LAN `WFTEOSSystemService`. Doesn't apply here.
- Even Canon's own official EOS Utility 3 hit real bugs: v3.16.11 hangs at 100% CPU browsing cameras on macOS Sequoia (known issue, fixed in v3.18.41+; Canon USA's 1DX Mark II page only lists old v3.13, and Canon Canada's download link is dead — used Canon Asia's support mirror instead: `asia.canon/en/support/0200721202`).
- Canon's "EOS Network Setting Tool" (separate app) turned out to be for configuring FTP/web-upload transfer profiles pushed onto the camera — **not** for EOS Utility pairing. Wrong tool, don't go down that path again.
- Correct pairing flow (in progress, not yet confirmed working end-to-end): camera must be in wired-LAN pairing mode showing "start EOS Utility on computer", EOS Utility must already be running/listening on the Mac, then the camera-side screen shows discovered computers to select and confirm — pairing is driven from the **camera's own screen**, not from any Mac-side menu (EOS Utility's File/Tool/View menus have no explicit "connect" action).

## Hardware/network quirks hit on the original dev Mac
On the original Mac (MacBook Pro, hostname Colbys-MacBook-Pro-2), the camera was connected via a USB-to-Ethernet adapter ("USB 10/100/1000 LAN", interface `en8`), not built-in Ethernet. That adapter was physically flaky — repeatedly disappeared from macOS entirely (not just link-down), needing reseating at both ends.

**Real footgun:** that adapter's network service was ranked *above* Wi-Fi in macOS's network service order. Once the camera gave the adapter link (even with just a private/manual IP and no real gateway), macOS started routing default internet traffic through it, killing real internet access. Fixed with:
```
networksetup -ordernetworkservices "Wi-Fi" <other services...>
```
If resuming Ethernet work with a USB-Ethernet dongle, check `networksetup -listnetworkserviceorder` first and make sure Wi-Fi outranks the camera adapter *before* plugging the camera in.

## Exposure increments: app can't set them, don't retry (2026-07-24)
Canon puts "exposure level increments" (1/3 vs 1/2 stop) on the body as custom function C.Fn I-1, and libgphoto2's PTP driver exposes no config for it — the only related knob is `customfuncex`, an opaque Canon hex blob. The camera reports *and accepts* only the values on whichever grid that C.Fn selects, so the app cannot invent the missing values: an app-side "1/2 stop" filter over a third-stop list leaves nothing but **whole** stops, because Canon's half-stop values (ISO 140/280, 1/45, 1/90, f/1.7, f/2.4) are absent from the third-stop list entirely. The reverse fails the same way.

So there is no app preference for this. `ExposureGrid` (in `CanonTetherCore`) instead *detects* which grid the body is on — median gap in stops between adjacent shutter/aperture values, ±0.09 tolerance — and the inspector shows every value the camera reports plus a small read-only readout ("1/3-stop increments"). ISO is excluded from detection on purpose: it follows a separate C.Fn ("ISO speed setting increments", 1/3 or 1 stop) and would skew the reading.

## Inspector + scopes (2026-07-24)
The right-hand column is `InspectorPanel.swift` (no longer inside `ContentView`): iOS-style inset
grouped cards — `SettingsSection` (caption + card + footnote), `SectionCard`, rows split into
Exposure and Image — with native Mac controls inside (real pop-up menus, semantic colours, tooltips).

**Crash gotcha (cost a full app crash on launch):** never pin an AppKit-backed control to a size
below its intrinsic one — `ProgressView().frame(height: 12)` wraps an `NSProgressIndicator` whose
minimum height is larger, so SwiftUI's `NSView.intrinsicLayoutTraits()` built min > max and
`validateDimension(min:ideal:max:)` trapped with **SIGILL / EXC_BAD_INSTRUCTION** a few seconds
after launch. The crash report points only at SwiftUI's layout engine, never at our code; find it by
looking for a frame/`fixedSize` clamped tighter than a platform control's intrinsic size.

Layout constraints worth knowing before touching it:
- A `.menuStyle(.borderlessButton)` Menu **ignores alignment inside its own label** (a leading
  `Spacer` does nothing), so `.fixedSize()` is what right-aligns the value column. That makes the
  menu rigid, so a long value squeezes the setting's *name* instead of truncating itself — hence
  the panel's 344 pt minimum width, and why only sections that have steppers reserve the 52 pt
  stepper gutter.
- A `frame(maxWidth:)` inside a `fixedSize`'d menu label reports the *max*, not the content width,
  so it can't be used to cap value width — it just truncates every row's name. Row values are
  instead capped by `rowLabel` at 24 characters, which keeps that rigid width bounded so it can
  never set a floor under the pane's minimum width and jam the divider.
- **HSplitView comes to rest at one extreme, never at `idealWidth`.** Whichever pane is greedy wins,
  and the inspector is: it rests at its **maximum** (560) and grows with the window, which is what
  keeps the vectorscope — square, so bounded by the column width — big enough to read. Giving the
  capture column `layoutPriority(1)` flips this, parking the inspector at its minimum instead; that
  was tried and reverted, since the scopes matter more than the extra photo width. Either way the
  divider only drags *away* from the resting end. Verified with synthetic drags, reading the
  splitter position back out of the accessibility tree.
- A greedy `ScrollView` sibling will happily eat a flexible scope: the vectorscope stayed ~250 pt in
  a 560 pt column until it was given a **definite** `frame(width:height:)` instead of an
  `aspectRatio` inside a flexible box.

`ScopesPanel.swift` draws a Resolve-style waveform (Luma / Parade / RGB, `@AppStorage`-persisted)
with the vectorscope stacked beneath it, measuring whatever the main viewer shows. The pair is
pinned to the bottom of the column, outside the settings scroll view, so it's always on screen.
`ScopeLayout` sizes both from the column's measured size, so they grow with the window and with the
divider; it also picks the raster resolution and how finely the photo is sampled. The maths is
Foundation-only in `CanonTetherCore/ScopeAnalysis.swift` (`ScopeRenderer`) and unit-tested.

Both scopes are accumulation plots brightened by `1 - exp(-gain · count)`, with gain derived from
the sample count (and, for the vectorscope, from cell area) so brightness never depends on the
resolution either side is rendered at. Three findings sit behind the current numbers:
- `vectorGain` is **1.5, not 1.8**: the furthest any sRGB pixel can reach is 100 % green/magenta at
  0.596 CbCr, so 1.8 threw them outside the graticule ring, clipped off the plot and silently lost.
- The trace is **colourised** — each cell drawn in the colour its position encodes (inverse Rec.709,
  luma chosen to saturate the top channel, which keeps neutrals white at the centre rather than
  black). Colour comes from the cell, not from the pixels landing in it, so a shadow and a highlight
  of one hue draw the same colour.
- Chroma spreads over a wide area, so a big vectorscope goes **stippled and dark** if it's fed like
  a small one. Three things fix that together: bilinear splatting of each sample across the four
  cells it falls between, a 0.55 gamma lift on the intensity curve, and — the one that matters most
  — raising the *source* sample with the plot size (`ScopeLayout.sampleSize`, 800 → 1280 px). At
  1280 px both scopes take ~70 ms off the main thread, which is nothing against the rate shots land.

When a trace looks wrong, check the photo before the renderer: `scratchpad`-style probes showed a
suspiciously dull plot was simply a dull frame (median chroma 0.08), while the yellow-backdrop
shots measure median 0.67 with rgb(248,248,0) out at 0.73 of the ring.

### Gamut boundary overlay (2026-07-27)
The vectorscope can outline a colour-space boundary (Scopes header → hexagon menu: None / sRGB /
Adobe RGB / Display P3, persisted in `@AppStorage("gamutOverlay")`). `ScopeRenderer.gamutBoundary`
computes each space's six primary/secondary vertices in the scope's own coordinates via
`Colorimetry` (primaries+white → RGB→XYZ, compose with sRGB's inverse, extended-sRGB gamma → Rec.709
Cb/Cr). The sRGB hexagon lands exactly where 100 % sRGB pixels plot (verified against the trace), so
it reads as an "inside = legal" line; wider gamuts' green corners reach ~1.3× the ring.

For this to be *meaningful* the trace must be able to exceed sRGB, so sampling is **extended-range
sRGB float** (`ScopeFrame.rgba` is now `[Float]`, not `[UInt8]`): wide-gamut content survives as
values outside [0,1] and plots past the sRGB hexagon. Two hard-won facts:
- **The camera's data is sRGB.** Embedded previews are sRGB-gamut, and ImageIO's RAW decode clamps
  to sRGB at every thumbnail size (a full `CGImageSourceCreateImageAtIndex` into a float context
  returns garbage). So on these files the trace stays inside sRGB by construction — the wider
  hexagons are correct reference geometry but only come alive if the body is set to shoot Adobe RGB.
  Don't chase this as a bug; it's the sensor/ImageIO pipeline.
- **A 32-bit-float `CGContext` needs `byteOrder32Little`** in its `bitmapInfo` alongside
  `.floatComponents`, or context creation fails and the buffer stays **all zero — a silently black
  scope**. This bit once; the probe that "verified" wide-gamut data had initialised its min/max to
  [0,1] and so masked the all-black buffer. Always measure a real mean, not just the range.

The scope is **always drawn at full/maximum size and never resizes between gamuts** (an earlier
version zoomed out by a `fit` factor to keep a wide hexagon in view — removed, the size-change was
disliked). A wide gamut's hexagon (Adobe/P3 green ~1.3× the ring) simply extends past the ring and
clips at the view edge, which reads fine as "this gamut is wider than the scope shows"; the trace,
being sRGB, never clips. Menu is None(="Off")/sRGB/Adobe RGB/Display P3. Tests: the `swiftc` harness
covers the float path (37 checks) and a separate colorimetry harness checks the vertices; XCTest has
gamut cases too (via `@testable import` for the internal `Colorimetry`).

## Projects = capture folders, switchable live (2026-07-27)
The capture folder *is* the project. Preferences → "Choose…" switches it at runtime
(`CameraViewModel.changeCaptureFolder`): the gallery clears immediately, then repopulates from the
chosen folder — empty for a new folder, the existing shots for one revisited. `ReviewModel`'s
`resetForNewProject()` runs first so the client monitor doesn't linger on an old-folder photo (its
`clientPinnedURL` fallback), then the `captures` change drives `sync`, which reloads that folder's
flags. **Flags are macOS Finder tags** (`URLResourceValues.tagNames` read / `NSURL
setResourceValue(_,forKey:.tagNamesKey)` write) — stored in the file's own
`com.apple.metadata:_kMDItemUserTags` xattr, no sidecar — which is the whole reason picks survive a
project switch and come back on return. Don't replace this with a sidecar/JSON scheme; that xattr is
the persistence.

**Switching projects no longer touches the connection (fixed 2026-09-11).** gphoto2 downloads into
its launch cwd, fixed at spawn, so `setCaptureDirectory` used to tear the shell down and reconnect.
That was written when a reconnect looked cheap; it isn't — on this body one can mean re-pairing from
the camera's own screen, which is not an acceptable price for choosing a folder mid-shoot. The cwd
is now a fixed **staging** folder (`GPhotoSession.stagingDirectory`, in Caches) and
`importDownloaded` moves each file into whichever project is current, so a switch is a variable
assignment. Staging also keeps half-written downloads and live-view frames out of the photographer's
folder entirely. Consequence: the capture folder is no longer validated at connect time, so an
unwritable folder surfaces at import instead — the shot is held in staging and the status says so,
rather than the connection failing.

## Testing gotcha
`swift test` dies with `error: Exited with signal code 11` on this Mac — a segfault in the XCTest
runner, not in the app code (confirmed 2026-08-19: `xcrun xctest` run directly against the built
`.xctest` bundle segfaults identically, so it is the environment, not SwiftPM's wrapper).

**Because of that the suite silently rotted**: by 2026-08-19 the XCTest files no longer even
*compiled* against the current API (`ExposureAnalyzer` had gained separate highlight/shadow/
near-white limits months earlier), and nothing surfaced it. GitHub Actions (`.github/workflows/
ci.yml`) now builds and runs the tests on a clean runner on every push, and also rebuilds the app
bundle and asserts the embedded gphoto2 has zero Homebrew references — the "works here, breaks on
the user's Mac" check that no local run can make. To verify logic, compile the sources plus a throwaway
`main.swift` directly with `swiftc` and run that. Two such harnesses proved out the project-switch
work: one exercises the Finder-tag flag round-trip on real files (tag lands in the xattr, no sidecar,
follows the file, reloads per-folder); one drives the real `CameraViewModel`+`ReviewModel` through
A→empty B→A, checking the gallery clears and repopulates with flags. When comparing URLs in these,
resolve symlinks — `contentsOfDirectory` returns `/private/var` while seeds are `/var`.

## NEVER probe port 15740 during pairing (2026-08-17)
The 1DX II **aborts its own wired-LAN pairing negotiation** if anything TCP-connects and
immediately closes on port 15740 mid-announce (ssdp:byebye → 3x mDNS probe → ssdp:alive, ~5-8s):
it `igmp leave`s both multicast groups and never becomes connectable, staying on "pairing in
progress" forever. This caused days of failed pairing that survived firmware 1.1.8 *and* a full
factory reset — the app's own `isReachable()` fast-reconnect probe was re-triggering the abort on
every retry. A real client that stays connected (gphoto2's `openShell`) is fine even mid-announce.
The guard lives in `GPhotoSession.swift`: `hasEverConnected` disables the probe until the session
has paired once, and 5 consecutive probe refusals clear it again (a camera refusing 15740 at an
ARP-vouched address is re-pairing). Do not "optimize" reconnects by adding any probe/healthcheck
that opens-then-closes 15740 without this gating. Also: a rebuilt binary does nothing until the app
process is actually quit and relaunched — compare `ps -o lstart` against the binary's mtime before
concluding a fix failed.

## The camera does not always announce itself — solicit it (2026-08-17)
**A silent camera is not a broken camera.** The body can sit fully powered, on its manual IP, and
answering pings in 0.2 ms while sending *nothing* unsolicited — no gratuitous ARP, no announcement.
Since `networkCameraIP()` reads the ARP table, and the ARP table only lists hosts this Mac has
actually exchanged packets with, the app was blind to it: nine minutes of "waiting for camera"
across three power cycles and a battery pull, with the camera reachable the whole time. One `ping`
populated ARP and the app connected within seconds.

So `cameraIP()` now *solicits* (see `solicitCamera`): pings the last address the camera answered at
(persisted in UserDefaults) plus neighbours of this Mac's own link-local address. **ICMP is safe
during pairing — a TCP probe is not.** The footgun below is specifically connect-then-close on
15740; a ping was verified live against a mid-pairing camera with no disruption.

Diagnostic lesson worth keeping: "link active, zero inbound packets" reads like a wedged device and
isn't. Before concluding a network device is dead, *address* it (ping it, ARP for it) — passive
observation cannot distinguish "absent" from "quiet". `netstat -ib` deltas and `ifconfig <if> |
grep status` tell you about the link; only a solicited reply tells you about the device.

## Bonjour discovery: investigated and rejected (2026-08-17)
The camera **does** advertise `_ptp._tcp` (instance name `ICPO-WFTEOSSystemService<serial>`, the
same Canon service seen in the July UPnP investigation) — `dns-sd -B _ptp._tcp local.` finds it
immediately. But **resolving that service to an address always fails**: `NetServiceBrowser` reports
`didFind` and then `didNotResolve` with `NSNetServicesTimeoutError` (-72007) after an 8s timeout,
and `dns-sd -L` returns nothing either. The body announces its PTR record but won't answer the
follow-up SRV/A queries, so mDNS can tell you a camera exists and never tell you where it is.
Discovery therefore stays on the ARP table (`arp -an`, see `networkCameraIP`). Don't rebuild a
Bonjour path expecting faster discovery; the announcement is real but useless for addressing.

## "Camera busy" is us, not the camera (2026-08-17)
The body reports **busy and locks its own dials whenever the app polls hard**. It isn't a Canon
policy about tethering — EOS Utility manages both ends fine. The old tether watch asked
`wait-event-and-download 50ms` on a 30ms loop, i.e. ~12 commands/second, leaving no idle moment in
which the camera could accept input. The listening window is now **adaptive** (`tetherWindow`):
50ms while frames are arriving so bursts stay immediate, 1s once shooting goes quiet. Crucially a
longer window is *not* slower listening — gphoto2 downloads a frame the instant the event arrives
either way, and only the app's notification waits for the window to close — so the cost is up to a
second of gallery delay on an idle body-shutter shot, and the gain is a camera usable in the
photographer's hands. A manual "stop polling" button was built and then **removed**: needing to
press something is not the app working as intended, and adaptive listening made it unnecessary.

**Discovery must be self-healing and must log.** Observed 2026-08-19: after a dropped session the
reconnect loop ran **19.5 hours** without once logging "found camera", and a fresh process
connected in 10 seconds — the app appeared to need quitting and reopening to reconnect. Discovery
logged nothing about what it solicited or what ARP held, so the cause could not be established
after the fact. It now logs both (rate-limited), sweeps neighbouring addresses every cycle once the
remembered address stops working (a camera back on a different self-assigned address is otherwise
invisible forever, since this body doesn't reliably announce itself), and every ~120 failed cycles
restores the state a relaunch would give it: `closeShell`, `hasEverConnected = false`, fresh
solicit rhythm, cleared buffer.

**Batch multi-command reads.** A settings read is five `get-config`s; with one lock acquisition
each, every one queued behind a full tether window — the read cost ~5s and polls landed 6.3s apart,
so a dial turned on the body reached the inspector six seconds later. `withCommandLock` +
`sendCommandLocked` take the lock once for the whole batch (one wait, five fast commands), which
also holds the camera for a single contiguous window instead of interleaving five times. That made
a 1.5s poll affordable. Verified live: shutter changes made on the body now appear with no
`set-config` behind them, ~1.6s apart.

## Live scopes (2026-08-17)
The waveform/vectorscope measure the live view feed while it's running, not just captures —
`ScopeSampler.sample(_ image: CGImage,…)` shares the same float pipeline as the file path, so a
live reading and the reading off the resulting capture are comparable rather than two different
measurements. Sampled a few times a second at a smaller size (`liveScopeInterval`,
`liveSampleSize`), because exposure doesn't change 8×/second and the plot has to be *read*.
`ScopesPanel` holds `LiveViewFeed` as a **plain reference, not `@ObservedObject`** — observing it
would reinstate the per-frame invalidation described below.

**Never publish live view frames from `CameraViewModel`.** They live on their own `LiveViewFeed`
object. On the shared view model, each frame invalidated the toolbar, inspector, filmstrip and the
client review window — re-running the filmstrip's "good shots only" filter across the whole session
8×/second.

## Live view (2026-08-17)
`capture-preview` over the persistent shell, looped: each frame lands as a JPEG in the shell's cwd
(the capture folder, since the interactive shell ignores `--filename`), is read, **deleted
immediately**, and yielded as `Data` on `liveViewStream()`. Deleting matters twice over — a preview
is not a capture and must never reach the gallery, and leaving the file there makes the next frame
hit gphoto2's overwrite prompt. Stranded frames (crash mid-stream) are swept on stop and filtered
out of `loadExistingCaptures` by the `capture_preview` prefix.

The tether watch keeps running during live view on purpose: frames and camera-shutter downloads
interleave over the one shell via the command lock, which costs frame rate but means a shot fired
while composing is still captured. Frames are decoded off the main actor (`Task.detached`) — at
streaming rates, decoding on the main thread stutters the whole UI.

## Focus stacking (2026-09-11)

Toolbar → "Focus Stack" opens `FocusStackPanel`, a sheet: shoot a focus bracket, merge it to one
full-resolution all-in-focus TIFF beside the frames. Three layers, split so the maths is testable
without a camera:

- `CanonTetherCore/FocusStack.swift` — `StackImage` (interleaved float, any channel count) plus the
  Gaussian/Laplacian pyramid. Deliberately **not** `ScopeFrame`: the scopes measure a small display
  snapshot, stacking mutates real pixel data level by level.
- `FocusStackMerge.swift` — pyramid fusion, plus the `CoverageMap` ("which frame won where").
- `FocusStackAlign.swift` — `SimilarityTransform` (centre-anchored scale + translate) and the
  neighbour-chained registration.
- `FocusStackPlan.swift` — bracket arithmetic, `FocusStep`/`FocusDriveCapability`, and
  `FocusStackCritique` (advice for the *next* bracket).
- `CanonTetherLib/FocusStackRenderer.swift` — ImageIO decode, strip-wise merge, TIFF out.
- `FocusStackModel.swift` — its own `ObservableObject`, owned by `CameraViewModel` but separate from
  it for the same reason `LiveViewFeed` is: a bracket publishes on every frame and nudge, and a
  merge many times a second, which would otherwise invalidate toolbar/inspector/filmstrip throughout.

### Focus is open-loop — there is no position to read
Canon's PTP gives exactly one focus control, the vendor action `/main/actions/manualfocusdrive`,
taking Near/Far × 1/2/3. **Nothing reports where the lens actually is**, before, during or after. So
a bracket is a *count of nudges*, not a range between two distances; the settle time is a timeout,
not a handshake; and the only feedback loop is `FocusStackCritique` reading the coverage map after
the merge. The sequencer always walks focus back the same number of nudges on finish, error *or*
cancel — leaving the lens parked mid-rack after an abort is what makes a failed attempt expensive.

**Live view is started for the bracket if it isn't already running.** Focus drive is a live-view-mode
operation on this body; without it a bracket silently produces N identical frames, which is the worst
possible failure because it looks like it worked. `FocusStep.choice(for:in:)` matches the body's
advertised choice list on direction+magnitude rather than an exact string, since the spelling has
varied between libgphoto2 versions, and `isDrivable` requires *both* directions — a body listing only
"None" has the property but cannot drive.

**Not yet verified on this body.** The capability is probed at runtime over the session's existing
shell (`GPhotoSession.focusDriveCapability`) and the panel reports the three honest states rather
than assuming support. A second `gphoto2` was deliberately *not* run to check, since the app held a
live PTP/IP session — and per the pairing notes above, a forced reconnect can cost a re-pair from the
camera's own screen. Confirm with the panel's "Re-check", and read `~/Library/Logs/CanonTether.log`
for the parsed capability.

### Why the merge is built the way it is
Picking the sharper *pixel* seams and haloes. Instead each Laplacian level blends by **smoothed local
energy** (`selectivity = 4`), so a focus boundary crossfades over that band's own scale. Three
findings are load-bearing and were each caught by the harness, not by eye:

- **Energy must be pooled over a neighbourhood before comparing.** A single coefficient is noise-
  dominated; a blurred frame's noise beats a sharp frame's flat region pixel-for-pixel.
- **The base (coarsest) level is a plain average, never a contest.** Defocus barely touches the
  lowest frequencies, so there is no signal to choose on, and choosing anyway makes large flat areas
  take the brightness of whichever frame won — banding across skies and backdrops.
- **Coverage is read off the *finest* band, then pooled** — not off a mid level. Defocus is a
  high-frequency phenomenon: measured, a mid-level read attributed only ~67% of a synthetic
  half-blurred pair correctly, because by then the two frames carry nearly the same energy.

### Full resolution means strips, not one big buffer
A 20 MP frame is ~240 MB as interleaved RGB float, and the merge needs every frame resident *plus* a
pyramid each — a ten-frame stack asks ~6 GB naively. So: decode each frame **once** to a flat 16-bit
scratch file (decoding a CR2 is the expensive step; doing it per-tile would be fatal), align on
640 px previews and rescale the transforms, then merge in horizontal strips of 512 rows with **192
rows of overlap discarded each side**. The overlap must exceed the pyramid's reach (`2^levels`,
hence `pyramidLevels = 6`) or a seam appears at every strip boundary — there is a regression check
for exactly this, using a test pattern with horizontal sharpness bands so the strip edges are
guaranteed to cut through focus transitions.

Two CoreGraphics traps cost real time here:
- **There is no 16-bit-per-component `CGContext` without an alpha channel.** Asking for
  `CGImageAlphaInfo.none` at 16 bpc returns nil and the decode silently fails; draw into
  `noneSkipLast` RGBA16 and pack down to RGB.
- The strip **coverage accumulator must derive its row scale from each strip's actual band height**,
  not the nominal one. The first and last strips are shorter (overlap on one side only; truncated by
  the image edge), and assuming the nominal height slid the whole coverage map against the image —
  which showed up as bands being attributed to the neighbouring frame.

Colour ceiling: per the gamut notes above, ImageIO's RAW decode clamps to sRGB, so the merged TIFF is
sRGB-gamut 16-bit. That is the decode path's limit, not a choice made in the renderer.

### A bracket is one capture, not twelve (2026-09-11)
The bracket's frames are **never shown in the filmstrip** — a dozen near-identical rack-focus frames
are not a dozen photographs, and listing them buries the real shots. Instead:

- `GPhotoSession.stackGroupDirectory` is set for the duration of a bracket. While it is set,
  `importDownloaded` moves every downloaded frame into that folder *and skips the
  `captureContinuation.yield`* — which is what keeps them out of the gallery. This deliberately also
  captures a frame fired from the body's own shutter mid-bracket: a shot taken at one of the
  bracket's focus positions belongs with that stack.
- The folder is `<stamp> Focus Stack` in the project root (`CaptureLocation.stackFolderName`),
  sharing the capture filename stamp so it sorts among the shots around it. The merged image goes
  *inside* it as `<stamp>-stack.tif`.
- **Merging is automatic** once a bracket finishes (`FocusStackModel.startBracket` calls `merge()`).
  It has to be: the frames are hidden, so an unmerged bracket is a capture that produced nothing
  visible. The panel's Merge button is now only a retry for when that automatic merge failed.
- `FocusStackModel.onStackMerged` hands the finished TIFF to `CameraViewModel.registerMergedStack`,
  which is how a stack becomes a capture for the rest of the app. `loadExistingCaptures` reaches one
  level into each stack folder for exactly that one file, so stacks survive relaunch and project
  switches. A folder with no merged image yet (interrupted bracket) contributes nothing.

Verified with a `swiftc` harness that drives the real `CameraViewModel` over a seeded project
(ordinary shots + a finished stack + an interrupted stack + a stranded preview frame): 14 checks,
confirming the merged TIFF is listed and the source frames are not. Note `CaptureLocation` lives in
`CanonTetherLib`, which the XCTest target does **not** depend on — wiring that up would pull SwiftUI
into the test bundle, which is a risk to a CI signal that currently works, so it was left alone.

### Direction: default is *away* from the camera (2026-09-11)
The first build defaulted to stepping toward the camera and buried direction inside a six-way step
menu ("Fine — nearer"). A real test bracket was shot with focus already set near and racked further
in, off the subject — and nothing about that looks wrong while shooting. So: the default is now
`farSmall`, direction is its **own** control ("Focus moves: away / toward camera"), and the summary
line says where to put focus first. The defaults key is `focusStackPlan.v2` because v1's wrong
direction had already been persisted, and `loadPlan` no longer writes back what it reads — otherwise
a plan the photographer never touched gets saved on first launch and pins them to whatever the
default was that day.

### Ranging: depth is measured in counted nudges (2026-09-11)
`FocusRange` (Core). **There is no focus position to read**, so depth cannot be expressed in
millimetres or focus distance — but a signed *count of nudges* is exact, and it is the same unit the
bracket walks, so a marked range reproduces precisely when shot. Mark near, rack while the app
counts, mark far; `FocusRangePlanner` turns span + overlap into the plan, and `startBracket` walks
focus to the near mark first (a marked range is meaningless if the bracket doesn't start there).

- **A range is only valid for the step magnitude it was measured at.** Canon never documents how
  Near 1/2/3 relate, and it differs by lens, so counts at one size cannot be converted to another.
  Changing step size therefore *retires the marks* rather than rescaling them into a number that
  would look authoritative and be wrong.
- **`FocusOverlap` is not a percentage of depth of field** — nothing here knows the DOF (aperture,
  focal length, subject distance, focus throw; the camera reports none of it in nudge terms). It is
  literally nudges-between-frames, presented as a tightness. Default is `maximum` (a frame at every
  step): gaps cannot be fixed afterwards because the missing focus was never recorded, while extra
  frames only cost time.
- **Auto-find** sweeps ±10 nudges scoring live view with the existing `FocusAnalyzer`, and
  `FocusScanReader` takes the run around the peak that clears **60% of the scan's own peak** —
  relative, because absolute sharpness depends entirely on subject texture. It walks outward from
  the peak rather than taking everything above threshold, so a second object can't stretch the range
  across a gap; a flat scan (<8 points of contrast) returns nothing rather than guessing; and a run
  reaching the window edge is flagged as a floor, not the whole subject. The scan always walks focus
  back to where it started, including on cancel — the cursor arithmetic depends on it.
- The panel's live view is its own `RangeLiveView` observing `LiveViewFeed` directly, so frames
  don't re-render the whole sheet several times a second.

Covered by `Tests/CanonTetherTests/FocusRangeTests.swift` and the harness (105 checks total).

### The command lock is the cost of a focus nudge, not the camera (2026-09-11)
Measured on the wire: one `set-config manualfocusdrive` completes in **21 ms**. But consecutive
nudges landed **1.1 s apart**, and the log says why — `command lock: capture-preview waited 1.0s`
against every command. One-lock-per-nudge made each one queue behind a full tether listening window.
This is exactly the batching problem `fetchSettings` already documents, and focus drive simply
hadn't been given the same treatment. `nudgeFocus` now takes the lock **once for the whole rack**
(5 steps: ~5.5 s → ~2 s; 10 steps: ~11 s → ~2.8 s), and pays the settle only at the end — settling
matters before something *reads* the result, not between two nudges going the same way.

The same bug broke auto-find in a way that looked like a bad algorithm. The scan read
`liveView.image` after each nudge — but the feed's next frame was still queued behind that same
lock, so **every sample scored a frame captured before the lens moved**, producing a focus curve
offset from reality. `GPhotoSession.scanFocus` now runs the entire sweep under one lock acquisition,
captures its own preview *immediately after* each nudge inside that lock (`fetchPreviewLocked`), and
pauses the live-view loop so it isn't competing for the lock it depends on. A stale frame is now
structurally impossible rather than merely unlikely.

### Focus distance: lens-dependent, and this lens doesn't have it (2026-09-11)
Canon records `FocusDistanceUpper`/`FocusDistanceLower` in MakerNotes ShotInfo (indices 19/20, cm).
Parsed straight out of a real bracket's CR2s: **both are 0 in every frame** with an EF 85mm f/1.8
USM, which has no distance encoder (a 1992 design predating E-TTL II distance reporting). The parse
was validated by checking ShotInfo's ISO and aperture against the standard Exif tags in the same
file, so the zeros are real, not misalignment.

So focus distance cannot be the basis of ranging: it is a **per-lens** capability, and even where a
lens supplies it the value is post-capture EXIF, coarse, and a near/far bracket rather than a
position. Counted nudges (`FocusRange`) stay the primary mechanism. `GPhotoSession.logConfigList`
dumps the body's whole config tree to the log on first capability probe, flagging any
focus/distance/lens path, so the "is anything available live over PTP?" question can be answered
from evidence — running a second `gphoto2` to check is not an option while the app holds the camera.

### CONFIRMED: focus drive works; the shutter's autofocus was undoing it (2026-09-11)
Settled by measurement on the camera (`Test Drive` in the panel → `diagnoseFocusDrive`), scoring
live-view sharpness after racking 20 coarse steps each way:

    start                     score 79
    after 10 toward camera    score 79   (pixel delta 0.003 — noise)
    after 20 toward camera    score 79
    back at start (20 away)   score 11   (pixel delta 0.071)
    after 10 away             score 11
    swing 68 → the lens is moving

So `manualfocusdrive` was working the whole time. Two separate things made it look broken:

1. **`capture-image-and-download` autofocuses first.** When AF fails (focus racked off the subject)
   the shot is refused — "Canon EOS Auto-Focus failed, could not capture". When it *succeeds* it is
   worse and silent: it pulls focus back onto the subject, cancelling the nudge, so every frame of
   the bracket lands at the same focus. Brackets now fire via `eosremoterelease` instead, which
   releases the shutter without AF (`captureWithoutAutofocusOnce`), collecting the frame with an
   explicit `wait-event-and-download` in the same lock.
2. **End stops are invisible.** In the run above the lens was already at its minimum focus distance,
   so 20 "Near" steps did nothing at all. The cursor in `FocusRange` counts nudges *sent*, not
   nudges that moved anything, so racking into a stop silently desynchronises it from the lens.
   Autofocus onto the subject before ranging so the lens sits mid-range.

Also calibrated here: 20 coarse (magnitude 3) steps take a subject from sharp to unrecognisable on
an EF 85/1.8, so coarse is far too big a step for a real stack — fine steps, 10–30 of them.

**Two measurement lessons.** The first version of this diagnostic drove only *away* from the camera,
which cannot distinguish "command ignored" from "already at that end stop". And it judged movement
by mean pixel difference, whose noise floor on live-view JPEGs (~0.007) is the same size as the
signal — it reported "MOVED, difference 0.0115" for frames that had not moved. Scoring *sharpness*
separates them by a factor of seven. When a metric's noise floor is the same order as the effect,
it produces confident wrong answers, which is worse than no answer.

### Bracket cycle time: 8.3 s → ~3 s per frame (2026-09-11)
First working bracket measured 8.3 s between frames. Where it went, and what each fix was worth:

- **~4 s: `wait-event-and-download 6s` ran its full six seconds** even though the RAW lands after
  about two — it collects events until the window expires, it does not return on the file. Now
  `waitForDownloadLocked` polls in 400 ms windows and returns the moment a filename appears. We
  already hold the lock, so the extra commands cost nothing.
- **~1.2 s: the inter-frame nudges were unbatched** — a lock acquisition *and* a full settle per
  nudge, three times a frame. They now go through `nudgeFocusInner` (one lock, one settle at the
  end): the lens only has to be still by the time the next frame is taken.
- **The return leg was the same mistake at bracket scale.** Walking back 21 steps at a lock and a
  settle each roughly doubled the duration of the whole bracket, for cleanup nobody watches. Also
  batched now.

**Bug the same log exposed: `Press Full AF` was being used to fire the shutter.** `releaseValues`
matched "press full" loosely against this body's list `["None", "Press Half AF", "Press Full AF",
"Press Half MF", "Press Full MF", "Release Half", "Release Full", "Release"]` and picked the
**autofocus** variant — reintroducing the exact behaviour this capture path exists to avoid. The MF
variants are now matched first and explicitly, and an AF fallback is logged as a warning. When a
choice list contains near-identical strings, match the distinguishing token, not a prefix.

First confirmed-good bracket (8 frames, fine steps, away from camera): sharpness 17.7 → 5.3 with the
sharp region migrating across the frame — a real focus rack, end to end.

### End stops are invisible and MUST be measured (2026-09-14)
The failure that kept producing identical brackets after auto-find. At an end of focus travel the
camera **still accepts and acknowledges every nudge**; nothing reports that the lens didn't move. So
a scan that walks 10 steps toward the camera, stalls against the near stop after 3, and then walks
10 back, ends up 7 steps *beyond* where it started — hard against the far stop. The bracket then
shoots a dozen frames there, all identical. Observed exactly this: auto-find, then a bracket whose
every frame measured sharpness 38.2–38.9 with the same peak tile (noise).

Both scan legs and interactive racking now **verify movement**: `previewSharpness` is compared
before and after every chunk of ~3 steps (`FocusMovement.moved`), and driving stops when sharpness
stops changing. Only steps that actually moved the lens are counted, so `FocusRange`'s cursor stays
tied to reality and the symmetric walk home lands where it started.

**The first attempt at this used pixel difference and was worthless** — it reported "stalled" in
both directions at once, which is physically impossible. Measured on real brackets: frames three
focus steps apart differ by 0.0048 in mean luma, frames where the lens never moved differ by
0.0039. The same number. Defocus is high-frequency, so any whole-frame average (or small thumbnail)
washes out exactly the signal being measured. Sharpness on the same frames: 6.5–20% change when
moving, ≤0.35% when static. `FocusMovement.minimumRelativeChange = 0.02` sits an order of magnitude
clear of both.

An unmeasurable reading reports **moved**, deliberately: a false stall mis-counts the range and
corrupts everything downstream, while a false "moved" merely keeps driving, and a static bracket is
caught by `FocusStackDiagnostics` at merge time.

**Never count a focus nudge as movement without evidence.** The camera's acknowledgement means the
command was received, nothing more.

`FocusStackDiagnostics.framesAreStatic` is sharpness-based too, for the same reason — it was
originally written on pixel difference, which cannot separate a real rack (0.0048) from a static
bracket (0.0039). Validated on both real brackets: the 15-frame static one reads 38.04→38.52 and is
flagged; the 8-frame rack reads 19.71→7.62 and is not.

### The live-view preview is too soft to measure focus on — scan magnified (2026-09-14)
The finding that explains why auto-find never worked. Instrumented sharpness through a real scan:

    start                0.719
    toward 0..3          0.711  (change 1.1%)
    toward 3..6          0.714  (change 0.4%)
    sweep offsets 0..4   0.715, 0.727, 0.743, 0.730, 0.719   ← a real peak at offset 2

The lens **was** moving and there **was** a focus curve — but at sharpness ~0.72, where the same
lens on an actual capture measures 17–38. Canon's fit-to-frame live view is small and heavily
processed, and defocus is a high-frequency effect, so there is almost nothing left to measure: a
real focus step moves the reading about 1%. Every threshold in this file drowns at that level, and
`FocusAnalyzer.evaluate` compresses it further (0.719 → score 19.4, 0.743 → 19.9), so
`FocusScanReader.minimumContrast` could never be met however long the sweep ran.

`scanFocusInner` now sets `eoszoom` to **5×** for the duration — a 1:1 crop of the centre, vastly
more high-frequency detail, and the same thing a photographer does by eye — restoring fit afterwards.
Stall detection is **gated on magnification succeeding**: unmagnified, every chunk looks flat and the
scan aborts before it starts, which is exactly what was observed (`stalled after 0 steps toward the
camera` immediately followed by `stalled at offset 1`, in the same scan — physically impossible and
the tell that the metric, not the lens, was the problem).

**Two readings that contradict each other are a broken metric, not a broken camera.** Both times
that has happened here (a "MOVED" verdict on unmoved frames; stalling in both directions at once) the
fault was measuring the wrong thing, and both times the fix was more signal rather than a tuned
threshold.

### Develop the scan OFFLINE against a recorded focus map (2026-09-14)
Tuning auto-find against the camera meant a full round trip per change — rebuild, relaunch, rack,
sweep, read the log — and the scan needed a dozen. The fix is a **focus map**: the panel's
"Record Map" button (`GPhotoSession.recordFocusMap`) walks the lens across its travel capturing one
live-view frame per step into `Focus Map <stamp>/step_<offset>.jpg`. A simulator then replays any
strategy against those real frames in a second. Build the map once per setup; iterate freely.

Two things the simulator found immediately, that months of camera round trips had not:

- **`maxClimb = 36` was stopping the climb 15–30 steps short of the peak** whenever it started from
  the far side. Raised to 110 — it is a runaway guard, not a design limit.
- **`FocusScanReader` returned a span of ZERO on a realistic subject.** It walked outward from the
  peak and stopped at the first below-threshold sample, and a real subject is several surfaces at
  different depths whose curve dips between them. Rewritten to take the above-threshold *run*
  containing the peak, tolerating dips of up to `gapTolerance = 4`, with `thresholdFraction`
  lowered 0.6 → 0.25.

**Synthetic test data must model depth of field.** The first generator placed discrete planes with
no DOF, so each was sharp at exactly one focus offset and the curve was a row of spikes — nothing a
lens produces. It made a correct algorithm look broken. Real subjects occupy a span of focus
positions and stay acceptably sharp for a few steps either side.

### Where a stack's wall-clock time actually goes (2026-09-14)
Timed end to end on a real 5-frame run, then attacked in order of size:

- **3.4 s per frame is a live-view preview, and it has to stay.** Taking a still **drops live
  view**, and focus drive does nothing without it, so something must restore it between frames.
  `set-config /main/actions/viewfinder=1` was tried, to avoid shipping a JPEG nobody looks at — it
  worked briefly and then **poisoned live view**: `capture-preview` started returning
  `*** Error (-1: 'Unspecified error')`, the feed hit its three-error limit, shut down and would not
  restart, because the camera and gphoto2 end up disagreeing about whether live view is running.
  Reverted to pulling a preview and discarding it. Do not reintroduce `viewfinder` without a way to
  prove the feed recovers afterwards. The bracket does still pass `verify: false`, skipping the
  measure-and-compare (end-of-travel is caught by the static-frame check at merge, for free).
- **0.6 s per frame was waiting for that frame's download** before focus could move. It doesn't have
  to be serial: the camera buffers. The bracket now fires every shot back to back and
  `drainDownloadsLocked` collects them afterwards, overlapping transfer with the next focus move.
- **The merge was 59 s single-threaded.** Strips are independent by construction — that is what the
  overlap is for — so they now run through `DispatchQueue.concurrentPerform`. 59 s → 22.7 s on 8
  cores, byte-identical output. Each worker reopens its own `ScratchPlane` handle: `readWarpedBand`
  seeks, so a shared handle across threads interleaves reads and returns scrambled rows.
- **`nudgeFocus` was not covering the walk to the near mark**, which happens in the model before the
  bracket — so that leg still fought the tether watch (`wait-event-and-download 1s waited 6.4s`).
  Now wrapped in `withTetherPaused` too.

### Position the lens by LOOKING, not by counting (2026-09-15)
The failure that made every other number a lie. Focus position was tracked by counting nudges sent —
open-loop — and a nudge the camera accepts at an end of travel moves nothing, so the count runs ahead
of the lens permanently. Proven by matching a bracket's frames back against its own sweep: the
bracket had been told to shoot **−48…44** and actually shot **+105…+11**. The subject was never
photographed, while the range, the coverage percentage and every log line looked correct.

The sweep already photographs the whole range, so its frames are labelled pictures of each offset.
`GPhotoSession.seekToOffset` compares a live preview against them (cosine similarity of tile
sharpness), reads off where the lens actually is, drives the error out, and looks again. Correlation
against the right frame measured 0.99 on real data, and survives 15% tile noise in the harness.

**Every measurement in this feature was correct and expressed in coordinates that had drifted.** No
amount of improving the depth map, the clustering or the thresholds could have fixed it — and
several rounds were spent doing exactly that. When results are wrong but every intermediate number
looks right, suspect the coordinate system, not the arithmetic.

### The sweep must measure the SAME FRAME the photographer drew on (2026-09-15)
The subject box is drawn on the fit-to-frame live view; the sweep was magnifying to 5× before
sampling. Those normalised box coordinates are meaningless against a centre crop, so the depth map
was measuring a different part of the scene than the box described — which is why ranges kept coming
back too narrow with the ends of the subject soft, through several rounds of threshold tuning that
could never have fixed it. Spotted by the photographer noticing the preview was punched in
mid-sweep, not by any of the measurements here.

Magnification was introduced when the measurement was *whole-frame* sharpness on a soft preview and
needed the signal. Per-tile analysis does not: each tile is read on its own terms. Both `scanFocus`
and `recordFocusMap` now hold the camera at 1× — the recorder especially, since a map is only useful
for replaying the real thing if it sees what the real thing sees.

**When a subsystem is given a region of interest, every stage must agree on the coordinate space.**

### Stop the sweep on TILES, not on aggregate sharpness (2026-09-15)
A sweep ended after 27 samples with `9 tiles pinned at the edge — subject may extend beyond it`,
giving a 12-step range for a subject that plainly ran further; the merged stack had its far end soft.
Two mistakes compounded:

- **The stop criterion was aggregate sharpness over the centre of the frame.** That is dominated by
  whatever is brightest and most textured, so it peaked and fell while individual tiles were still
  sharpening. A part of the scene still coming into focus is a part not yet measured. The sweep now
  also tracks how many tiles reach a new best each sample and will not stop while more than
  `scanImprovingTileFloor` are still improving.
- **The extension loop was gated on the sweep not having stopped early** — so a premature stop
  disabled the very check meant to catch it. It now runs regardless, and extends when tiles are
  still sharpening as well as when the aggregate peak sits at an edge.

**Whole-frame sharpness is the wrong measure whenever the scene has depth.** It misled the *diagnosis*
too: a bracket measured 19.6–19.8 across every frame and looked static, while a per-tile check showed
different tiles peaking in frames 2, 4, 7, 8 and 10 — focus had moved fine. Measure per tile.

### The bracket must WAIT for live view between frames (2026-09-15)
A stack came back as eleven identical exposures — sharpness 19.586–19.666 across the whole bracket —
while the log showed every focus nudge being sent and acknowledged. Taking a still drops live view;
`armLiveViewLocked` pulled **one** preview to bring it back and ignored failure. Right after a shot
the camera is busy writing and refuses `capture-preview`, so live view stayed down, and focus drive
does nothing without it. The bracket nudged between every frame and the lens never moved.

It now retries (up to `liveViewArmAttempts`) until a frame actually returns, and **fails the bracket
loudly** if it cannot — stepping a lens that cannot move only produces a stack that looks fine until
it is measured.

**This also reverses the fire-everything-then-drain optimisation.** Firing back to back keeps the
camera writing continuously, which is exactly the state in which it refuses the previews focus drive
depends on. Each frame is now collected before the next focus move. It was faster on paper and
produced identical frames in practice; a bracket of identical frames is not a saving.

### Stopping live view is not the same as ending it (2026-09-15)
Cancelling the preview loop only stops *this side* asking for frames. The camera stays in live-view
mode — mirror up, optical viewfinder blacked out — and libgphoto2's Canon driver engages the body's
**UI lock** on entering live view, so its buttons are dead as well. Neither is undone by cancelling
a loop, which is why the camera kept feeling "partially held" after live view was quit, with the
viewfinder and shutter unusable.

`releaseCameraToPhotographer` sets `viewfinder=0`, then `uilock=0`, then cancels autofocus — in that
order — and runs when the preview loop stops, when the focus-stacking panel closes, and after every
bracket. Closing the panel releases the camera **before** the busy check, since a merge is CPU work
on this side and has no claim on the body.

Note this is the same `viewfinder` config that poisoned live view when used to *enter* it
repeatedly mid-bracket. Using it once to *leave* is the documented counterpart and is a different
thing; entering is still done with `capture-preview`.

### NEVER leave anything held on the camera (2026-09-15)
`set-config /main/actions/autofocusdrive=1` engages autofocus and **holds** it — there is a matching
`/main/actions/cancelautofocus` for exactly that reason. Firing it without the cancel left the body
driving AF indefinitely: unresponsive to the app *and* to its own buttons, recoverable only by
killing the session. The same class of mistake as leaving the shutter half-pressed, which killed the
PTP link earlier the same day.

Focus is now taken with a **shutter half-press** (`Press Half AF` → `Release Half`), which is what a
photographer does and which unambiguously ends itself, followed by `cancelautofocus` regardless.
`releaseCameraControls` (release → `None`, then cancel autofocus) runs when the focus-stacking panel
closes, and a `cancelautofocus` runs after every bracket however it ended.

**Any camera action that can be *held* needs its release wired in before it is ever called.** A
held state is invisible from the app — it looks like a camera that has stopped responding, and the
photographer has no way to tell it apart from a crash.

### The UI was discarding frames the camera was sending (2026-09-15)
The real cause of "live view doesn't come back", after several wrong diagnoses. The session was
streaming — **2,550 frames at 20 ms** — while the panel sat on "Waiting for live view…". The frame
consumer filtered on the view model's own flag:

    guard self.isLiveViewOn else { continue }
    self.liveViewFeed.update(image)

and `restartLiveView` raised that flag *before* stopping the session. Stopping publishes "live view
inactive", whose observer sets the flag back to **false** — so every frame that followed was thrown
away by the app itself.

Two changes. The flag is now raised **after** the restart completes. And the consumer treats an
arriving frame as proof rather than filtering on intent: the flag is a *request*, frames are the
*fact*, so any future desync self-heals instead of silently blanking the feed.

**Frames arriving must never *set* the "live view is on" flag.** Tried as a self-healing measure,
it backfired at the one moment that matters: decoding is asynchronous, so a frame already in flight
lands after a stop and switches the flag back on — leaving the app showing LIVE over a stale frame
with nothing running. Fix desync at its source instead.

**A symptom that survives several plausible fixes is usually being diagnosed at the wrong layer.**
This was chased through the camera (refusing previews), the session (loop stopping itself), the
scheduler (merge starving the decode) and a stale flag — all real problems worth fixing, none of
them *this* one, which was in the last thirty lines of the pipeline.

### Ask what is running; do not trust a flag (2026-09-14)
After a bracket the feed was left dead with the panel showing "Waiting for live view…" even though
recovery had reported success. It *had* succeeded — live view restarted, then the loop died partway
through the merge, and the post-merge retry was gated on a `liveViewRestored` flag recorded a minute
earlier, so nothing looked again. `GPhotoSession.liveViewIsRunning` reports whether the loop actually
exists, and the end of the merge — the moment the photographer expects to shoot again — checks that
rather than the flag.

The merge also runs at `.utility` on `activeProcessorCount - 2` workers. Saturating every core at
`.userInitiated` starved the live-view decode, freezing the feed for the whole merge: frames were
arriving and none were being drawn, which is indistinguishable from a dead feed and was reported as
one twice.

### The sweep does not walk home; the bracket runs in whichever direction is nearer (2026-09-14)
The scan used to finish by walking all the way back to where it started, after which the bracket
walked out again to the near mark — roughly **90 steps of travel for nothing**, on top of a sweep
that had just covered the same ground.

`scanFocus` now leaves focus where the sweep ended and reports it. `FocusRangePlanner.startEnd`
picks whichever end of the marked range focus is already nearest, and the plan steps in whatever
direction that implies — so a sweep that ends at the far end simply shoots backwards. A stack is
order-agnostic: the merge aligns each frame to its neighbour, and neighbours are neighbours either
way round.

### The sweep hunts; being off-centre must not break it (2026-09-14)
The window is centred on wherever focus happens to start, so a subject at some other depth simply
fell outside it — three consecutive real runs produced a range starting exactly at the sweep's first
sample, and the stacks that followed left those surfaces soft. Assuming the photographer has already
focused nearby is not acceptable: any subject at any depth has to work.

After the initial window the sweep checks where its best reading sits. Still climbing at the far
end → keep going that way. Best reading is the *first* sample → the subject is nearer than the
sweep began, so go back past the start and carry on inward. Bracketed on both sides → stop. Bounded
by `scanMaxExtraSteps`, in `scanExtensionSteps` increments; the cost of an awkward starting point is
time, never failure.

There is also an **Autofocus button** in the panel now. The scan still autofocuses itself, but being
able to place focus deliberately — and see the result in live view before committing to a sweep — is
worth having when the subject is not what the camera would pick.

### The sweep stops when the subject falls away (2026-09-14)
Replaying eight recorded sweeps, most could have stopped between a quarter and half way through —
three recent ones after **12 of 46 samples**. Everything past the point where the subject has peaked
and is falling is time spent learning nothing. The sweep now tracks aggregate sharpness over the
middle of the frame and stops once it has sat below 70% of its peak for three consecutive samples,
never before `scanMinimumSamples` so a dip on the way *into* focus cannot end it early.

The window is also **symmetric** now (45 steps either side of where autofocus leaves the lens).
It used to reach 35 nearer and 55 further, and three consecutive real runs produced a range starting
exactly at the sweep's first sample — the subject carried on past where the scan looked.

### The panel takes the camera exclusively while it is open (2026-09-14)
Reported as "live view still didn't restart" after a bracket. It *had* restarted — frames were
flowing — but at roughly **one frame every 2.3 s**, because the tether watch resumed and every
`capture-preview` queued behind its listening window (`capture-preview waited 1.0s`, on every
frame). A feed that slow is indistinguishable from a dead one.

`beginExclusiveSession`/`endExclusiveSession` suspend the tether watch for as long as the focus
stacking window is open, not merely for the bracket. Nothing is lost: the panel drives the shutter
itself, so there are no body-shutter frames for the watcher to catch. `FocusStackModel` guards the
pair with `isInBracketingMode`, because SwiftUI can call `onAppear` more than once and an unbalanced
depth would leave the watcher suspended permanently.

**When a feature "doesn't work", check its rate before its existence.** Two separate reports in this
session were a working thing running too slowly to look like it was working.

### The shutter must be RELEASED, not just un-pressed (2026-09-14)
`Press Full MF` → `Release Full` looks like a complete shot and is not: on Canon, `Release Full`
only takes the button from fully-pressed back to **half**-pressed. Every frame of a bracket was
therefore leaving the shutter logically half-down, with metering and the camera's busy state still
engaged. Thirteen frames of that ended in `live view: stopping — camera link down` — the PTP session
itself died and the camera had to be reconnected by hand.

`GPhotoSession.releaseSequence` now emits `Press Full MF → Release Full → Release Half`, and there
is a `interFramePause` (350 ms) between shots: firing as fast as the link allows is a burst as far
as the body is concerned, and this one does not survive it. The choice logic is `static` and pure so
it is covered by the lib harness against the body's real list, including the fallbacks.

**The camera refuses previews for a long time after a burst of stills.** Measured: more than 12
seconds after a 13-frame bracket, with every frame successfully drained — so it is not a full
buffer. Every *fixed* pause tried here was a guess that proved too short and left the feed dead.
`waitForLiveViewReady` polls for a real frame (up to 30 attempts, 1.5 s apart) and runs **outside**
the bracket, after the merge has been kicked off, so the photographer never waits on it to see
their result.

**Force the restart only where it is needed.** Making every "ensure live view is on" a forced
stop-then-start turned repeat `onAppear` calls into a feed that thrashed and never settled
(`starting → stopped → starting`, one good burst, then down again). `onRestartLiveView` is the
forced path and is used *only* after a bracket; everywhere else the idempotent `onSetLiveView`
is correct.

**Live view must be *set*, not toggled, after a bracket.** The session stops it internally, so
`CameraViewModel.isLiveViewOn` is stale exactly when the restart matters, and a toggle that believes
it is already on does nothing — leaving the panel dark and focus drive dead for the next stack.

### Frame count comes from MEASURED depth of field (2026-09-14)
Shooting every focus step was massive over-coverage. One frame stays acceptably sharp over a
measurable number of steps, and `FocusDepthMap.depthOfFieldSteps` reads it straight off the same
sweep: the per-tile sharp width at 80% of that tile's peak, taken at the **lower quartile** (spacing
has to satisfy the narrowest part of the subject; a broad, low-detail tile would otherwise licence a
spacing that leaves the crisp parts with gaps). Spacing is three-quarters of that, so neighbouring
frames overlap rather than merely abut.

Measured on a real subject: depth of field 5–6 steps over an 18-step span → **7 frames instead of
19**, still 100% tile coverage. `FocusOverlap.tightestThatFits` remains only as a fallback for when
too few tiles can be measured.

### Sweep every OTHER step (2026-09-14)
Replaying a real sweep at decreasing sample rates: every 2nd step returns the **identical** range
(−11…7) from half the frames; every 3rd drifts 1 step; every 5th, 2 steps. The depth map only needs
the *shape* of each tile's focus curve, and the range gets a margin either side regardless. So
`GPhotoSession.scanStride = 2` — the driving is cheap, the preview is what costs, so sampling
halves the sweep for nothing given up.

Per-frame bracket cost also cut: one preview per *frame* rather than one per three steps (the
preview exists only to keep live view alive), settle 0.4 → 0.25 s, and the download poll window
400 → 200 ms. Together with the tether watch being paused, a stack of this subject went from ~113 s
to roughly 50 s.

### The panel is one button (2026-09-14)
Stripped to a large live view, a box drawn around the subject, and **Scan & Shoot Stack**. Removed:
rack buttons, Mark Near/Far, step size, frame count, overlap, settle, magnification. Every one of
those was a knob exposed because the app could not yet work the answer out — and each was a way to
get a stack wrong. What is left is the one thing only the photographer knows: which object in the
frame is the subject.

The bracket settles itself: span from the depth map, direction always away from the camera, spacing
from `FocusOverlap.tightestThatFits` (the finest that stays inside the frame cap — the only reason
not to shoot every step). Diagnostics (Record Focus Map, Test Focus Drive) moved behind an `⋯` menu;
they are needed when something is wrong and are noise the rest of the time.

**Live view is restarted after every bracket.** It is stopped for the bracket because the preview
loop costs ~3 s per frame in lock contention, and the panel is unusable without it — worse, focus
drive does not work at all when live view is down, so a second bracket would silently shoot N
identical frames.

Settle dropped 0.4 s → 0.25 s: the original figure was set when every step also queued behind the
tether watch for the command lock, which hid the real settling cost.

### Auto-find measures a DEPTH MAP, not a sharpness curve (2026-09-14)
The rewrite that finally made auto-find work, and the reason every earlier attempt could not.

**No single sharpness curve can answer the question a stack asks.** Measured on a real 91-frame
focus map of a real subject:
- A **whole-frame** curve (`FocusAnalyzer`, sharpest tile anywhere) never falls off — racking
  through a deep scene always leaves *something* sharp, so it had no near edge at all across the
  entire sweep, and the range covered the whole scene.
- A **single-region** curve gives a clean peak, but its width is the lens's **depth of field**, not
  the subject's depth. Restricting to the centre also moved the peak from −17 to +9, revealing the
  whole-frame measure had been tracking background, not the subject.

**Grid resolution matters, and finer is not automatically better.** With a box drawn around a
cylindrical subject, a 12×12 grid put only three tile-columns across it — too coarse to separate the
barrel's curved edges from the background behind, so the range stopped at the front face and the
sides merged soft. At 24×24 the subject's shape appears (centre columns −9, edge columns +5) and the
range covers it: span 18 against 14. But at 24×24 *without* a box the whole scene's depths risk
merging into one continuum, which is why the border exclusion scales with the grid and why the drawn
box is what makes the fine grid safe.

`FocusDepthMap` instead records **where every tile of the frame comes into focus**. Each tile looks
at scene at its own distance, so its peak offset *is* that part's focus position, and the spread of
those positions across the subject is exactly the range a bracket must cover. On the real map this
produced a legible picture — centre tiles peaking at −5…−21 with the flanking columns at +17…+38: a
curved object, nearest in the middle, receding at the sides.

Validated against that map: the range it picks (−14…+40, 54 steps) covers **90%** of the subject's
tiles, where the ranges the old curve-based scan produced covered **18–27%**. That number is the
whole "it didn't capture enough depth" complaint, quantified.

Border tiles are excluded rather than weighted (one distant corner coming into focus would stretch
a stack across the entire scene), and the range is percentile-trimmed then padded — a spare frame
costs a second, a gap cannot be recovered.

The scan now simply sweeps the travel (the same traversal `recordFocusMap` makes) and analyses. The
climb-to-peak and envelope-walk machinery is gone: three rounds of tuning could not rescue an
approach built on the wrong measurement.

### Superseded: the sweep walks the subject's falloff (2026-09-14)
Every real run reported `clipped: true`, meaning the subject ran past where the scan looked. A fixed
±radius window has to be guessed, and the guess is wrong whenever the subject is deeper than it or
the peak lands off-centre. Replayed against a focus map, a fixed ±20 window found the right range
from **5 of 9** starting positions; walking outward from the peak until sharpness has clearly fallen
off (`envelopeTailSteps` consecutive readings below threshold) found it from **all 9**, landing on
the identical range each time. There is no window left to be wrong.

### Auto-find: climb to the peak, tolerate noise, don't trust one reading (2026-09-14)
The scan no longer sweeps a fixed ±10 window around wherever focus happens to sit — that only works
if focus is already near the subject, and in a real run the sharpest point was at the very edge of
the window and still rising, so the sweep never contained the peak. It now **climbs** to the peak
(up to `maxClimb` steps, reversing once if it started on the far side), returns to the *best reading
seen*, backs off `radius`, and sweeps across it.

Three calibrations, all measured rather than guessed:

- **`climbNoiseMargin = 0.05`.** Adjacent readings on a real subject bounce 3–4% while the trend is
  under 1% per step. Treating any decrease as the peak stopped the climb ten steps early on a 1.8%
  dip (`4.250 → 4.172`) and put the whole sweep in the wrong place. The climb tracks the best value
  seen and needs a sustained fall clear of that band to stop.
- **End-of-travel compares against a reading 4 stops back, never the adjacent one.** At the peak the
  focus curve is stationary *by definition*, so adjacent steps differ ~1% and look exactly like a
  stopped lens — observed truncating a sweep to four samples right where the subject was sharpest.
- **The scan scores raw sharpness ×10, not the 0–100 badge score.** That score is compressed by
  `halfScoreRatio` to read as a confidence, which destroys the resolution a scan needs: a full sweep
  spanning sharpness 3.0–4.3 maps to 50–59, barely clearing `minimumContrast` of 8.

`clippedAtEdge` earns its keep: the run that exposed the climb bug reported `near -22, far -17,
peak -21, clipped true` — correctly saying the subject ran past where it looked rather than
presenting a truncated range as complete.

### The tether watch must be paused during a bracket (2026-09-14)
Measured on a working manual bracket: 7.8 s per frame, with `command lock: wait-event-and-download
50ms waited 6.6s` against every step. The tether watch is **pure contention** during a bracket — the
bracket fires the shutter and downloads each frame itself, so the watcher can only compete for the
command lock it needs. `withTetherPaused` (a depth counter checked at the top of `tetherTick`, same
shape as `liveViewPauseDepth`) wraps the bracket. A camera-shutter frame fired mid-bracket is not
downloaded by the watcher, which is correct: the bracket is driving the shutter.

### A single nudge cannot be judged (2026-09-14)
`rack: focus stalled after 0 of 1 steps` — the ±1 racking control, the one used for fine marking,
reported end-of-travel on essentially every press. Near the peak one step changes sharpness ~1%,
below any threshold that isn't noise. `nudgeFocusVerified` now carries its stall baseline **across
calls** (reset when direction reverses, since driving off a stop moves immediately) and needs
`minimumStepsToJudgeStall = 4` steps in one direction with no change before calling it. Steps that
produced nothing are subtracted from the reported movement, so the cursor stays tied to the lens.

Third instance of the same error shape: a threshold validated in one regime (multi-step chunks)
applied in another (single steps). Check the regime before reusing a calibration.

### Focus drive needs live view RUNNING — previews, not just live-view mode (2026-09-14)
The free-running preview loop costs ~3 s per bracket frame (measured: frames 4.2 s apart with the
loop running, 1.2 s after it errored out), so it is paused for the bracket. But pausing it *outright*
broke focus drive: with nothing fetching previews the body drops out of live view, after which
`manualfocusdrive` is accepted and acknowledged and moves nothing. Shipped exactly that and got a
15-frame bracket measuring 38.0–38.6 with the sharp region in one tile — while auto-find, which
previews at every step, had racked the same lens minutes earlier.

The bracket now steps with `nudgeFocusVerified`: **one preview per step**, which keeps live view
alive for ~170 ms instead of the loop's ~3 s, and reports how far the lens actually moved so a
bracket running into the end of travel stops and says so rather than shooting the rest at one focus.
Walking to the near mark is verified for the same reason.

`diagnoseFocusDrive` looked like counter-evidence (it racks fine with the loop paused) but is not —
it takes a preview between every drive, which is exactly what keeps live view up.

### Restoring camera settings must be retried and verified (2026-09-14)
`set-config imageformat` back to RAW after a bracket failed with `0x2019 PTP Device Busy` — the body
was still writing the last frame — and the single best-effort attempt gave up silently, **leaving
the camera on JPEG**. Exactly the surprise the restore exists to prevent. `restoreImageFormat` now
retries five times with a growing delay, **reads the value back** to confirm (the failing write
errored *and* left the old value, so only a read proves anything), and surfaces a status-bar warning
if it still can't. Any future "set it back afterwards" needs the same treatment.

### Brackets shoot JPEG (2026-09-11)
`GPhotoSession.withJPEGCapture` switches `/main/imgsettings/imageformat` to JPEG for the duration of
a bracket and restores the previous format as it unwinds — depth-counted and restored from a
detached task, so a cancelled or failed bracket still puts the body back. Leaving a photographer
silently on JPEG after a stack would be an expensive surprise on their next real shot. Ordinary
single shots are untouched; this is scoped to the bracket only. Toggle in the panel
("Shoot as JPEG"), on by default, persisted separately from the plan.

Why: a stack is a dozen-plus frames, the RAW download is ~2 s of the ~3 s per-frame cycle, and the
merge is clamped to sRGB by ImageIO's decode regardless — so RAW costs real time per frame and buys
the merged result almost nothing.

**Choice matching must be defensive here.** libgphoto2 only partly decodes this body's format list:
`["L", "0xff", "RAW", "RAW + 0x50", "RAW + 0x60", "RAW + 0x20", "mRAW", …]` — `L` is Large JPEG and
several entries are bare hex codes with no name. `GPhotoSession.jpegChoice` takes a named JPEG entry
where a build offers one, else a bare size letter, and **never** guesses at a hex code or picks
anything containing "raw". Covered in the lib harness against the real list.

### Superseded: focus stacking does NOT require the body in manual focus (2026-09-11)
**This section's theory was wrong — kept only so it isn't re-derived.** It claimed
`manualfocusdrive` is **accepted and acknowledged
while the body is in an AF mode, and the lens does not move** — no error, no refusal, nothing to
notice. It only drives the motor when the body's own `focusmode` is Manual, which is exactly what
EOS Utility does for its near/far focus buttons.

The same setting causes a second, louder failure: in an AF mode every `capture-image-and-download`
autofocuses first, which fails outright once focus has been deliberately racked off the subject
("Canon EOS Auto-Focus failed, could not capture") — and when it *succeeds* it is worse, because it
refocuses and silently destroys the position the bracket just stepped to.

In fact the drive works fine in One Shot, and on this body `focusmode` offers only
`["One Shot", "AI Servo"]` — there is **no Manual choice to switch to**, so the wrapper below is a
no-op on a 1DX II and was never the fix. It is harmless and left in place for bodies that do offer
it. `GPhotoSession.withManualFocus` wraps every focus operation (`nudgeFocus`, `scanFocus`,
`captureFocusStack`), switching `focusmode` to Manual once and restoring the previous mode as it
unwinds — depth-counted, so a bracket's inner racks don't thrash it. The restore runs on a detached
task so a *cancelled* bracket still puts the camera back; leaving the body in manual afterwards
would break ordinary shooting with no clue why.

**Diagnostic trap worth remembering.** The first read of this was wrong: `focusmode` reporting
Manual was taken as "the lens switch is on MF, we can't drive", and the app blocked on the very
state stacking needs. The two are distinguished by **`readOnly`** — with the lens switch on AF the
body lets `focusmode` be changed; with the switch on MF it is stuck reporting Manual. Only
read-only-and-Manual means the barrel switch (`FocusDriveCapability.lensSwitchInManualFocus`). The
evidence that settled it was the log line `focus mode: One Shot`, which falsified the MF theory
outright — always read the state before theorising about it.

The config dump (`logConfigList`) also turned up `/main/actions/eoszoom`, Canon's 5×/10× live-view
punch-in. Focus genuinely cannot be judged on a fit-to-window preview, so the panel exposes it.

### "The merge doesn't look stacked" is usually a bracket that never racked (2026-09-11)
Measured on a real 8-frame bracket shot with the body in One Shot: every frame scored **84**, the
sharpest region sat in the **same tile** (0.46, 0.21) in all eight, and consecutive frames differed
by **0.33%** — sensor noise. The lens had not moved at all, so the merge was blending eight copies
of one photograph. The output looks like a broken merge; the merge was fine.

`FocusStackDiagnostics.framesAreStatic` now checks this on the previews before any expensive work,
and `Render.framesAreStatic` drives a prominent warning in the panel. Validated against that exact
bracket (flags it) and against frames with genuine focus change (doesn't).

**Before debugging any focus-stacking symptom, check which build is actually running.** This whole
episode was a stale process: the app had been started at 13:59:58 and the binary carrying the fix
was written at 14:10:40, so the manual-focus change had never executed once — `grep -c "switched to
.* for focus stacking"` returned 0. The existing note about comparing `ps -o lstart` against the
binary's mtime applies to every fix here, not just reconnect work.

### The focus panel is a window, not a sheet (2026-09-11)
It shipped as a `.sheet` and that was the wrong container: sheets can't be resized and are sized by
their content, so it sat as a small panel in front of a large main window — useless for the one job
it has, looking closely at focus. It is now `FocusStackWindowController`, the same plain-AppKit shape
as `ReviewWindowController`, opening at 1180×820 and freely resizable. Layout is two columns: live
view + magnification + rack controls on the left with the room, settings on the right at a fixed
360 pt. Rack buttons are ±1/5/10/25 with large hit targets — racking a real range one nudge at a
time is dozens of clicks.

The magnification picker uses `.fixedSize()` and **never** an explicit width: a segmented control
framed below its intrinsic size is the SIGILL trap documented above.

### Tests
`Tests/CanonTetherTests/FocusStackTests.swift` (CI runs it; `swift test` still segfaults locally).
Two `swiftc` harnesses proved it out during the build: 54 checks on the pure maths (pyramid
roundtrip exactness at odd sizes, complementary-blur fusion, coverage attribution, alignment
recovery of known transforms, bad-link isolation), and an end-to-end one that writes real PNGs,
renders them and reads the TIFF back to check per-band sharpness, strip seams and coverage.

### Frame count: three margins stacked on one measurement (2026-09-15)

Brackets were shooting ~25 frames where 19 covered the subject. None of it was in the merge — the
folder held exactly as many JPEGs as the merge reported, and `FocusStackRenderer` throws rather than
skipping a frame, so nothing was ever captured-and-discarded. The waste was frames that *were*
merged and contributed nothing.

- **The padding was applied twice.** `FocusDepthMap.subjectRange` adds its own `margin: 2` at each
  end, and `FocusStackModel` then added a **full** depth of field on top — 7 steps past the
  outermost measured tile on each side. A subject clustered at −41…39 became a −48…46 bracket, and
  the two nearest frames of the resulting ladder won **zero** subject tiles. Now padded once, by
  **half** a depth of field, which is the geometrically correct amount: the last frame is centred on
  the padded end and reaches half its depth of field either side, so half is exactly what brings the
  outermost tile inside it. Measured: 24 frames / 3 dead → 22 / 1.
- **Spacing was 85% of a figure already discounted twice.** `depthOfFieldSteps` takes the *lower
  quartile* of per-tile sharp width (spacing satisfies the narrowest-peaked part of the subject, not
  the typical one) and measures that width at 80% of each tile's peak, not where it visibly softens.
  A further 15% haircut was a third margin on two. Now 95% → 23 frames became 19 on a real subject,
  with the output confirmed good. The original 75% dates from open-loop positioning, when a frame
  could land somewhere other than intended; `seekToOffset` removed that risk.

`auto-find` now logs how many planned frames sit where no subject tile does, and
`FocusDepthMap.depthOfFieldSpread` reports the lower-quartile/median/upper spread behind the frame
count — so "too many frames" is a measurement rather than an argument.

**A deep subject is allowed to need a lot of frames.** Plotting the tile depths of the subject that
prompted this showed them running *continuously* from −41 to +39 — genuinely 80 focus steps deep, no
gap, background correctly excluded. At that point the frame count is honest arithmetic and the only
way down is giving up depth. Check the depth distribution before assuming a large bracket is a bug.

### End of travel and a defocused plateau look identical (2026-09-15)

The sweep gained an end-of-travel check — stop when consecutive previews stop changing — and it
aborted real sweeps **four samples in**, reporting a textured subject as having 0 usable tiles. Two
distinct causes, both worth keeping in mind:

1. The sweep *opens* by driving into the near stop, so its first frames are identical **by design**.
   Fixed by requiring movement to have been seen first (`hasMoved`).
2. That was not enough. A **defocused** subject also barely changes between two focus steps — a short
   run of near-identical frames is simply what the blurred end of a sweep looks like. Three samples
   sat well inside that plateau.

So end of travel now needs `scanEndOfTravelSamples = 8` consecutive unchanged frames **and** a sweep
that has already collected its `scanMinimumSamples`. Both, because either alone has a false positive.
The case the check exists for (the lens stopping around +46 while the sweep drove on to +147, fifty
samples spent re-photographing one frame) is still caught, a few samples later.

**Same shape as the pixel-difference failures above:** a threshold calibrated on one regime (frames
far apart in focus) applied to another (frames a couple of steps apart at the blurred end).

### The coverage score falls as the stack gets better (2026-09-15)

Two brackets of the same subject, minutes apart, one variable changed:

| spacing | frames | "coverage" | measured sharpness |
|---|---|---|---|
| 5 | 20 | 67% | baseline |
| 4 | 24 | 68% | **+14.7% median tile sharpness**, better in 180 of 263 tiles |

`CoverageMap.confidence` is *the winning frame's share of the total sharpness at a cell*. Add frames
and more of them are nearly sharp anywhere, so every winner's share shrinks — the number is a
function of frame count as much as of quality, and it rated a visibly and measurably better stack as
no better. It also told the photographer that **33% of an excellent stack "was never sharp"**,
advising more frames, which was the very thing they had asked to stop doing.

No threshold fixes this. **A single merge cannot know whether a denser bracket would have been
sharper**, because the sharpest frame it holds is the only evidence it has. That question is
answerable by shooting two brackets and comparing them — an A/B, which is how the table above was
produced — and not otherwise. So `FocusStackCritique` no longer judges coverage at all. It reports
only what one merge can establish: frames that contributed nothing, and a **range clipped at either
end**, which *is* visible in one merge because an end frame that keeps winning instead of handing
over to a neighbour means the subject ran past the bracket.

The number is still logged, labelled as the winner share it is, with the warning that it falls as
frames are added.

**Spacing stays at 75% of the measured depth of field.** It was briefly raised to 95% on the
argument that `depthOfFieldSteps` is already conservative (lower quartile, 80% sharpness threshold)
so the extra margin was a third one stacked on two. The A/B refutes it: 24 frames are measurably
sharper than 20 on the same subject. The margin is not redundant with the quartile — it is what
covers the tiles *below* the quartile. **Anything derived from a percentile needs headroom under
that percentile.**

Note the first diagnosis of the 67% was also wrong, and in an instructive way: the mechanism
proposed (spacing equal to the lower quartile leaves the narrower quartile of tiles with gaps)
predicted 25% uncovered against 33% observed, which looked like confirmation. Shooting the control
showed coverage unmoved at 68%. **A mechanism that predicts the observed number is not thereby
true** — the control is what tests it.

### Compare merges by measuring them, not by looking (2026-09-15)

The two stacks above are indistinguishable by eye at screen size; the difference is 14.7% in median
per-tile sharpness. A throwaway `swiftc` tool that loads two TIFFs, computes per-tile Laplacian
energy on a 24×24 grid inside the subject box and reports better/same/worse tile counts settles in
seconds what staring cannot settle at all. Tiles with almost no detail in either image are excluded
— they have no focus to get right and only dilute the comparison.

### Driving the app from outside to run a test (2026-09-15)

The app holds the only camera session, so a test cannot be run by launching a second `gphoto2`. It
*can* be driven through the accessibility API, which is how the runs above were made:

```
osascript -e 'tell application "System Events" to tell process "CanonTether" \
  to click button "Focus Stack" of group 6 of toolbar 1 of window "Canon Tether"'
osascript -e '… to get {position, size} of image 1 of window "Focus Stacking"'
screencapture -x -R <x>,<y>,<w>,<h> shot.png      # see what the camera sees
```

The subject box is a drag, which System Events cannot do — a few lines of `CGEvent` posting
`leftMouseDown` / interpolated `leftMouseDragged` / `leftMouseUp` does it (a single jump reads as a
click). `subjectRegion` is not persisted, so a relaunched app has no box and must be redrawn before
any comparison run, or the scan measures the whole scene and the runs are not comparable.

A rebuilt binary still requires the photographer to quit and relaunch the app.

### The merge is the biggest phase, and it was 87% one loop (2026-09-15)

Timed end to end, the merge had quietly become *larger than the bracket* — 5.6s per frame against
the bracket's 3.7 — and CLAUDE.md's "59s → 22.7s on 8 cores" was long out of date. Instrumenting its
phases on a real 24-frame stack (replayed offline through `FocusStackRenderer` in a `swiftc`
harness, no camera needed):

    align 16.1s | decode 12.6s | strips 199.3s | write 0.7s   = 228.7s

So the strips were **87%** of it, and parallelising the decode — the obvious-looking target — would
have bought 5%. Three changes, in order of what they were worth:

- **`StackPyramid.convolve` split clamped borders from an unclamped interior.** It tested
  `min(max(…))` per tap, per channel, per pixel — two branches in the innermost loop of the entire
  merge — when only the first and last `radius` columns can fall outside. Strips 199s → 78s.
- **`stripRows` 512 → 1024.** Every strip also processes `stripOverlap` rows either side and throws
  them away: 512 rows of result cost 896 rows of work (1.75×), 1024 cost 1408 (1.375×). Strips
  80s → 59s for 2% more peak memory.
- **Preview and full-resolution decode run in parallel** (decode capped at 4 — it is bound by
  ImageIO and the disk, not arithmetic). Decode 12.6s → 4.7s.

**229s → 85s, with byte-identical output.** The accumulation order in `convolve` was deliberately
left alone so the result stays bit-for-bit the same, which is what makes that claim checkable: the
merged TIFF has the same SHA-256 after every one of these changes. Keep that property — it is the
only cheap way to refactor this code safely. `FocusStackTests.testConvolveMatchesTheNaiveImplementation`
pins it against a reference implementation, including sizes narrower than the kernel where the
interior is empty and every column is a border.

### The merge's memory scales with the bracket, and nothing was watching it (2026-09-15)

Measured peak RSS on the same 24-frame stack: **22.6 GB, on a 32 GB machine.** Each strip worker
holds *every frame's* band at once plus the pyramid built from it, so the footprint scales with
frame count — and frame count is chosen by the subject, not by the machine. The same stack on a
16 GB Mac would have swapped itself to a standstill or been killed, and nothing in the code noticed
how much it was asking for.

Workers are now bounded by memory as well as by cores: half of physical memory as the budget,
divided by an estimate of per-worker bytes (`frames × bandRows × width × 3 × 4 × 2.4`), never below
one — finishing slowly beats refusing to finish. On this machine that is 3 workers instead of 4,
costing ~6s and bounding the peak.

**A benchmark that only reports wall time hides this entirely.** `/usr/bin/time -l` and its
`maximum resident set size` is what turned a pure speed win into a portability fix.

### The sweep must judge the SUBJECT, not the frame (2026-09-15)

Measured on a real run: the sweep travelled **190 steps taking 96 samples**, for a subject that
occupied **80 steps and 40 of them**. 59% of a 46-second sweep was spent looking past where it
needed to.

The extension loop keeps going while tiles are still reaching new bests — but that was counted over
the **whole frame**, while the depth map that follows honours the drawn box. So as focus racked past
the subject, the *background* came into focus, the sweep read it as "the subject is still
sharpening", and extended: out to +145 for a subject that ended at +46. `FocusSweepMonitor` now
takes the `Region` and judges both the aggregate and the improving-tile count inside it, using
`Region.contains` so the two cannot drift apart.

**Fourth instance of the same error shape** (see the 5× magnification note above): a subsystem given
a region of interest, with one stage still working on the whole frame. When something is measured
against a box, check *every* stage that reads pixels.

### "Merging 1 of 4" is not four frames (2026-09-15)

The merge progress counted **strips** — horizontal bands the image is divided into for memory —
directly beneath a status line counting frames. Raising `stripRows` 512 → 1024 halved the strip
count, so a 21-frame stack reported "Merging 1 of 4" and read as though 17 frames had been thrown
away. It now reports a percentage. Strip count is an implementation detail of memory management and
must never appear next to a frame count.

### The download was never slow — the app waited after it (2026-09-15)

`drainDownloadsLocked` was asked for *every frame still outstanding* (21, then 20, …). One shutter
release produces one file, so that request could never be satisfied: having collected the frame, the
loop kept polling `wait-event-and-download 600ms` until three empty rounds proved nothing more was
coming. **1.8s of dead waiting on every frame of every bracket.**

The tell was already in the per-frame timings, and is worth remembering as a diagnostic shape:

    frame 20 took 3.74s (shutter 0.21, download 2.47, focus 1.05)
    frame 21 took 1.06s (shutter 0.37, download 0.69)

Identical file, identical link, 1.8s apart — exactly 3 × 600ms — because on the last frame the
remaining count happened to be 1. **When one iteration of a loop is much faster than the rest, the
difference is the loop's own bookkeeping, not the work.**

It now asks for one frame per shot. The earlier note warning that "exactly one" caused count drift
still holds and is still handled: the drain keeps *every* filename it sees, so a wait returning two
loses neither, and the end-of-bracket sweep-up catches anything that missed its window.

Measured on a real 21-frame bracket: **3.9s → 1.85s per frame** (download 2.47 → 0.61), the bracket
82s → 38s.

### "Still sharpening" must be a share of the subject, not a count (2026-09-15)

Giving the sweep the subject box was necessary and not sufficient — it still ran 190 steps and 96
samples for a subject occupying 80. Replaying the recorded sweep offline showed why: the
improving-tile count inside a 306-tile box decays from 306 to about 14 by the point the subject
ends, then **flickers between 3 and 11 for the remaining travel**, as individual tiles beat their own
previous best by the 5% margin on noise alone. A fixed floor of 3 is cleared by that flicker at
almost every sample, so the sweep never stopped.

`improvingTileFraction = 0.03` — 3% of the judged tiles — sits above the flicker and below the real
signal. Replayed against three recorded sweeps of the same subject it stops at +47/+51/+49, just past
the subject's far end of +46, using **~48 samples instead of 96** and 93 steps instead of 190, with
no depth given up.

**A threshold on a count breaks when the population size changes.** The floor of 3 was set when the
sweep judged the middle of the frame; a photographer-drawn box can hold twice as many tiles, and the
same number then means something entirely different.

### Replaying a sweep offline needs only two files (2026-09-15)

`GPhotoSession.previewTileSharpness` is `static` and depends on nothing but `ImageThumbnail`, so a
recorded `Focus Scan` folder can be pushed through the *real* `FocusSweepMonitor` in a `swiftc`
harness — extract the function, add `FocusDepthMap` and the monitor, and a sweep replays in seconds.
Both sweep calibrations above were settled that way, against three real recordings, without a camera.

### Seeing *through* a subject: the mesh basket (2026-09-15)

A wire pen cup stacked as its front wires only — mesh sharp, pens inside soft. Six plausible fixes
were tried and rejected against real recorded sweeps before the actual mechanism turned up:

| attempt | why it failed |
|---|---|
| multi-peak at 0.55 share | 20/138 tiles, peaks scattered −1…+103, no coherent surface |
| finer grid (36/48) | fixes cup, inflates the mask 74 → 102 steps; grid 64 merges everything into one cluster |
| radial distance from box centre | contents and wall both sit at median 0.81 — no separation |
| widen past nearest cluster, dropping sweep-edge groups | fixes cup, takes the mask to +117 (50 frames) |
| enclosure by the front silhouette (primary peaks) | 0% of the cup's deeper tiles are enclosed |
| shooting wider by default | 50 frames on an opaque subject |

**The contents are not a separate group of tiles — they are a second peak inside the subject's own
tiles.** A mesh's hard edges carry far more Laplacian energy than anything behind them, so every tile
covering both peaks on the mesh. Measured on the raw curve over the cup's interior: a single peak at
−11 decaying monotonically, no bump at +20/+40/+60 at any grid. Yet the sweep frames themselves show
the pens **sharp at +29**, where the out-of-focus mesh blurs to near-invisibility — the subject was
photographable all along and the measurement could not represent it.

`FocusDepthMap.depthBehind` therefore asks a different question: among the tiles of the *front
surface*, how many show a prominent second peak further back? That is also what separates contents
from background — background is seen **around** an outline, in its own tiles, one peak each;
contents are seen **through** it, in tiles that belong to the subject. Prominence is measured against
the valley between the candidate and the global peak, so a shoulder does not count, and a tenth of
the surface must agree, so a glimpse through a gap does not either.

Validated on four real sweeps:

    mesh cup  -21…+3  (9 frames)  ->  -21…+67  (30 frames)
    mesh cup  -43…+3 (16 frames)  ->  -43…+21  (22 frames)
    mask      -31…+43 (25 frames) ->  unchanged
    mask      -31…+41 (25 frames) ->  unchanged

**The lesson worth keeping: when a measurement cannot see something, check whether the thing is
visible in the raw frames before rebuilding the measurement.** Five of the six failed attempts were
rules layered on a signal that was not there; the crop that showed the pens sharp at +29 took a
minute and pointed straight at the mechanism.

Also: the extension is bounded by how far the sweep looked. The second cup run swept only to +25, so
its range stops at +21 — correct given the evidence, but short. The sweep's own stop rule and this
rule want reconciling.

Note `Tests/CanonTetherTests/FocusDepthMapTests.swift` had been committed **empty** and now holds the
see-through and clustering cases.

### The sweep has to still be running when the contents come into focus (2026-09-15)

`depthBehind` was shipped and the next real run still missed the cup's pens — because the sweep
stopped at **+9** and the pens come sharp at **+29**. The detection was starved of data: it looks for
second peaks beyond the front surface, and the recording contained nothing past it.

The cause is the stop rule counting only tiles that set a **new best**. A second surface behind a
mesh never beats the mesh's own peak, so by that measure nothing is improving the moment the wires
go soft. The monitor now also counts tiles climbing back out of their own trough
(`risingAgainProminence = 0.10`, matching the prominence `depthBehind` requires), and keeps sweeping
while enough of them are.

**`risingAgainFraction` is 0.15, five times `improvingTileFraction`.** "Above my own trough" is a far
weaker statement than "better than I have ever been", and noise clears it constantly — measured
across the whole travel, an opaque mask runs 5–7% of tiles rising again (peaking at 11% just past
focus) while the mesh cup runs 16–24%. The first threshold tried, reusing the 3% floor, never stopped
any sweep at all.

Replayed: the mask still stops at +49 after 48 of 96 samples, so the sweep halving is kept; the cup
keeps running through the depth where its pens live.

**Two rules that have to agree.** `FocusSweepMonitor` decides how far to look and
`FocusDepthMap.depthBehind` decides what was found; shipping only the second left it correct and
useless. When a feature spans a measurement and a decision made from it, check the measurement is
still collecting where the decision needs to look.

### Stop the sweep by distance travelled, not by a noise threshold (2026-09-15)

Third attempt at the same problem, and the first that is not a threshold on a count.

`risingAgainFraction = 0.15` worked on the recording it was calibrated against and failed on the very
next run: the same mesh cup measured **16–24%** of box tiles rising again with one box and **9–13%**
with a slightly larger one, straddling any fixed fraction. The count is a share of the box, and the
box is drawn by hand, so how much background it includes changes the denominator. The sweep stopped
at +5 while the pens came sharp at +29.

`minimumTravelPastPeak = 70` instead: the sweep may not declare itself finished until it has
travelled 70 steps beyond the offset where the scene was sharpest overall. **70 is what the opaque
subjects already did** — both mask sweeps peak at −21 and stop at +49 — so it costs them nothing,
while a see-through subject is carried past the depth its contents occupy. Replayed:

    mask   stops +49 (48 of 96 samples) -> -31…+43, 25 frames   [unchanged]
    cup    runs on through +67          -> -21…+67, 30 frames   [pens covered]

**Every threshold in this feature that counted tiles has eventually broken**, always the same way: a
number calibrated against one population applied to another (the fixed floor of 3 when the box grew;
the falloff samples when frames were close together; this one when the box changed shape). A rule
expressed in the units the sweep actually moves in — focus steps — has no population to drift with.

**Rebuild the harness before believing it.** The run that "passed 15/15" was a stale binary; the
rebuilt one immediately failed the case whose fixture peaked at offset 0 and never travelled 70
steps. `swiftc` harnesses are not rebuilt by `swift build`.

### The merge was softer than its own frames — bilinear resampling (2026-09-16)

Reported as "softness in the middle of the subject, merge or camera?". Measured, per tile, against
the sharpest value any frame achieved there:

    bilinear + align   median merged/best 0.833   72 of 130 detailed tiles >15% soft
    alignment disabled                    0.894   48
    bicubic  + align                      0.886   49

So the sharp data was in the frames and the merge was losing it — a merge problem, not the camera.

**Every frame except the alignment reference is resampled, and bilinear is a half-pixel low-pass.**
That also explains an oddity visible in every bracket's `per-frame share` line, where one mid-bracket
frame wins 20–24% of the image while its neighbours win 3–5%: that frame is the reference, the only
one never resampled, so it genuinely is the sharpest thing the merge is offered.

Disabling alignment scored *better* and is still wrong — focus breathing here is **real**, measured at
1.2% across a bracket, with the chained estimate (1.01106) and a direct first-to-last estimate
(1.01215) agreeing closely. Per-tile sharpness cannot tell "sharp" from "sharp but doubled", so a
misregistered merge can measure well. The answer is a better resampler, not skipping the warp.

`readWarpedBand` now uses Catmull-Rom bicubic. On the opaque subject too: 0.780 → 0.879 median, soft
tiles 105 → 78. Cost is 37s → 46s on a 14-frame merge.

**The 4×4 taps are not what costs the time — allocation is.** The first version built two `[Float]`
arrays of weights and two of clamped indices per *pixel*, and took the merge from 37s to 84s. Held in
scalars it is 46s, a 23% cost for the quality.

Note this **supersedes the byte-identical checksum baseline** recorded above: the merge output changes
by design here. The technique still applies to future refactors — re-baseline the checksum after an
intentional change and keep comparing against it.

## Culling, file naming and credit (2026-10-16)

**Ratings and rejects are Finder tags, like the flag** — `1 Star`…`5 Stars` and `Rejected`, spelled
out so they can be typed into a Finder search. `CullState` (Core) owns the rules: pick and reject are
opposites, a rating is independent of both (a reject keeps its stars), repeating a rating clears it.
Keys follow Lightroom: 1–5, 0 clears, X rejects; ⌘/⌃/⌥ combinations pass through to the menus.

**Filename templates** (`FilenameTemplate`, Core): `{project}` `{seq}` `{date}` `{time}` `{stamp}`
`{original}`, default `{stamp}` (`20261106-143302`) so existing projects don't change style. `{date}` is
the readable "Nov 6 2026", which doesn't sort by date, so the default can't be built from it; the
sequence matcher accepts both date styles. A `{…}` that isn't a placeholder is a `problem` (it used
to be copied in literally, braces and all), with a one-click fix that drops the braces. The sequence is **read off the
folder's filenames every time, never stored** — a counter drifts the moment a file is deleted or
added in Finder. A RAW+JPEG pair shares one number (matched on the camera's own filename via
`lastImport`). Stack/HDR/timelapse folders are named by the template too, so they take a number and
their merged file sorts among the shots; their hidden source frames keep timestamps.
`GPhotoSession.baseNames` strips only *known* extensions, so a project called "J. Smith" isn't cut at
the dot.

**Credit** (`CaptureCredit`, Core → `CaptureMetadataWriter`, Lib; edited under Preferences → General
→ Metadata, beside the naming it ships with — a separate tab was tried and moved) is XMP: merged losslessly into
JPEG/TIFF with `CGImageDestinationCopyImageSource` (verified pixel-identical, EXIF intact, and ImageIO
mirrors it into IPTC-IIM and TIFF Artist on its own), a `.xmp` **sidecar** for RAW (never overwriting
an existing one), and attached at write time to merged TIFFs. Three traps found by harness:
- `CGImageMetadataCreateFromXMPData` **returns nil for a document wrapped in `<?xpacket?>`.** The
  packet starts at `<x:xmpmeta>`, as Lightroom's own sidecars do.
- ImageIO won't create a JPEG destination at a path not ending in `.jpg` — the temp file is
  `.credit-<name>`, keeping the extension.
- **This project folder holds CR2 data saved under `.jpg` names** (an old import). RAW is judged on
  the file's contents (`UTType.rawImage`), not just its extension.

Credit is embedded **before** the capture is yielded to the gallery: the embed swaps in a new file,
and a Finder tag written to the old inode in between (a quick F, or the focus verdict) would vanish.

### Culls reach Finder, Lightroom and the backups (2026-11-06)

`CullSync` (Lib) writes every pick, reject and rating to three places:
- **Finder:** picks are **green** and rejects **red**. `NSURL`'s `.tagNamesKey` setter **strips tag
  colours**: it writes every tag as `"Name\n0"`, which was measured, and that includes the analysis
  store's Sharp/Soft rewrite. So *all* tag writes go through `FinderTags`, which writes the
  `_kMDItemUserTags` xattr itself (`FinderTagCodec` in Core, unit-tested). Reading through
  `tagNames` is fine, since it returns bare names. Finder draws the colour from the xattr, and
  Spotlight indexes these tags. Both were checked live.
- **Lightroom / Capture One / Bridge:** stars go to `xmp:Rating`. Pick and reject go to `xmp:Label`
  as Green or Red, because no Adobe app stores a pick flag in XMP. `Rating = -1`, Bridge's reject,
  is not used: Lightroom would read it as the rating and lose the stars. RAW gets a sidecar, edited
  rather than replaced. If the sidecar can't be parsed, or the rewrite would drop tags, it is left
  alone. `parseXMP` strips an `<?xpacket?>` wrapper first. JPEG and TIFF get a lossless merge, with
  `kCFNull` deleting a field (verified pixel-identical, EXIF intact). Only the fields that changed
  are written, and only a Green or Red label is ever cleared, so a label set in Lightroom survives.
  Lightroom reads these on import; after import it needs Metadata → Read Metadata from Files.
- **Backups:** the copy made when the shot landed predates the cull, and `mirror` skips a file that
  is already present at the same size, which a 3→4 star sidecar is. So the changed file is mirrored
  with `replacingExisting: true`: it is copied to a temporary, verified, then `rename`d over the old
  copy, so a failed copy never costs the old backup. The tags are also set on the backup's copy.

Shots culled before this was added are brought up to date when their project loads. They are
recognised by an uncoloured Flagged or Rejected tag. A shot with stars but no pick or reject has no
such marker and isn't backfilled.

### Good Shots Only rejects what it hides (2026-11-06; one filter again 2026-11-16)

There is one filter, **Good Shots Only**, judged by the shot assistant (`ShotAdvisor.grade`, see
"Shot Assistant" below). History: it began as one Good Shots Only filter over the focus and exposure
checks, was split into In Focus Only + Well Exposed Only so a moody dark frame wouldn't be culled
with the soft ones, and was merged back once the assistant existed — its exposure rules no longer
call a low-key frame bad, which was the reason for the split.

While the filter is on, every shot it hides is also marked **Rejected** (red), so the verdict reaches
Finder and Lightroom rather than living only in the filmstrip. `ShotAssistant.grades` is the single
verdict used by the filter, the reject and the client slideshow, so they can't disagree. "Check
focus" (borderline) counts as a failure, as it always has. The focus and exposure checks always run; they can no
longer be switched off.

`ReviewModel.autoReject` holds the rules:
- **Never a flagged shot**, because the photographer's pick outranks a measurement.
- **Each shot is judged once.** The `com.canontether.autoJudged` xattr records it, so a reject undone
  with X stays undone, including after a relaunch.
- **Nothing is judged until that shot's tags have loaded** (`tagsLoaded`). Otherwise a pick not yet
  read off disk looks unflagged and gets rejected.

It runs when the filter is switched on, and again on every analysis publish while it's on. Turning
the filter off leaves the rejects in place, since they are real rejects by then.

### The client slideshow plays the visible shots until something is flagged (2026-11-06)

`ReviewModel.slideshowOrdered`: once anything is flagged, the slideshow plays the picks and nothing
else, as before, because flagging is the photographer choosing what the client sees. Before then it
plays every shot the filmstrip is currently showing, newest first, so the client screen is useful
from the first frame rather than black until the first flag. Rejected shots never play, even when
they are visible (dimmed) with the filters off. A flagged shot still plays even if Good Shots Only
hides it, because it was picked deliberately. The main window gives `ReviewModel` the filmstrip's
visibility as a closure (`isVisibleInFilmstrip`), reset whenever the filters change, which reads the
analysis store live. The client screen's caption says which set is playing ("flagged" or "all
shots").

### ⌘-click to compare shots (2026-11-09)

⌘-clicking filmstrip thumbnails builds `ReviewModel.compareSet`. With two or more shots in it, ←/→
step only through those shots, in filmstrip order and wrapping, so a pair flips back and forth. Each
step goes through `hold`, so in Selected mode the client monitor follows; nothing new was needed for
that. The first ⌘-click keeps the shot already selected, as Finder does. A plain click or Esc ends
the set. Taking the on-screen shot out of the set moves the viewer to one that is still in it.

**Shift-click** (`selectRange`) adds every *visible* shot between the selected one and the clicked
one, skipping shots hidden by Good Shots Only, and combines with ⌘-clicks.

**A selection of two or more drives the client slideshow**, ahead of flags. It is the most deliberate
"show these" there is, and it is temporary: clear it and the slideshow falls back to the flags, then
to all visible shots. Selected rejects still play, because they were chosen. The client caption
says "selection".

With no multi-selection, ←/→ now walk only the shots the filmstrip shows (`isVisibleInFilmstrip`).
Before, they stepped through shots hidden by the filter.

## Google Drive upload via rclone (2026-11-10)

This Mac (macOS 12.7) is too old for Google's Drive desktop app, so Preferences → Google Drive
uploads through **rclone** (Homebrew, `/usr/local/bin/rclone`) driven as a subprocess (`Rclone.swift`).
It reads the normal `~/.config/rclone/rclone.conf`, so an account set up in Terminal (`gdrive`)
appears too. Sign-in runs `rclone authorize drive` (opens Google's page in the browser, prints a token
between `--->` and `<---End paste`), then `config create|update <name> … token=… --non-interactive`.
With a token, `--non-interactive` saves the remote and *then* prints an unanswered "refresh token?"
question as JSON. That is expected, and the remote works. The app creates `canontether` and only
offers Sign Out for accounts it created.

Each project goes to `<parent>/<project folder name>` (`DrivePath`, Core); switching project makes
that folder (`rclone mkdir` is idempotent, so no duplicate Drive folders). `DriveSync` (Lib, MainActor
singleton) holds a **persisted queue** (`~/Library/Application Support/CanonTether/drive-upload-queue.json`)
that is allowed to fall behind: one `rclone copyto` at a time, exponential retry capped at 5 min,
never dropped for failing, paused on an expired sign-in. Uploaded: shots + sidecars, merged
stack/HDR TIFFs, and the rewritten file after a cull. **Not** hidden bracket frames.

- **`rclone about` takes ~35 s on Drive.** It is not the sign-in check (a top-level `lsjson` is);
  free space is filled in afterwards.
- rclone prints a NOTICE that its **shared Google client ID is being retired** on every command;
  `Result.errorText` filters it. Preferences has fields for the photographer's own client ID, used
  on the next sign-in.
- Verified against the real Drive with a `swiftc` harness (folder create, no duplicate on re-create,
  upload, skip unchanged re-upload, cleanup). The browser sign-in flow itself is unverified.

## The focus check: the subject, at full resolution, against recent shots (2026-11-10)

Reported as "the out-of-focus filter let through a bunch of blurry shots, some motion blur". Measured
on that shoot (`~/Desktop/november 6 test`, Nov 9 frames: a moving masked model, ISO 3200, 1/125 s):
the old `FocusAnalyzer` scored **every** frame 86–93, blurred or not. No threshold could have fixed
it. Three faults, each now answered:

- **Wrong place.** "Sharpest 3% of tiles" on a dark frame is always a specular chain, a buckle or the
  floor at the frame edge, and those stay contrasty when smeared. `SubjectSharpness` measures the
  **head** (Vision body pose, which found it on 85/92 masked frames where face detection found
  almost none), else the camera's **in-focus AF points** (`CanonAFInfo`, parsed from MakerNote tag
  0x0026; Canon Y points up, coordinates are unrotated sensor pixels), else the whole frame.
- **Wrong scale.** A 1600 px sample is a 3.4× downsample, which erases a few pixels of smear. The
  subject is cropped at **full resolution** (cap 2048; 1024 cut a close-up's eyes off).
- **Normalisation rewarded darkness.** Gradient ÷ mean² explodes on dark frames. `CaptureSharpness`
  is Crété-Roffet's blur metric per direction — a ratio, so brightness cancels — taking the
  **worst** of four directions, since motion collapses one direction and leaves the rest.

**No absolute sharpness threshold survives a change of subject.** The mask (hard metal edges) and
the `Aug 13 Tests` client session (smooth skin) differ in raw sharpness by more than sharp and
smeared frames of one subject do: the threshold that caught the mask's blur rejected ~20% of the
client session, its sharp frames included. So `SharpnessBaseline` scores each shot as **% of the
median of the previous 20 shots** — how a photographer culls a burst. Sharp ≥ 78, soft < 70, and
remember "Check focus" counts as a failure for the filter. Result on the Nov 9 shoot: flags the 11
smeared/soft frames plus two silhouettes and an empty frame, misses 2 (0172 at 79, 0178), flags
no sharp frame; on a contiguous client-session run, under 9%, the ones inspected mostly genuinely
softer than the frame before.

- Readings are cached raw (`com.canontether.sharpness.v2`, "value,isotropy"), not as scores — a
  score depends on its neighbours. The old `com.canontether.focusScore` is deliberately never read.
- A verdict waits until every shot in its window is measured (`.pending` → no verdict), and
  measuring a shot pulls its predecessors in. Early shots of a project borrow the shots after them.
- **A shot is never part of its own baseline** (fixed 2026-11-10). It used to be, to fill out a short
  baseline, so a project's lone first shot scored 100% against itself, showed green and was tagged
  Sharp, then flipped to Soft and vanished from the filtered strip when the next shots arrived. Now
  a shot needs `minimumSamples` (4) *other* readings, so the first four shots of a project have no
  verdict until the fifth lands. `awaitsMoreShots` tells that apart from "still measuring":
  those shots stay visible under a filter with a grey badge (`passesFilter`, `PendingFocusBadge`),
  while a shot mid-measurement stays hidden as before. The first verdict is still delayed, but it
  is never a reversal.
- **"Motion blur" is relative too.** Isotropy (worst ÷ best direction) also depends on which way the
  subject's own edges run: a checkerboard under a perfectly round defocus reads 0.56. Motion is
  isotropy below 0.90 of the recent median, not an absolute number.
- `FocusAnalyzer` is unchanged and still drives focus stacking's live-view work; its thresholds are
  calibrated on its own numbers.
- The `autoJudged` marker is only written on shots the filter *failed*, so shots that passed the old
  check are re-judged under the new one; undone rejects stay undone.

**Labelling at the wrong zoom misled me twice.** Contact sheets squashed "1:1" crops to two-thirds,
and several frames I'd labelled sharp were visibly smeared at true 1:1 (the metric had them right).
Check ground truth at genuine 1:1 before tuning against it.

Covered by `Tests/CanonTetherTests/CaptureSharpnessTests.swift` (40 checks, run locally through a
`swiftc` shim since `swift test` segfaults here) and an end-to-end harness over the real folder.

## Shot Assistant: advice and settings changes per shot (2026-11-16)

**One switch, nothing to tune** (Preferences → Review → Shot Assistant). The photographer asked for
the assistant to be the only thing: the Focus Check / Exposure Check toggles, the noise-limit picker
and the auto-correct checkbox were all removed (2026-11-16). Both checks always run; the noise limit
is fixed at ISO 6400. Good Shots Only stays in the toolbar as the review filter.

A card at the top of the inspector judges the newest shot and proposes **one combined settings
change** (Apply / Undo, every value read back from the body), plus notes on what settings can't fix:
add or reduce light, high contrast, noise, focus. `ShotAdvisor` + `ExposureDrift` (Core, tested in
`ShotAdvisorTests`) are pure arithmetic; `ShotAssistant` (Lib) is the glue; `CameraViewModel
.applySettings` does the verified write. **Rules choose settings, never a model** — a wrong setting
ruins the next shot. A local LLM, if added, may only *explain*.

- **The solver** moves one lever at a time from the body's own choice lists. Brighter: shutter (down
  to 1/focal-length, never slower than already set), then ISO (to the noise limit), then aperture.
  Darker: ISO towards 100, then shutter, then aperture. Motion blur forces the shutter ≥1 stop faster
  and buys it back with ISO. **Never past 1/250 unless already shooting faster**: strobes on radio
  triggers are invisible in EXIF, and past sync they draw a black band. In P/Av/Tv, or with Auto ISO,
  exposure goes through exposure compensation instead.
- **Noise is effective ISO**: ISO × 2^(stops the shot will be lifted). Measured first, on real
  shoots ISO 100–10000: shadow noise off the RAW (NR off, `CIRAWFilter`) tracks ISO tightly across
  scenes (≈0.0020 at 800, 0.0033 at 3200, 0.0055 at 6400), so ISO *is* the noise measure on this
  body. The embedded JPEG is useless for noise — Canon's NR and JPEG compression put every ISO below
  one 8-bit level. A pixel estimator also failed on single frames (0.0001 at ISO 800).

### Exposure must not be metered off the frame (the replay that changed the design)

Replayed over the real 226-frame low-key shoot (`november 6 test`), a median-based meter called
**220 frames "4–6 stops under"** and would have opened to f/1.8. A head-region meter was no better
(mask, hair, partial detections). So exposure moves for only three reasons:
1. **Blown highlights** — objective data loss → darker by ⅓/⅔/1 by how much is gone.
2. **Nothing lit** — the brightest 1% below 0.25 encoded → +1 stop. Those frames turned out to be
   silhouettes against gels, which can be intended, so the note asks rather than tells.
3. **Drift** — p95 brightness vs the median of the previous 5 shots, ≥0.95 stop. The photographer
   changing a dial starts a new baseline (the assistant's own changes don't). Rolling, not anchored:
   they brightened the lights mid-shoot and an anchored baseline nagged 45 frames running. ±0.6–0.8
   stop is just recomposing.

Crushed shadows alone change nothing — on that set they *are* the look.

**There is no automatic mode any more** — it was built and removed with the other settings. If it
comes back, the design that was worked out: act only on faults no picture wants (blown highlights,
motion blur, ISO past the limit), never on drift or "nothing lit" (a strobe misfire, a cloud and a
light moved on purpose read identically; a silhouette may be the point), require two consecutive
shots asking for the same thing, cap at 1 stop, and stand down if the dials differ from the shot's
EXIF.

**Good Shots Only is `ShotAdvisor.grade`**: the same rules asked about the shot rather than the
camera, so a verdict never depends on what the body is set to now or whether it's connected. A shot
fails on any warning-or-worse: blown highlights, motion blur, focus not clearly sharp, nothing lit,
drift ≥1.5 stops, effective ISO past the limit. Notices (drift under 1.5, deep shadows) pass. Every
shot in the project is graded, not just the newest: `ShotAssistant` loads EXIF and brightness levels
for all captures (levels cached in the `com.canontether.levels` xattr as "p95,p99") and regrades the
lot whenever a reading changes — it's arithmetic over cached numbers, and drift depends on neighbours.
Replayed on the low-key shoot: 143 kept, 83 rejected (37 motion blur, 26 unlit silhouettes).

After the changes the low-key shoot gets advice on 97/226 frames (30 of them motion blur, from the
existing calibrated check); the bright studio shoot (`~/Pictures/CanonTether`) 134/453, mostly motion
blur. The replay harness reads the app's cached `com.canontether.exposure` xattrs and re-measures
sharpness with `SubjectSharpness`, so it reproduces exactly what the app sees. **Unverified on the
camera:** exposure-mode and exposure-compensation paths (`autoexposuremode`, `exposurecompensation`)
are standard libgphoto2 EOS names but this body's spelling hasn't been seen in the log; a rule whose
setting the camera doesn't report simply proposes nothing.

## Side panel parts are switchable — review-only mode (2026-11-30)

Preferences → General → Side Panel: **Camera settings**, **Shot Assistant** (the existing
`assistantEnabled` key) and **Scopes** (`InspectorLayout` keys `showCameraSettings` / `showScopes`,
all default on). All three off removes the right-hand column entirely — a stripped-down review-only
window. Hiding is display only: capture, downloads, live view, the client screen and Good Shots Only
(graded by `ShotAssistant.regrade`, which runs whether or not the assistant card is shown) are
untouched.

With the settings list *and* the assistant off, nothing reads `CameraViewModel.settings`, so
`refreshSettingsIfIdle` stops polling the camera (`InspectorLayout.needsCameraSettings`) — the body is
left entirely to its own dials, and polling resumes within one interval when either comes back on.
HDR/timelapse read the settings they need themselves, never the polled list.

## Low disk warning (2026-10-16)

`DiskSpace` (Core, unit-tested) turns free bytes into **shots left**, measured from the project's own
recent shots (median per release, RAW+JPEG summed; 30 MB until there are shots to measure — this
project measures 23 MB). 1 GB is always held in reserve. Low below 300 shots or 5 GB, critical below
50 or 2 GB, full below one shot. `DiskSpaceProbe` (Lib) surveys every disk a frame touches — capture
folder, this Mac's disk (staging and stack scratch live there whatever the project is), each
*mounted* backup — once each, and `CameraViewModel.refreshDiskSpace` publishes a banner. It runs
every 30 s and after every shot: bracket and timelapse frames never reach `handleNewCapture`.

Jobs **refuse to start** if they can't fit, rather than failing part-way: timelapse (frames × (RAW +
developed 16-bit TIFF) — ~150 MB a frame, 300 frames ≈ 45 GB), HDR (9 frames, its maximum, + TIFF),
focus stack (JPEG frames + TIFF on the project, plus ~120 MB a frame of decode scratch on this Mac).
The app shutter only re-checks once a disk is already critical, to keep shutter lag off the normal
path; the body's shutter can't be refused, so for that the banner is all there is.

**`volumeAvailableCapacityForImportantUsage` reads ZERO on non-boot volumes** — measured on an empty
APFS disk image, which reported "Zero KB free". Trusting it would have put every backup drive in a
"Disk full" banner. Take the max of it and `volumeAvailableCapacity`.

## Backup: every capture to more than one disk (2026-09-28)

Until this, a frame landed in exactly one folder on one drive — and on a tethered shoot the camera
often isn't writing a card either, so for a stretch of time the only copy of a client's session was
on a single disk. It was the one failure in this app that loses work rather than costing time.

`CaptureBackup` (Core, Foundation-only so the tests run in CI) mirrors each capture to a list of
destinations **concurrently**, because the drives are independent and writing to three in series
makes a shoot three times as slow to reach safety. The standard shape is the working copy on the
internal disk plus two separate externals; nothing limits the count.

- **An absent destination root is never created.** This is the trap the design exists around: when
  an external unmounts, its `/Volumes/<name>` folder simply disappears, and creating directories
  along that path writes to the **boot disk** instead — silently filling the startup volume with
  what looks like a successful backup, somewhere nobody will look. A missing root is `.notMounted`.
- **Copies are verified by size**, and a short file is deleted rather than left looking finished. A
  copy onto a full disk, or a drive pulled mid-write, leaves a truncated file and no error worth
  trusting. Size rather than a checksum deliberately: it catches the failures that actually occur
  here for the cost of a `stat`, where hashing every frame means reading it back off every drive.
- **An identical copy already present is skipped**, so a drive plugged back in mid-shoot catches up
  without re-copying, while a *different*-sized one is replaced as a failed earlier attempt.
- **Failures never propagate.** A backup drive that has been unplugged must not break the shoot; the
  photographer is told, not stopped. The warning names the drive — "backup failed" with no name
  leaves them unable to act without digging through a log mid-shoot — and repeats only when it
  changes, since an unplugged drive is unplugged for every frame.

The copy runs **detached from the session actor** (`mirrorToBackups`). The actor is what the tether
watch and every camera command need; blocking it on a sleeping USB drive would stall the next frame.
The shot is already safe in the project folder before this starts, so the backup can take its time.

Layout under each root is `<project folder>/<any subfolder>/<file>`, keeping the project's own name
so one external can hold several shoots and a restore is a drag rather than a reconstruction.

Destinations live in `BackupSettings` as **plain paths, not security-scoped bookmarks** — this app is
deliberately unsigned and unsandboxed, and a path is what it can actually reopen next launch.
Preferences → Backup Drives shows each one's connected state as the list is drawn.

Covered by `Tests/CanonTetherTests/CaptureBackupTests.swift` and two `swiftc` harnesses (16 checks on
the engine including the `/Volumes` trap, 6 on settings persistence).

## HDR: dynamic range, not a tone-mapped look (2026-09-29)

Toolbar → HDR shoots three RAW exposures and merges them. The brief was explicit: expand dynamic
range, avoid the cliché.

**The cliché comes from *local* tone mapping** — operators that decide a pixel from its
neighbourhood, producing haloes and flat, crunchy midtones. `HDRMerge` has no local operator at all.
Frames are combined in linear light, the result is anchored to the *metered* frame so its midtones
land exactly where that frame put them, and the only tone manipulation is a **global** shoulder
above `defaultKnee = 0.75`. Below the knee output equals input, bit for bit. Shadows are never
lifted — that is the other half of the cliché, and the information is now in the file for anyone who
wants to.

- **The shoulder is C¹ at the knee.** A slope discontinuity there draws a visible band across a sky.
- **Sample weighting is a raised cosine, not a triangle.** A triangle's corner at the midpoint makes
  two overlapping exposures cross with a discontinuous derivative — banding, again in skies.
- **Nothing is extrapolated.** Past what the bracket photographed, the merge carries the best
  estimate any frame supports and stops. Inventing detail is how a merge produces convincing
  nonsense.

### RAW is the point, and ImageIO throws it away

Measured on a real CR2 from this body: **ImageIO's decode returns 8 bits per component and clips at
white**, discarding precisely what RAW is for. `CIRAWFilter` rendered into `extendedLinearSRGB` with
`boostAmount = 0` and gamut mapping off returns float running **−0.05 … 1.97** — nearly a stop of
headroom above white before any bracketing. `HDRRenderer` therefore uses Core Image, not the
ImageIO path `FocusStackRenderer` uses, and `HDRMerge.Frame` takes **linear** light.

Well-exposedness is still judged on the *encoded* position: linear puts a midtone near 0.18, so
weighting there would dismiss most of a correctly-exposed frame as nearly black.

### Capture

Three frames — the range comes from the bracket's *width*, and more frames inside it buy overlap the
weighting already handles, at the cost of RAW downloads and chances to move. Darkest first, so the
frame holding the highlights lands before anything drifts.

**Shutter only.** Aperture would change depth of field between frames and make the merge blend
differently-focused images; ISO would change the noise floor, the very thing a bracket improves.
`ExposureGrid` measures shutter as `-log2(seconds)`, so its scale *rises* as the frame darkens — the
first version had that sign backwards and shot the bracket inside out, which merges perfectly
cleanly and quietly holds less range. There is a test pinning the direction.

Out-of-range is **refused**, not shot at whatever is nearest. The shutter is restored with retries
and a read-back, like `restoreImageFormat` — leaving the body two or four stops off metered would
ruin the next shot with nothing to say why. Frames are grouped in a `<stamp> HDR` folder and hidden
from the gallery exactly as a focus stack's are; only the merged `-hdr.tif` appears.

### No alignment, deliberately

A bracket is a couple of seconds under app control on a tripod, and registering *differently exposed*
frames is a harder problem than registering a focus stack — a bad estimate smears the highlights the
bracket exists to recover. If a frame moves, reshoot.

### Two debugging lessons from building it

- **The first end-to-end test merged three CR2s that turned out to be different scenes.** The garbage
  output looked exactly like a coordinate bug, and I "fixed" it by flipping the strips — which was
  wrong, and only showed up as wrong once the test used three copies of one frame. Verify a pipeline
  on inputs you have actually looked at.
- Core Image's origin is bottom-left so `bandRect` is computed from the bottom, but
  `render(toBitmap:)` fills top-down within those bounds. The conventions cancel; the obvious
  correction is the bug.

Covered by `HDRMergeTests`, `HDRPlanTests`, and two `swiftc` harnesses (78 + 15 checks). The renderer
is verified on real CR2s; the *bracket* is unverified until it runs on the camera.

### A shutter change must be read back before firing (2026-09-29)

First real HDR brackets. The ±2 shot exactly as planned; the ±4 did not:

    planned  1/1000  1/60    1/4
    shot     1/1000  1/1000  1/60

Every frame after the first fired at the **previous** frame's speed — a duplicate dark frame, half
the intended spread, and the merge anchored to the wrong exposure. Nothing in the log said so,
because every command had succeeded.

The cause was a fixed 250 ms settle between `set-config shutterspeed` and the release. Measured on
this body a two-stop change lands inside it and a four-stop change does not, which is why the
narrower bracket looked fine and hid the bug. `confirmShutterLocked` now polls `get-config` until
the body reports the speed actually asked for, and the bracket fails loudly if it never does.

**Third time this lesson has been paid for here** (`restoreImageFormat`, `restoreShutter`, now this):
the camera acknowledging a setting is not the camera having applied it. Any setting that must be in
effect before the next command needs a read-back, and any fixed delay is a guess that is wrong for
some magnitude of change.

### "No increased range" can mean the scene had none (2026-09-29)

The correctly-shot ±2 bracket recovered **0.00 stops**, which looked like a broken merge and was not.
Measured in linear light, the metered frame's brightest pixel was **0.11** and the +2 frame's was
0.46 — the whole scene sat in the bottom eighth of the range, three stops clear of clipping. There
was nothing above white to recover, so the merge correctly returned the metered exposure.

Worth knowing when testing: an HDR bracket only shows its value on a scene that *exceeds* one
exposure — a window in a room, a lamp in frame, a bright sky. On a dim evenly-lit subject the honest
result is no visible change, and the status line says so ("the scene already fitted in one
exposure") rather than inventing a difference.

`CIRAWFilter` with `boostAmount = 0` renders darker than a normal RAW conversion, because Apple's
default tone curve is doing the lifting in the usual path. That is correct for measurement — the
merge wants scene light, not a rendering — but it means linear values read lower than intuition
suggests, and 0.11 is a dim scene rather than a broken decode.

### The merge had no photographic rendering, and looked terrible (2026-09-29)

The first working HDR output was correct and ugly. Measured against an ordinary conversion of the
same frame:

    wall (unclipped)   merged 39.5 27.7 19.6   normal 34.1 19.2  6.6
    plant (shadow)     merged 13.5 16.4 17.4   normal  5.4  8.0  8.8

Shadows more than twice as bright, blue three times too high — flat, washed and cold. The cause:
`CIRAWFilter` with `boostAmount = 0` was used to get *scene-linear* data for merging, which is right,
and then the result was encoded straight to sRGB — which has no toe and no colour rendering. **The
camera's rendering was removed for measurement and never put back.**

`HDRToneCurve` learns it instead of inventing it: the reference frame is decoded twice, linear and as
normally rendered, and the transfer between them is built per channel from millions of paired
samples. Three attempts were needed to make it work, and the failures are the useful part:

- **Render first, then fit highlights above white — impossible.** An ordinary rendering already
  reaches display white at linear 1.0, so there is no headroom left. Every recovered highlight
  collapsed onto white, and because the three channels reach white at slightly different points, a
  recovered sky came back **cyan**. Compression has to happen in *scene* terms, before the
  rendering, which is also what a photographer does: pull the highlights down, then develop.
- **An asymptotic knee does not give separation.** Folding everything above a knee into the band
  below 1.0 left a sky at 0.958 linear, which an ordinary rendering maps to white anyway. Showing
  recovered detail means rendering it *darker than white*; there is no way around spending display
  range on it. The compression is now extended Reinhard anchored to a measured `sceneWhite` (a 99.9th
  percentile from a 600 px trial merge — the maximum would let one specular glint darken the whole
  picture).
- **Handing over to the extension at saturation made it mottled.** The learned curve saturates within
  a few bins of the top, so a ramp from there to white was extremely steep and amplified tiny
  differences into blotches: a sky that is provably clean in the source frame came back speckled.
  The handover is now at `holdBelow = 0.6` of the rendered maximum, spreading the whole remaining
  input range across the whole remaining display range, which is gentle by construction.

**Verify a colour complaint against the source before blaming the pipeline.** The strong cyan through
the window looked like a merge bug and is real: the dark frame, correctly exposed for the window and
normally rendered, reads 18.9/96.2/188.2 there. The camera's white balance is set for the tungsten
interior, so the daylight outside genuinely is that blue.

Still imperfect: speckle remains in the *brightest* part of a recovered sky, where the tone curve is
steepest and the darkest frame's own noise is amplified by the 16x exposure scaling. Next thing to
try is weighting by noise as well as well-exposedness, so a bright region prefers the frame that
photographed it at a higher signal level.

### Automatic bracketing: shoot until the scene is covered (2026-09-29)

Toolbar → HDR now measures rather than guesses. A fixed ±2 or ±4 is a guess about a scene nobody has
looked at: it wastes frames on an evenly-lit subject and falls short of a window in a dark room.
`HDRAutoBracket` shoots the metered exposure, measures what it lost at each end, and walks outward
until nothing important is still clipping or still in the noise. The fixed spreads remain in the
menu.

Per frame, `HDRRenderer.coverage` reads two fractions off a 500 px linear decode: **clipped** (any
channel at or above the frame's white point — a blown red leaves the colour wrong even where the
other channels hold) and **crushed** (luminance under `noiseFloor`, about nine stops down, judged on
luminance because a deep blue shadow is not a fault).

Measured on the real window-in-a-room bracket:

    1/2000 (-4)   clipped  0.000%   crushed 77.3%
    1/125  ( 0)   clipped 12.109%   crushed 25.6%
    1/8    (+4)   clipped 26.099%   crushed  0.0%

which walks to −4…+4 in two-stop steps: five exposures, filling the gaps a manual ±4 leaves.

Calibrations worth keeping:
- **`clippedTarget` is 0.1%, not zero.** A specular reflection off glass or metal has no detail to
  recover at any exposure, and chasing it would add frames forever.
- **`crushedTarget` is looser (2%)** because deep shadow is often *meant* to be black — but it errs
  toward shooting the extra frame, since a noisy floor cannot be fixed afterwards and a spare
  exposure costs seconds.
- **Two-stop steps.** The merge weights samples by how well exposed they are and needs each tone to
  appear usably in more than one frame; four stops meet only at the edges of each frame's usable
  band, where the weighting is weakest and the noise worst.
- **Highlights are extended before shadows.** A blown highlight is unrecoverable and obvious; a
  noisy shadow is neither, so when the frame cap bites, the dark end is the better place to have
  spent frames.
- Only the *outermost* frames decide. A clipping middle frame is already covered by a darker one.

Running past the body's shutter range stops the bracket with what it has rather than failing — the
frames in hand are a real bracket, just narrower than the scene wanted.

## Timelapse with exposure ramping (2026-09-29)

Toolbar → Timelapse. Holds exposure as the light changes across a day-to-night sequence, then
develops every frame with the correction that makes the exposure changes invisible.

### Bulb ramping is not available here, and is not the right answer anyway

The classic hardware approach — an external meter driving a bulb timer, so exposure can move in
arbitrarily small amounts — cannot be reproduced on this rig. **This body exposes no bulb control
anywhere in its config tree**, and the PTP/IP link's command latency runs 0.2 s to over 2 s, so
timing a bulb exposure to the tens of milliseconds smooth ramping needs is not possible.

It is also unnecessary. That device needed continuously-variable exposure because it committed to a
rendered image at capture time. Here every frame is RAW with its exact exposure in EXIF, so the step
can be taken in the body's own 1/3-stop clicks and **removed afterwards**: a frame shot 1/3 stop
darker is developed 1/3 stop brighter and the seam disappears. That also corrects two things bulb
ramping cannot — shutter timing error, and the light changing between one frame and the next.

### The controller

`ExposureRamp` holds exposure roughly right and changes it as rarely as possible, because every
change is something the deflicker pass has to undo. Four things earn their place, each with a
failure mode behind it: a **deadband** (without it a reading hovering at the boundary toggles the
exposure every frame — many small seams instead of a few clean ones), a **one-click rate limit**
(a large correction stretches noise and highlight roll-off differently from its neighbours, which no
gain can undo), **smoothing** (so headlights or a bird do not drive a permanent change), and
**crediting each correction immediately** against the error — without it the controller keeps seeing
an error it has already answered and over-corrects by several clicks, which reads as the exposure
surging past the light and coming back.

Measured against a simulated 10-stop sunset over 600 frames: holds within a stop, ~30 clicks.

**The deflicker smooths the *rendered* sequence.** The first version divided the exposure back out to
recover the scene's own light and smoothed that, which does nothing at all — dividing out the
exposure removes precisely the steps that need correcting, leaving a curve that is smooth by
construction. The window must also be wider than the gap between exposure changes, or a step is
merely softened rather than spread.

### Shutter first, then ISO, never aperture

`ExposureLadder` turns "a third of a stop more" into settings the body will take. Going brighter it
lengthens the shutter up to the interval and only then raises ISO; going darker it brings ISO back
to base before shortening the shutter, so the sequence returns to base ISO as soon as the light
allows. **Aperture never ramps** — the iris does not return to exactly the same position shot to
shot, so ramping it introduces the very flicker the feature exists to remove, and would change depth
of field through the sequence.

Running out in either direction returns `nil` rather than silently holding, so a night ramp reports
that it has reached the end of its range.

### Metering, and frame timing

Brightness is the **70th percentile** of linear luminance, not the mean: the mean of a landscape is
dominated by whichever of sky and ground is larger, so a slightly different framing meters
differently for no visible reason. The target is set by the **first frame** — the photographer
framed and metered it, and the ramp's job is to hold that look rather than impose one.

Frames fire on the interval's *grid* rather than sleeping a fixed gap after each one: metering and
downloading take a variable time, and a fixed gap makes the sequence drift and its motion uneven.

Corrected 16-bit TIFFs are written to a `Developed` folder beside the RAWs. The gain is applied as
`CIRAWFilter.exposure`, in **linear light before rendering** — a gain applied to already-rendered
values lightens shadows and highlights by different amounts and leaves a different seam behind.

Covered by `ExposureRampTests` and two `swiftc` harnesses (12 + 17 checks). Unverified on the camera.

### …and must refuse to guess when the link is down (2026-09-29)

The interface filter above was not enough, and the way it failed is worth keeping. Measured across
one afternoon, discovery tried **three different bogus addresses** — 169.254.57.52, .63.248 and
.199.60 — each costing a 100-second connect timeout, then reached the camera in 3–5 seconds once it
finally looked at the right one. Times from first discovery to `Connected`: 476 s, 283 s, 158 s,
150 s, 86 s — against 3.9 s when it started with the right address.

Both defences failed for one reason. When the camera's link is down, **this Mac has no link-local
address at all**, so `linkLocalInterfaces()` returns empty — and the filter was written as
`!localInterfaces.isEmpty && !contains(interface)`, which *skips the check* in exactly that case.
The code then fell back to `candidates.first`, and on a Mac with Wi-Fi up the first link-local
address belongs to AirDrop or similar. The ICMP check did not save it either: those peers are real
hosts and answer pings perfectly happily.

So: an empty set of local link-local interfaces is now **the answer, not the absence of one** —
the wired link is not up, there is nothing on that network to find, and discovery returns `nil` and
waits. The remembered address is tried first when it answers, since it is the one host known to have
been the camera. There is no blanket fallback any more.

**A filter that disables itself when it has no data is not a filter.** It reads as a safety check and
behaves as an unconditional pass, precisely in the conditions that make it necessary.

### Discovery must be scoped to the camera's own interface (2026-09-29)

Reported as "the camera and app aren't pairing" and then as "extremely slow" — it was both, and one
bug. Eight minutes and five 100-second connect timeouts before it got through.

`networkCameraIP`'s fallback took the **first** `169.254.x` address in the whole `arp -an` table.
On a Mac with Wi-Fi up, that is somebody else's AirDrop peer:

    ? (169.254.57.52)  at 32:3e:… on en1 [ethernet]   <- Wi-Fi peer, what the app chose
    ? (169.254.76.171) at …      on en0               <- the camera, answering ping in 0.3 ms

Every log line looked healthy — `found camera at 169.254.57.52, connecting...` — because discovery
was confident and wrong. The camera was on Ethernet the whole time, link active at gigabit.

Two defences, either of which would have prevented it:

- **Only interfaces where this Mac holds a link-local address of its own** are considered. The
  camera is a neighbour on the cable; it cannot be on an interface this Mac has no link-local
  presence on.
- **Candidates must answer ICMP** before being handed to the connect path. An address that does not
  reply is not worth a 100-second timeout. ICMP remains safe during pairing — the footgun is a TCP
  connect to 15740, not a ping.

**A confident wrong answer is worse than no answer.** Discovery reported success at every step, so
the failure looked like the camera's fault — the very thing the "silent camera isn't broken" note
warns about, in the opposite direction.

### A download wait must outlast the exposure (2026-09-29)

Automatic HDR "wasn't getting the whole range". It was stopping one frame short, every time, in the
one place it mattered:

    13:22:40.841  set shutterspeed=1.6      the +4 frame, a 1.6-second exposure
    13:22:43.242  restore to 1/10           gave up
    13:22:45.059  tether: downloaded 1 camera-shutter frame(s)   <- it arrived, late

`drainDownloadsLocked` counts three empty 600 ms rounds — about 1.8 s of patience — starting the
moment the shutter is released. A 1.6-second exposure has barely *finished* by then, so the frame is
declared missing and the bracket abandons precisely the long exposures it exists to take. The shadows
it was extending for stayed crushed, and the frame turned up afterwards in the tether watch.

The wait now starts counting only after `exposureSeconds + downloadSlack`. **A frame cannot arrive
before it has finished being taken**, so silence before then carries no information at all. Every
bracket path passes the shutter speed it just used; the timelapse does too, where night frames get
long.

**Watch for this shape generally:** a timeout calibrated on short operations, applied to a feature
whose whole purpose is the long ones.

### Expose the merged scene, not the metered frame (2026-09-29)

An HDR of a dark room with a bright window kept coming back looking like the dark room: "flatter, but
hardly more detail". The bracket was blameless — auto-bracketing walked to −2…+4 and the +4 frame
measured `crushed 0.0%`, so every shadow was recorded. The information was in the file and rendered
at the brightness the **metered** frame gave it, which is to say black.

That was the original design — anchor the result to the metered exposure so the picture keeps the
rendering it was shot with — and it is wrong for a bracket. The whole reason to shoot one is that
*no single frame's exposure is right for the scene*. `HDRRenderer` now measures the merged scene's
median and exposes it to middle grey (`targetKey = 0.18`), bounded to ±3 stops because a median can
be misled by a frame that is mostly dark wall. Applied in linear light, before the curve, because it
is an exposure change.

On a real bracket: scene key 0.0032, exposed +3 stops, and the interior goes from unreadable to fully
open with the window unchanged.

**The diagnostic failure is the more useful lesson.** For several rounds an offline harness was used
to show "before and after" renders, and the harness picked its reference frame with
`HDRRenderer.referenceIndex(for:)` — a median of the exposures, which on an even-sized bracket lands
on the *brighter* middle frame — while the app passes the metered frame explicitly. Every comparison
was therefore two stops apart before any of the changes being demonstrated. A shadow lift was
credited with an improvement that was mostly an exposure difference, and the real defect stayed
hidden behind it.

**A harness must reproduce the caller's parameters, not just its code.** The harness now takes the
reference index from the environment so it can be forced to match the app exactly.

### Range compression flattens; put the contrast back (2026-09-29)

The photographer's verdict on the first merge that got the range right: *"took that output into
Lightroom, bumped the contrast +60 and was pretty happy"*. That is the most useful kind of feedback —
it says the range is correct and the rendering is flat, which are two different problems.

Flatness is inherent to what the merge does. Fitting eight or ten stops into a display squashes the
upper midtones (Reinhard) and raises the bottom (the shadow lift), and neither puts the slope back
through the middle. `HDRToneCurve.contrast` blends in a smoothstep S at `contrastStrength = 0.45`,
which lands near the +60 that was being dialled in by hand.

It is applied **before** the shadow lift, so the lift has the last word: an S-curve applied
afterwards re-darkens the bottom end and undoes exactly what the extra exposures were shot for.
Smoothstep pins 0 and 1, so neither black nor white moves, and mid-grey stays put so the picture
does not change overall brightness. Global, like every other stage here, so it cannot halo.

### Some scenes cannot have both, and that is physics

The same bracket showed the limit. Its room midtone sat about **9 stops** below the window, and a
display holds roughly **2.5 stops** above middle grey. Rendering the room at middle grey therefore
*must* put the window near white; no global curve can do otherwise. The levers are where the room
sits (`targetKey`, and `keyAdjustmentLimit` which is usually what actually binds — this scene wanted
6.6 stops of lift and got the capped 3) and nothing else, short of local tone mapping, which is the
look this feature exists to avoid.

Worth saying out loud when a result disappoints: check whether the scene is asking for more range
than the output medium has, before changing any code.

## HDR renders by fusion, not tone mapping (2026-10-07)

The merged output went through several rounds of being wrong in different ways — dim, then flat,
then garish, then fluorescent — and each fix was a constant chosen by code that cannot see the room.
Brightness (`targetKey`), contrast strength, saturation exponent: three aesthetic judgements, all
interacting, none of them measurable. The honest read is that the whole approach was wrong.

**Merging to radiance and then rendering it means inventing a rendering.** The bracket already
contains the answer: for every part of the scene some frame exposed it correctly, and the camera
already knows how to render a correctly-exposed frame — that is what its own processing does.

`ExposureFusion` therefore decodes each frame with `CIRAWFilter` **left alone** (no `boostAmount = 0`,
no linear working space) and blends the *rendered* frames, weighting each pixel by how well exposed
it is. The output is the camera's own rendering everywhere, chosen per region. There is no key, no
tone curve, no saturation control, and nothing to dial.

- **Blending is on Laplacian pyramids.** A hard cut between exposures wherever the weights change
  quickly *is* a halo; combining band by band spreads each transition over that band's own scale.
  `StackPyramid.gaussianPyramid` was added for the weight maps, which have no detail to subtract.
- **Weights come from luminance, not per channel.** Weighting channels separately pulls a saturated
  red toward whichever frame placed *red* near mid-grey, which shifts hue.
- Weights are normalised per pixel, so a region no frame exposed well does not come out darker than
  its neighbours for no visible reason.

`HDRMerge` and `HDRToneCurve` are deleted. They were a correct radiance merge and a learned tone
curve, and neither is part of the product any more; leaving them would be dead code that reads as
live.

### What the discarded approach taught

Kept because the facts are durable even though the code is gone:

- **Preserving colour ratios exactly is what over-saturates.** Scale a dark saturated orange up three
  stops and its red pins at 1 while its blue is still low. A camera's per-channel curve hides this by
  compressing each channel separately, which desaturates bright colours as a side effect — lose that
  and it must be put back deliberately.
- **A tone curve applied per channel is a saturation and hue shift**, not a brightness change.
- **The exposure lift dominates everything downstream.** A dim room brightened three stops is a
  bright room whatever the curve does.
- Some scenes genuinely cannot hold both ends: that room's midtone sat ~9 stops below its window and
  a display holds ~2.5 stops above middle grey.

### And a process failure worth not repeating

Sliders were added for these three constants, and that was wrong — the photographer had said from the
start that the app should work things out rather than expose knobs, and had already had the manual
controls stripped out of the focus panel for the same reason. **Reaching for a setting is what to do
when the problem is genuinely a matter of taste, not when the problem is that the approach is wrong.**

## Simplified vs Advanced mode (2026-11-06)

The default app is **simplified tethering**: capture, live view, and assistant/client review. Focus
Stack, HDR and Timelapse only appear in the toolbar with Preferences → General → **Advanced mode**
on (`@AppStorage(AdvancedMode.key)`, default off). Turning the mode off only hides the buttons —
it doesn't cancel a running job or close an open focus-stack window.

Every toolbar control shows its **title next to its icon** (`ToolbarLabel`), so nobody has to learn
what an icon means. A plain `Label` in a macOS toolbar shows only the icon unless the user switches
the toolbar to "Icon and Text". `ToolbarLabel` is an explicit `HStack` so the toolbar can't drop the
title. The segmented pickers (what the client sees, Latest/Hold) use text segments for the same reason.

**Labels make the toolbar wide, and anything that doesn't fit drops silently into the » overflow
menu.** The first build of this hid Preferences there, and with it the very toggle being added. The
fix has three parts: the window title is hidden in the toolbar, the minimum window width is 1220
(measured as the width at which the whole simplified toolbar fits, with the one Good Shots Only button; it was 1370 while there were two filter buttons), and Preferences… is in the app
menu with ⌘, so it can always be reached. Advanced mode's extra buttons can still overflow on a
narrow window. When adding a toolbar control, check the toolbar at the minimum width.

## Keep Awake must keep the *display* on (2026-11-06)

Reported as "the Keep Awake button isn't working", and it really did nothing. `GPhotoSession`'s App
Nap guard holds `.userInitiated` for the app's whole lifetime, and that already includes idle
*system* sleep. Keep Awake asked for the same thing, so pressing it changed nothing, and the screens,
the client monitor included, still went dark on the display-sleep timer. It now also holds
`.idleDisplaySleepDisabled`, and `pmset -g assertions` shows `PreventUserIdleDisplaySleep`. To check
what an assertion really holds, read `pmset -g assertions`; the option names don't tell you. Its
output isn't valid UTF-8 (device names), so decode it as Latin-1.

## Next steps
- Confirm how the "other Mac" (where this was reopened) currently connects to the camera — USB or Ethernet — since that determines whether to resume the Ethernet investigation or go straight to USB + libgphoto2.
- If USB: install `libgphoto2`/`gphoto2` via Homebrew, confirm `gphoto2 --auto-detect` sees the camera, then start building the app (SwiftUI native app was the agreed shape; scope included tethered capture, live view, camera settings control, and post-capture preview — build capture first, layer in the rest).

## Camera image review: capture target is a preference (2026-11-10)

On "Internal RAM" a frame never touches the card and **Canon shows no image review for it**, so the
rear screen stays blank after every tethered shot. That was the app's hardcoded choice (for speed).
Preferences → General → Camera → "Show shots on the camera's screen" (`CameraReviewSetting.key`,
default off) switches `capturetarget` to "Memory card" instead: the body writes the card, reviews
the shot, and gphoto2 downloads it from there. `GPhotoSession.applyCaptureTarget` runs on connect
and again when the toggle changes, **live, with no reconnect** — libgphoto2's `_put_CaptureTarget`
pushes the value to the camera immediately (read in `camlibs/ptp2/config.c`). In card mode it reads
`/main/status/availableshots` and warns on 0, since a body with no card refuses to fire.

The shell is launched with `--keep`, so card captures stay on the card (a second copy of the shoot).
Harmless in RAM mode: ptp2's `delete_file_func` returns OK without doing anything for `capt*` files,
and the RAM buffer is freed by the driver's own `transfercomplete` after the download.

Unverified on the camera, including how card mode interacts with focus/HDR brackets, where the
review display could compete with the live-view re-arm. If brackets misbehave with it on, force
RAM for the bracket's duration (same shape as `withJPEGCapture`).

## EOS R5 over Wi-Fi (2026-11-10)

The R5 has no Ethernet; it tethers over Wi-Fi in **"Remote control (EOS Utility)"** mode (not
"Connect to smartphone", which gphoto2 can't use). It speaks the same PTP/IP as the 1DX II's wired
LAN, so the gphoto2 `ptpip:` connect path is shared unchanged. What *didn't* carry over was
discovery: every heuristic in `networkCameraIP` assumes a direct cable with 169.254 addresses on
both ends, and on Wi-Fi the camera sits on the router's subnet among phones and printers.

- **Wi-Fi cameras are found by their SSDP announcement** of Canon's
  `ICPO-WFTEOSSystemService` (`CameraAnnouncementListener`, parser `SSDPAnnouncement` in Core).
  The announcement is identity; its source address is where to connect; a ping confirms it's
  current. Matched on the service type only — never on "canon", since Canon printers speak UPnP.
- **M-SEARCH goes out of non-link-local interfaces only.** Passive listening can't disturb a
  pairing camera, but the wired 1DX II is touchy (see the 15740 notes), so no new packet is ever
  sent onto the 169.254 link. The wired path runs first and is otherwise untouched.
- **A remembered Wi-Fi address must match the remembered MAC** (`lastKnownCameraMAC`). On a cable
  an address is an identity; on Wi-Fi DHCP gives it to the next phone, which answers pings fine.
- Verified on this Mac: binds :1900 alongside other listeners, joins the group on en0 and en1, the
  search reaches the wire, other UPnP devices on the Wi-Fi reply. Note the Claude Code shell
  sandbox blocks inbound multicast — a "nothing replied" test from there means nothing.

**Unverified on an R5.** Expect: the camera prompts once to pair with gphoto2's PTP/IP identity;
CR3 is already handled everywhere `.cr2` is; R5 config paths (`capturetarget`, `eosremoterelease`,
`manualfocusdrive`, `imageformat` choices) may differ from the 1DX II's and are where focus
stacking / HDR / JPEG-bracket code is most likely to need adjusting. Wi-Fi throughput makes a
45 MP RAW several seconds per frame — C-RAW or JPEG shoots much faster.

### JPEG to the Mac, RAW stays on the card (2026-11-30)

Preferences → General → Camera → "Send only JPEGs to the Mac — keep RAW on the card"
(`CameraTransferSetting.jpegOnlyKey`). Built for R5 Wi-Fi shoots, where a 45 MP RAW costs seconds a
frame. Body on **RAW+JPEG**; no app-side filtering — it is stock gphoto2:

- **`--keep-raw`** (launch flag): both `capture-image-and-download` (`main.c` `save_captured_file`)
  and `wait-event-and-download` (`actions.c`) download only names containing `.jpg`/`.JPG` and leave
  the rest on the camera — so **HEIF is left too**. Confirmed in the 2.5.32 source and in the bundled
  binary's `--help`.
- **The capture target is forced to the card** while it's on. With the target on RAM, a RAW that
  isn't downloaded is *dropped*, not kept. `applyCaptureTarget` reports loudly if the card target
  can't be set or the card is full.
- **Being a launch flag, toggling it restarts the shell** (`refreshCaptureTarget`, under the command
  lock). Reconnect on a paired R5 is expected to be seconds; on the wired 1DX II it could mean a
  re-pair, which is why it's only done on an explicit toggle.
- Kept RAWs are parsed from `FILEADDED <name> <folder>` / `Keeping file <path> on the camera`
  (`CaptureOutput.filesLeftOnCamera`). `--keep` prints "Keeping file" after a *downloaded* file too,
  so names that were also saved are excluded — the 1DX II's normal RAM output is a test case.
- **RAW-only body** = nothing reaches the Mac, silently. `RawOnlyDetector` flags a RAW whose JPEG
  hasn't arrived in 12 s (the pair's two events can land in different polls, either order), and
  `ImageQualityCheck` reads `imageformat` at connect and warns on RAW-only *or* JPEG-only (the
  latter keeps no RAW, invisible until after the shoot). Unnameable hex values are `.unknown`, never
  guessed.

Covered by `JPEGOnlyTransferTests` (23 checks through the `swiftc` shim). **Unverified on an R5**:
the R5's `capturetarget`/`imageformat` spellings and the event order of a RAW+JPEG pair over PTP/IP.

### Any R5: R5, R5 Mark II, R5 C (2026-11-30)

- **Over PTP/IP libgphoto2 has no model list at all** — every network camera is the generic
  `"PTP/IP Camera"` (ptp2 `library.c` `ptpip_models`), and Canon EOS capture is chosen at runtime
  from DeviceInfo: Canon vendor + `EOS_RemoteRelease` supported (`camera_capture`). So the R5,
  R5 Mark II and R5 C get exactly the 1DX II's treatment over Wi-Fi. Over USB the Mark II isn't
  listed even in 2.5.34 and falls to `"USB PTP Class Camera"` (capture + preview + config), then
  the same runtime EOS path.
- The app bundles **libgphoto2 2.5.34** (latest, May 2026). Its "canon eos: remoterelease config
  values changed" is the `Press Half AF`/`Press Full MF` list, which `releaseSequence` already
  matches — the 1DX II has been shooting on it.
- SSDP match widened to any `ICPO-…EOS…` service type; other Canon UPnP services are logged and
  never connected to. Searches alternate Canon's exact type with `ssdp:all`, so a body advertising
  a variant name still answers.
- **Preferences → Camera IP address** (`CameraAddress`, key `manualCameraIP`): tried first, falls
  back to discovery if it doesn't answer. It needs no inbound traffic, so it also bypasses the
  firewall problem below.

### What public projects taught about EOS Wi-Fi, before the first R5 test (2026-11-30)

Researched before ever touching a real R5. Sources: gphoto/gphoto2#356 (R5 over PTP/IP, 2026),
gphoto/libgphoto2#1028 (R5 Mark II), SharpAstro/FC.SDK#17 (R6 Wi-Fi), LuckyNoS7evin/
canon-eos-wifi-keepalive (M50), reyalpchdk/ptpip-canon-helpers (PowerShot — different protocol).

- **Live view needs `output` = "TFT + PC" over Wi-Fi.** An R5 over PTP/IP defaults the EVF output
  to the rear screen alone and refuses every preview with 0xA102 "Camera Not Ready"; "PC" alone
  fails too. `routeViewfinderToComputerIfNeeded` sets it once per connection, Wi-Fi only (not
  169.254), choosing by name via `ViewfinderOutput` (Core, tested). Expect ~1 fps over Wi-Fi:
  `GetViewFinderData` measured ~950 ms a frame on an R5.
- **The pairing key is gphoto2's PTP/IP GUID**, persisted by libgphoto2 in
  `~/Library/Application Support/gphoto/settings` (`ptp2_ip=guid=…`). A paired body answers any
  other GUID with InitFail, so **never delete that file** — it would un-pair every network camera.
- **First pairing usually takes two passes.** The body asks for OK while gphoto2 is mid-handshake;
  gphoto2 tends to time out first, the pairing completes anyway, the camera shows **Err 11** and
  refuses further attempts until its connection screen is opened again. The connect loop keeps
  retrying, so the status line (`wifiPairingGuidance`) tells the photographer exactly that. Shown
  only for a camera not seen before (MAC, else last address), so reconnects don't repeat it.
- An R6 answered only half of M-SEARCHes — the repeated searches and the typed-address fallback
  exist for that.
- The bundled libgphoto2 2.5.34 carries the R5 Mark II and R6 Mark III device entries; R5 Mark II
  capture/download fixes were confirmed in a Mar 2026 thread, and are believed to be in it.

The rehearsal's stand-in R5 now refuses previews until `output` includes PC (23 checks).

### CONFIRMED on a real EOS R5: camera access point mode works (2026-11-30)

First real R5 test. Connected via the camera's **own network** (camera access point mode; camera at
192.168.1.2, Mac at 192.168.1.10), found by its SSDP announcement within a second, paired on the
**first** attempt with no Err 11, and delivered a body-shutter JPEG in 6.2 s with the RAW kept on
the card (`--keep-raw`). The R5's `capturetarget` and `imageformat` spellings parsed as expected.
It was a deliberately short test — **one** shot reached the Mac — so the 6.2 s is a single sample,
not a measured transfer time.

- **Over Wi-Fi the app is for image review only, not tethered capture** (photographer, 2026-12-01).
  Shots are taken on the body and flow to the Mac to be looked at; no cloud upload, and no
  live view / app shutter / settings control is needed on that path. Don't spend effort on Wi-Fi
  live view, Drive-over-Wi-Fi or Wi-Fi capture speed.
- **Camera access point mode is the only Wi-Fi path, by design.** Venue Wi-Fi is out: the
  photographer has no control over its security (Err 64 on "SM Guest", WPA2, 5 GHz ch 149, and
  guest networks typically isolate clients from each other anyway). Don't build or suggest
  router-mode features. Consequence: the Mac's Wi-Fi has no internet while tethered, so internet
  (Drive) has to come from a second interface — Ethernet or a USB-tethered phone — ranked *above*
  Wi-Fi in the service order, the same footgun as the USB-Ethernet note at the top of this file.
- **The session dropped ~40 s after the last shot and the Mac ended up on "SM Guest".** First
  written up as "macOS leaves the camera's network on its own" — probably **wrong**. The camera's
  network (`EOSR5_922F58-784_Canon0A`) is *first* in the Mac's preferred list, so macOS would not
  leave it by choice; and the poll failed (13:32:11) *before* the Mac turned up on SM Guest
  (13:32:19). The likelier story is the camera powering down (R5 Auto power off defaults to 1 min)
  taking its access point with it, and macOS falling back. Unconfirmed — the app now logs
  `autopoweroff` on every Wi-Fi connect, which will settle it.
- Drive uploads fail with "no such host" while on the camera AP; the persisted queue retries later.
- Live view over Wi-Fi (the `output` fix above) not yet exercised on the real body.

### Wi-Fi connections run in review-only mode, automatically (2026-12-01)

`CameraLink` (Core) classifies the port a session opened on: `usb:` → USB, `ptpip:169.254.*` → the
wired cable, any other `ptpip:` → Wi-Fi. Wi-Fi is **review only** (`CameraViewModel.isReviewOnly`):
the settings poll and the connect-time settings read are skipped, live view is stopped and refused,
Space doesn't fire the shutter, HDR refuses, and the toolbar's camera group (Live View, Focus Stack,
HDR, Timelapse) disappears. The inspector shows "Review only" where the settings list was. Nothing
is a preference: the connection decides. Wired and USB are untouched.

**The Mac leaving the camera's network is named, not hidden.** On a Wi-Fi connect the session
records the interface (`route -n get <camera>`) and the network (`networksetup
-getairportnetwork <if>`, which works unprivileged on macOS 12). While waiting after a drop it
checks every third cycle, and `WiFiDeparture.advice` replaces "Waiting for camera" with "The Mac
switched its Wi-Fi to “SM Guest” — choose “<camera network>” in the Wi-Fi menu…". Unknown ⇒ no
claim. The reconnect banner's hint and icon follow the last link, and "Manual Setup…" (a cable
tool) is hidden for Wi-Fi.

**RAW only / JPEG only is a banner** (`ImageQualityProblem`, `imageQualityStream`), not just a
status line — with RAW only and JPEG-only transfer *nothing* arrives, so there is never a next
event to look at. Raised at connect or by an overdue RAW; cleared by a JPEG arriving (RAW only), a
RAW kept on the card (JPEG only), a RAW+JPEG reading, or JPEG-only transfer being switched off.

### Shoot-day hardening without a camera (2026-12-01)

No further R5 test was possible before the shoot, so these were built against evidence from the
one test plus this Mac:

- **The camera's network is remembered across launches** (`cameraWiFiNetwork`/`cameraWiFiInterface`
  defaults) and **scanned for** with `airport -s` while waiting (≈4 s, at most every 30 s; the tool
  exists on macOS 12 and shows SSIDs unprivileged). `WiFiDeparture.advice` then says which case it
  is: camera network in range but the Mac is elsewhere → "choose it in the Wi-Fi menu"; camera
  network gone → "the camera may be asleep or off". Before any Wi-Fi session this launch, only the
  in-range case is reported — a missing R5 network on a wired 1D X day is not news.
- **Automatic rejoin is not possible:** `networksetup -setairportnetwork en1 "<saved SSID>"`
  without a password fails with -3924 after blocking ~36 s (tested against SM Guest). Reading the
  password needs keychain authorisation. So the app tells; the photographer clicks.
- **Auto power off** (`autopoweroff`, present in the bundled ptp2 camlib) is read on every Wi-Fi
  connect and warned about unless it reads 0/"Disable". Its numeric meaning varies by body, so
  nothing else is trusted. The whole config tree is also logged once (`logConfigList`) — the R5's
  paths have never been seen.
- **Connected-time warnings were never visible.** `statusText` is only drawn inside the
  *reconnect* banner, so "no card space", "can't save to card" etc. were logged and never shown.
  They now go to `CameraNoticeBanner` (dismissable; dismissal lasts the launch, since the wired
  1D X re-raises them every reconnect). Image-quality problems keep their own banner and are
  excluded (`warn(_:banner: false)`).
- **Single instance** (`SingleInstance`, a `flock` on Application Support/CanonTether/
  instance.lock, taken in `CanonTetherApp.init`): the log showed two copies running side by side
  for days, each with its own discovery loop. A second launch activates the first and exits.

### `Process.waitUntilExit()` can hang forever — never call it on the session actor (2026-12-01)

Caught by the rehearsal, not by design review: `runOneShot` sat in `waitUntilExit()` spinning a
run loop at 100% CPU for 5+ minutes on an `arp`/`ifconfig` child that had **already exited and been
reaped** (no child process left; Foundation never cleared `isRunning`). Since it runs on the
session actor, discovery and reconnect froze completely with nothing logged — the shape of the
earlier unexplained "reconnect loop ran 19.5 hours" episode, though that one can't be confirmed
after the fact. `runOneShot` now learns exit from `terminationHandler` + a semaphore with a
deadline (timeout + 6 s), and bounds the pipe readers too. A sampled stack (`sample <pid>`) is what
found it: when the app goes quiet, sample it before theorising.

### The firewall can silently stop Wi-Fi discovery (2026-11-30)

Discovery *listens* (camera NOTIFYs, replies to M-SEARCH). macOS's application firewall holds an
unsigned app's incoming traffic until "accept incoming connections?" is answered, and every
rebuild changes the ad-hoc signature. Reproduced by the rehearsal: a freshly built harness heard
nothing for **2½ minutes**, then connected 9 ms after the prompt was answered. `FirewallCheck`
(Core) reads `socketfilterfw --getglobalstate`/`--getappblocked` (no sudo) once per launch, for the
bundled app only, and its advice replaces "Waiting for camera…" rather than being overwritten.
Check from Terminal: `socketfilterfw --getappblocked ".../CanonTether.app"`.

**Status-line trap found by the rehearsal:** the UI shows only the *latest* status, and connecting
ends with "Connected" — which replaced every connect-time warning (no card, wrong image quality)
the instant it appeared. Connect-time warnings now go through `warn`, and `connectedStatus` shows
the last one instead of a bare "Connected".

### Camera rehearsal: `scripts/rehearsal/run.sh` (2026-11-30)

Drives the real `GPhotoSession` (compiled from `Sources/`) against `fake-gphoto2`, a stand-in R5
speaking gphoto2's shell protocol as the 2.5.32 source prints it, with `announce.py` multicasting
the EOS Utility NOTIFY from this Mac and `ptpip-listener.py` accepting on 15740. 18 checks across:
Wi-Fi discovery → `--keep-raw` launch → card target; app and body shutter delivering only the JPEG;
RAW-only warning; mid-session toggle relaunching without `--keep-raw`; JPEG-only warning surviving
"Connected"; typed address. Isolated via three development-only env overrides that are unset in
normal use: `CANONTETHER_GPHOTO2`, `CANONTETHER_STAGING`, `CANONTETHER_LOG`; own defaults domain.
`--no-build` reuses the last binary — **a rebuild re-triggers the firewall prompt and step 1 waits
for it**, which is the failure above, not a regression. It proves the app; it cannot prove the real
R5 matches the stand-in.

### Shots taken while disconnected are fetched on reconnect (2026-12-01)

The app only hears about a frame when the camera reports it as it is taken, so anything shot while
the link is down stayed on the card forever. `CardCatchUp` (Core, `CardCatchUpTests`) keeps a
**high-water mark**: the newest card file seen (Canon numbers sequentially, `DB4A0743`, rolling into
the next `1xxCANON` folder after 9999), plus the card names already received. On every connect, the
first tether tick (`catchUpMissedShots`) lists the card **from the mark on** with the shell's
`ls`, and `get`s each missed file into staging, through the ordinary `importDownloaded`. JPEGs only
when the shell runs `--keep-raw`, so RAWs stay on the card as intended.

- Only when the capture target is the card (`capturesToCard`): RAM captures (`capt0000.jpg`) don't
  exist anywhere afterwards, and never move the mark.
- Never the whole card. The mark expires after 12 h (`markLifetime`), so the next day's first
  connect doesn't pull yesterday's shoot onto the review screen. At most 500 per catch-up.
- The folder of a downloaded JPEG isn't printed by `wait-event-and-download` (actions.c). It's
  learnt from the kept RAW's `FILEADDED name folder` line and carried forward, and when no folder
  is known the store root is listed instead.
- `>=` the mark, not `>`: a drop between a RAW's report and its JPEG's leaves the JPEG at the mark's
  own number. The received set is what stops re-fetching.
- Three failed catch-ups in a row stop it until the camera reports a new shot. A listing that
  timed out every time would otherwise tear down the link on every reconnect.
- The mark persists (`cardCatchUp` default), so a relaunch mid-shoot still catches up.

`ls` output format (shell.c `shell_ls`): names padded to 20 columns, four per line, folders with a
trailing `/`; the echoed command and the prompt are filtered out by `parseListing`.

### Connection pill and disconnect alarm (2026-12-01)

A pill in the viewer's bottom-right corner is shown from the first connection on: green "Camera
connected · Wi-Fi" with "Last photo 3 min ago", or red "Camera disconnected for 1:24", and the
catch-up's progress. Bottom, not top: the top centre holds the Latest/Hold picker, and on a narrow
canvas a top-corner pill collides with it. A Wi-Fi drop lasting 20 s
(`disconnectAlertDelay`) plays a sound and bounces the Dock icon. **Wi-Fi only**, because there the
photographer is away from the Mac shooting on the body. The wired 1D X link resets routinely and
recovers by itself with the photographer at the Mac.

### Test-suite audit (2026-12-01)

No empty test files (the earlier `FocusDepthMapTests` incident); the only assertion-free test is
`testNonFinitePixelsDoNotCrash`, which is deliberate. `swift build --build-tests` **does** work
locally, since only *running* XCTest segfaults, so use it to confirm the suite still compiles before
pushing. CI only runs on push or PR, and its last run was 2026-10-16, so nothing committed after that
has been through it until the branch is pushed.

The rehearsal now has a stand-in card (`ls`/`get`, and a `drop` trigger that takes shots
"offline" and exits), checking that exactly the missed JPEGs are fetched, in order, and that nothing
is fetched twice.

### First real Wi-Fi shoot: the app was causing the drops (2026-12-04)

Dec 3 shoot, R5 on its own access point, 512 JPEGs: **31 drops of ~1 min each**. In 26 of the 27
drops where the camera sent an SSDP byebye, it came **within 0.25 s of the app closing the gphoto2
shell**, after which the R5 restarted its access point and the Mac fell off its Wi-Fi. The trigger
was the tether poll's flat **8 s timeout**. `wait-event-and-download` downloads the new frame inside
the command, and over the camera AP a JPEG took 3.5 s median, 12.6 s p90 and 76 s worst. 12 of the
31 "timeouts" even had the shell prompt in the buffer: the reply landed between the last check and
the deadline. Fixes: the poll timeout is 45 s on Wi-Fi (`tetherPollTimeout`, wired stays 8), and
`sendCommandLocked` re-checks the done-markers on the final snapshot before tearing anything down.
Auto power off was not the cause; it was set to 0 after the first drop and the drops continued.

**Two sessions from one app.** `ContentView` owns the `CameraViewModel` (and so the
`GPhotoSession`) in a `WindowGroup`. A second window, from ⌘N or from clicking the Dock after the
window was closed while the old session kept running, made a second session. That session tried a
PTP/IP connect every 100 s for two hours ("Connection reset by peer") and showed "Reconnecting"
over a working link. `SingleInstance` only stops a second *process*. Fixed by removing File → New
Window and quitting when the last window closes.
