# Takeshot: project memory for AI assistants

Read this before changing anything. Then read `CHANGELOG.md` for what has been done and how it was
verified. `CHANGELOG.md` is local only: it is in `.gitignore` and not published to GitHub, so
never `git add -f` it.

**When you make a change, add a CHANGELOG entry and update this file if any fact below
changes.**

## What this is
A native macOS screen recorder and editor that turns raw recordings into polished videos: automatic
zooms, smooth cursor, camera bubble, backgrounds, captions.
It is written from scratch in Swift: SwiftUI, ScreenCaptureKit, AVFoundation, Core Image and Vision.
All code and assets are original; the only third-party code is Sparkle (MIT), whose license must
ship in the bundle (`Contents/Resources/Sparkle-LICENSE.txt`, copied by the Makefile and `release.sh`). Never copy code, assets, names or default values from any other
product, and don't name other products in the app, code, docs or commit messages. Takeshot's own
wallpaper packs (supplied by Matt) live in `Resources/Wallpapers/<pack>/` (glow-cascade, liquid-states, nebulous-hues,
translucent-layers, mesh-gradients) as 2400 px HEIC files with
240 px thumbnails in `.thumbnails/`; the Makefile and `release.sh` copy the folder into the bundle, and
`Wallpaper.packs` lists them in tab order. The macOS tab reads `/System/Library/Desktop Pictures` at
runtime. Music is chosen by the user.
On macOS 26+/27 most system wallpapers are `.madesktop` pointers whose full image isn't on disk;
only image files of at least 1920 px are offered (`Wallpaper.all`); never fall back to the
`.thumbnails` (~356 px, visibly blurred).

- Goal: a polished recorder that is local only and free.
- Platform: macOS 13+ (developed on macOS 15, Apple Silicon). Swift 5 language mode, SwiftPM.
- Size: ~9k lines across `Sources/Takeshot/`.

## Naming
- The app is **Takeshot** (bundle ID `com.touchdesign.takeshot`). Use only this name in UI,
  identifiers, docs and commit messages.
- Dev environment variables use the `TAKESHOT_` prefix.
- The repository is `~/Desktop/takeshot`. Its git history was restarted at version 0.3.0, so
  `CHANGELOG.md` is the record of everything before that.

## Current state (version 0.4.2)
- **Version:** 0.4.2 (0.4.0 was the first public release), installed at `/Applications/Takeshot.app`. Recordings live in
  `~/Movies/Takeshot`.
- **Works and tested:**
  - recording: displays, windows, areas, camera, mic, system audio, pause/resume
  - the full editor, live preview and export (MP4/MOV/GIF)
  - captions, native macOS UI and timeline multi-select
  - the movable/compact pill, which docks to screen edges and corners (`UI/PillDock.swift`;
    left/right docks are upright, and the recording widget uses the same dock)
  - donation entry points (see "Support / donations")
  - Sparkle self-update (tested against a local feed)
- **Optional:** a Developer ID certificate (see "Open issues").
- **After the bundle-ID change in 0.3.0,** macOS privacy permissions must be re-granted once on
  each Mac.

## Build, install, run
```bash
make app       # swift build -c release + bundle + codesign → dist/Takeshot.app
make install   # app + copy to /Applications + launch
make run       # app + launch from dist/
```
- The bundle is signed with the "Apple Development" identity (see `Makefile`) so that macOS privacy
  grants (Screen Recording, Camera, Mic, Accessibility, Input Monitoring, Speech) survive rebuilds.
  Don't switch to ad-hoc signing.
- **Launch through LaunchServices** (`open …` / `open -n --env KEY=VAL …`), never by running
  `dist/…/MacOS/Takeshot` from a shell for anything involving capture or input events. From
  a shell, macOS attributes permissions to the terminal, and the cursor event tap silently receives
  nothing. Headless render/QA modes can run the binary directly.
- Projects are saved to `~/Movies/Takeshot/<date>/` (configurable in Settings). **Those are
  the user's recordings:** test on copies in a temp folder. Move your own test takes to the Trash
  when you're done.

## Architecture
```
Capture/      RecordingSession orchestrates (+ a 10 s checkpoint: events.json, recording-draft.json):
              ScreenCaptureEngine (SCStream → AVAssetWriter screen.mov [+ system audio];
                                   HEVC at native resolution when a hardware encoder exists)
              WebcamCaptureEngine (one AVCaptureSession for preview + data outputs →
                                   separate writers webcam.mov and mic.m4a)
              InputEventRecorder (CGEventTap: mouse taps; keys in a separate tap) → events.json
              CursorShapeRecorder (NSCursor.currentSystem @30 Hz) → cursors.json + cursors/*.png
Model/        Project (v2 JSON), StyleConfig (all style options, presets), InputEvent, ClipMap,
              ProjectRecovery (rebuilds project.json of a take that never finished saving),
              BrandKit/BrandStore (saved logo + title cards, Application Support/Takeshot/Brands)
Compositing/  MotionTracks (spring-simulated CursorTrack & ViewportTrack, KeystrokeTrack, precomputed)
              FrameGeometry (layout maths shared with UI), RenderAssets (wallpapers, cursors, text)
              FrameRenderer (Core Image: draws one frame), StudioCompositor (AVVideoCompositing)
              DeviceChrome (laptop / display / phone frames drawn around the screen card)
              CompositionBuilder (AVMutableComposition: clips, speed, music, click sounds, audio mix)
Editing/      EditorModel (document + undo/redo + AVPlayer preview + all edit ops),
              AudioTools (waveform, silences, mic enhancement, Speech captions + word timings),
              AutoZoomGenerator, TakeMerger (combine takes into a new project, passthrough),
              AIAssistant (summary / chapters / guide with FoundationModels, on device)
Export/       VideoExporter (reader/writer for MP4/MOV, GIF, APNG), ExportJob, VideoColor (Rec. 709
              tags, hardware-encoder check), GIFEncoder (own palette + dithering + LZW),
              Loudness (BS.1770 measurement + gain), CaptionFiles (SRT/VTT)
Upload/       CloudUpload (Google Drive, Dropbox: OAuth PKCE sign-in, Keychain tokens,
              upload jobs, share link)
UI/           NativeStyle (materials/Liquid Glass, settings opener, TrackColor),
              RecordControlBar (the pill + RecorderViewModel), EditorWindow, TimelineView,
              InspectorViews, ExportSheet, ProjectsWindow (+ SettingsView), RecordingOverlays
              (countdown, recording widget, camera preview, global hotkeys), AreaSelectionOverlay,
              TranscriptView (cut by editing the transcript), AIResultView
App/          TakeshotApp (AppDelegate, status item, scenes), AppSettings + PresetStore,
              DebugHooks (TAKESHOT_RENDER_TEST, TAKESHOT_TEST_MERGE, TAKESHOT_TEST_TRANSCRIBE), TestHarness (TAKESHOT_QA),
              URLCommands (takeshot:// automation links)
```
**Key principle:** preview and export use the *same* pipeline (CompositionBuilder → StudioCompositor
→ FrameRenderer). If the preview looks right, the export will too. Don't add a separate render path.

### Time bases (the source of most bugs)
- **Session time:** seconds since recording start on the host clock (`CACurrentMediaTime`), with
  pauses removed. Used by events and cursor changes.
- **Source time:** screen.mov time. `Project.screenOffset` = session time of screen.mov t=0.
- **Camera/mic files:** `webcamOffset` / `micOffset` = screen time at which that file's t=0 occurs.
  Any of these can be positive (the device started late, e.g. an iPhone takes ~2 s) or slightly
  negative.
- **Output time:** the edited timeline after cuts and speed changes. `ClipMap` converts between
  output and source. Zoom ranges, masks, layouts and captions are stored in **source** time.
- Every capture writer stamps samples on the **host clock**, and pauses are measured on the host
  clock, never from frame gaps.

### Project folder (v2)
`project.json`, `screen.mov`, `webcam.mov`?, `mic.m4a`?, `events.json`, `cursors.json`, `cursors/`,
`mic-enhanced.m4a`? (generated), `thumbnail.jpg` (generated), `recording-draft.json` (only while
recording; deleted after a successful save).
- Screen, camera and mic writers use 5 s movie fragments, so a crash or power loss mid-take
  leaves playable files. On launch `ProjectLibrary.reload` runs `ProjectRecovery` once per folder:
  a folder with a draft and media but no project.json gets one rebuilt.
- v1 projects (zoomKeyframes, mic inside webcam.mov) are migrated in memory on load.
- `Project.micSource` resolves where the mic audio lives, for both v1 and v2.

## Testing (do this after any capture/render/export change)
- **Headless render + export** of one project. Writes `render-test/` frames and an export:
  `TAKESHOT_RENDER_TEST=<folder> [TAKESHOT_RENDER_TEST_EDITS=1] [TAKESHOT_RENDER_TEST_GIF=1] [TAKESHOT_RENDER_TEST_STYLE='{"cursorSize":3}'] dist/Takeshot.app/Contents/MacOS/Takeshot`
- **QA harness.** Logs `QA: PASS/FAIL` lines and exits with code 2 on failures:
  `TAKESHOT_QA=<folder> TAKESHOT_QA_PARTS=options,audio,export,edits [TAKESHOT_QA_CAPTIONS=1] [TAKESHOT_QA_MIC_ONLY=1] …/Takeshot`
  - Options: each style option must change the rendered pixels (≥3 changed pixels at 320×180).
  - Audio: the RMS of the mixed audio moves in the expected direction.
  - Export: a ~25-case matrix (H.264/HEVC, ProRes 422/HQ/LT/4444, PCM, alpha, GIF with and
    without dither, APNG, multi-pass, loudness) checked for size, codec, fps, duration, audio,
    alpha corners and LUFS, plus caption files and cancel.
  - Captions need Speech permission. Run that part via `open` and feed it `say`-generated speech.
- **Real recording self-test.** It moves the mouse, pauses and resumes, then stops:
  `open -n -W --env TAKESHOT_AUTO_RECORD_TEST=1 --env TAKESHOT_TEST_QUIT=1 --env TAKESHOT_TEST_SOURCE=display|window|area --env TAKESHOT_TEST_DISPLAY=0 --env TAKESHOT_TEST_CAMERA_NAME=MacBook --env TAKESHOT_TEST_MIC_NAME=MacBook --env TAKESHOT_TEST_SYSAUDIO=1 --env TAKESHOT_TEST_KEYS=1 dist/Takeshot.app`
  Then inspect the new folder: durations of screen/webcam/mic should agree, offsets should be small,
  and mic peak > 0.
- Transcribe a project's audio headlessly (logs `TRANSCRIBETEST:` lines): `open -n -W --env TAKESHOT_TEST_TRANSCRIBE=<copy> --stderr <log> dist/Takeshot.app`.
  Speech returns one result per utterance; keep them all, the final one holds only the last.
- Combine takes headlessly: `TAKESHOT_TEST_MERGE="<take>|<take>" TAKESHOT_TEST_MERGE_OUT=<new folder> …/Takeshot`.
- Automation links: `open "takeshot://recordings"` (see "Automation" below).
- Other dev hooks: `TAKESHOT_AUTO_OPEN_EDITOR=1` (+ `TAKESHOT_AUTO_OPEN_EDITOR_PATH`), `TAKESHOT_EDITOR_TAB=camera|brand|captions|cursor|frame…`,
  `TAKESHOT_OPEN_WINDOW=projects|settings`, `TAKESHOT_AUTO_EXPORT=1`, `TAKESHOT_TEST_HOVER=<s>` (timeline hover preview),
  `TAKESHOT_TEST_DOCK_GUIDES=left:start` (shows the pill's drag guides with that target),
  `TAKESHOT_TEST_DRAG=fromX,fromY,toX,toY` (posts a real mouse drag; needs Accessibility).
  `TAKESHOT_TEST_PERMISSIONS=1|record` (opens the Permissions window, general or "Before you record"),
  `TAKESHOT_TEST_PERMISSIONS_MISSING=accessibility,inputMonitoring` (makes those read as missing).
  `TAKESHOT_TEST_KEYSTROKES=1` (typed-text overlay self-test: logs `KEYTEST:` lines and quits).
  `TAKESHOT_TEST_CROP=1` (crop handle maths and Ratio presets: `CROPTEST:` PASS/FAIL lines).
  Crop editor (`RectEditorView`): drags must use its named coordinate space (the views move while
  dragged); the crop commits on release (`commitWhileDragging: false`) because a crop change
  rebuilds the composition. "Lock ratio" = `@AppStorage("cropLockRatio")`.
  `TAKESHOT_TEST_SETUP=1` (remembered camera/mic: `SETUPTEST:` lines; needs 2 cameras; never
  turns a camera on; puts the saved `last*` keys back). `TAKESHOT_TEST_PILL=1` (pill fade:
  opens/closes its own windows for ~5 s, brings Takeshot to the front, `PILLTEST:` lines).
- The pill fades out while one of our titled windows is key and Takeshot is active (`AppDelegate`
  "Pill auto-hide"); the last recording setup (source, display/area, camera, mic, system audio) is
  saved at record start and restored on launch (`RecorderViewModel` "Remembered setup").
- Permissions are asked for in `UI/PermissionsWindow.swift` (first launch, before Record once per launch,
  pill gear menu, Settings → General), never mid-recording.
- Render test extras: `TAKESHOT_RENDER_TEST_SHORT=<px>` (canvas short side),
  `TAKESHOT_RENDER_TEST_PREVIEW=1` (preview scaling mode), `TAKESHOT_RENDER_TEST_NO_EXPORT=1`.
- Editor preview size comes from `AppSettings.previewQuality` (default 1440p, menu in the playback
  bar); export always renders full quality.
- The pill is dragged by the app itself, not AppKit (`installBarDragTracking`); don't turn
  `isMovableByWindowBackground` back on, or snapping becomes late or gets undone.
- Screenshot only our own windows: get the window ID via CGWindowList, then `screencapture -l <id>`.

### Hardware on the development Mac
- Displays: LG Ultra HD 5K (main, 2560×1440 pt) and built-in Retina (1728×1117 pt).
- Cameras: MacBook Pro Camera, iPhone (Continuity).
- Mics: Bose QC35 II (default; **records silence**), MacBook Pro Microphone, iPhone.

## UI conventions (macOS native, Apple HIG)
- Use native controls, system colours (`Color(nsColor: .systemRed)`, `.primary`, `.secondary`,
  `.accentColor`), text styles (`.callout`, `.headline`) and SF Symbols. Don't hard-code
  RGB/white/black colours or point font sizes.
- Floating surfaces (pill, recording widget, countdown) use `.floatingSurface(shape)` from
  `UI/NativeStyle.swift`: Liquid Glass on macOS 26+, an `NSVisualEffectView` material before.
- Inspector panels are grouped `Form` sections (`Group2` wraps `Section`). Window actions go in
  `.toolbar`. Settings are the SwiftUI `Settings` scene; open it with `openAppSettings()`.
- Timeline colours come from `TrackColor`. The app icon artwork (since 0.4.0) is kept full
  size at `Resources/icon-source/AppIcon-artwork.png`. It is scaled onto Apple's grid (824 px body on
  a 1024 canvas, soft drop shadow) and built into `Resources/AppIcon.icns`, which the Makefile
  copies into the bundle. Rebuild the .icns from the artwork if it changes; see the CHANGELOG under 0.4.0.

## Gotchas learned the hard way
- `AVAssetTrack` does **not** retain its `AVAsset`. Keep assets alive until composition inserts are
  done, or the inserts fail with -12780 (see `CompositionBuilder`).
- `AVCaptureMovieFileOutput` failed with -11805 on this machine. Use data outputs and our own writers.
- Never feed an AVAssetWriter input a non-increasing PTS. The writer fails with -16364 and the whole
  file is lost. All writers guard against this.
- Scaling a composition time range that runs past a track's end corrupts that track. Pad tracks with
  empty ranges, as `CompositionBuilder` does.
- Read export audio with its own `AVAssetReader`, separate from the custom-compositor video output.
- ScreenCaptureKit sends no frames while the screen is static. Don't infer time from frame gaps.
- Slider values are editable `ValueField`s. A focused text field swallows Space and the arrow keys
  (`EditorKeyMonitor` skips `NSText` first responders), so the editor clears focus on open and
  fields release it on Return.
- Zooms: with `style.zoomWholeScene` (default on) the renderer zooms the whole scene by enlarging
  the layout (`FrameGeometry(zooming:)`) and the background, never by upscaling the finished frame.
  Camera, shortcuts and captions stay fixed overlays.
- Display/area recordings exclude the whole Takeshot app from capture. A window-list filter is a
  snapshot and misses windows opened later (the recording control was recorded that way); after
  showing new UI during a recording, call `RecordingSession.refreshExclusions()`.
- Video backgrounds are a muted, looped composition track (`backgroundTrackID`) rendered per
  frame; other backgrounds are cached stills. The user's background library is `BackgroundLibrary`.
- Never republish `project`/`renderState` during a control's mouse tracking (it makes the grouped
  form flicker on macOS 27). Sliders use live edits (`setLiveEditing`); copy that pattern for other
  drag controls. Dev hooks: `TAKESHOT_TEST_SLIDER_DRAG=x,y,dx`, `TAKESHOT_TEST_BLUR_CYCLE=1` (both need
  `TAKESHOT_TEST_COLOR_CYCLE=1`).
- The inspector is a fixed 400 pt and its grouped `Form` widens all rows if any control asks for more
  width than it has (and stays wide). Keep wide controls compressible (`frame(minWidth: 0)`), segmented
  pickers with many labels as a drawn `TabStrip` (system segmented controls resize themselves on
  macOS 27), and images sized by a shape, not their pixels.
- Don't put `LazyVGrid`/`LazyVStack` inside the inspector's grouped `Form`: their lazy height
  makes the panel jump on every change. Use `SwatchGrid` (fixed rows).
- Timeline hover previews a frame without moving the playhead (`EditorModel.hoverTime`); anything that
  re-seeks the paused player must use `hoverTime ?? playhead`, and play must seek back to the playhead.
- Timeline drags never edit the project per mouse move: show a live preview (`liveRanges`/`liveTrim`)
  and commit once on release (`finishDrag`). Measure drags in the "timeline" coordinate space.
- Rounded corners are always continuous (Apple style): `style: .continuous` in SwiftUI, and
  `ContinuousCorners.path` / `.mask(rect:radius:)` for Core Graphics and rendered frames. Never use
  `CIRoundedRectangleGenerator` or `CGPath(roundedRect:)`; circles stay circles.
- On macOS 26+ toolbars wrap items in glass and hide text-only menu titles: use
  `.sharedBackgroundVisibility(.hidden)` for custom-shaped items and icon + title labels for menus.
- SwiftUI `keyboardShortcut` with no modifiers steals keys from text fields. The editor uses
  `EditorKeyMonitor` for Space, Delete and the arrow keys.
- `@StateObject` init can run several times per window, so editor models are cached per folder
  (`ProjectLoader`).
- Motion blur uses a half-frame shutter. Earlier, stronger values smeared whole zoom transitions.
- Scenes have `.handlesExternalEvents(matching: [])`: without it SwiftUI opens a second control bar
  for every incoming `takeshot://` link. Links are handled in `AppDelegate.application(_:open:)`.
- Multi-pass export is off by default: on screen content a single pass undershoots the bitrate
  and multi-pass meets it, so files get ~2–4× larger (QA logs both sizes).
- Loudness normalisation caps gain at 20× (+26 dB) and keeps peaks under -1 dBFS, so a very quiet
  mic may stay below the target.
- `FoundationModels` is weak-linked (Package.swift) so the app still launches before macOS 26.

## Recording, export and sharing features (0.4.1)
- **Capture:** HEVC at native resolution (up to 6144 px) when `VideoColor.hasHardwareEncoder`,
  else H.264 (3840/2560 px). Bitrate caps 240 Mbps HEVC / 160 Mbps H.264. sRGB capture and Rec. 709
  tags on every writer.
- **Export:** fast-start MP4, Rec. 709 tags, ProRes 422/HQ/LT/4444, PCM audio (MOV), transparent
  background (ProRes 4444 or HEVC with alpha), GIF with our own encoder (dither on/off), APNG,
  loudness normalisation (-14/-16/-23 LUFS), SRT/VTT caption files next to the video, copy the
  exported file to the clipboard (`AppSettings.copyExportToClipboard`).
- **Captions:** generated (Speech, with word timings) or your own (`addCaption`, typed text, timed
  by dragging on the timeline, or imported with `importCaptions` from SRT/VTT).
- **Editing:** cut by editing the transcript and remove filler words (word timings come from
  Speech; older captions without words have to be generated again), cursor size per range
  (`Project.cursorSizes`), dot and highlight cursor styles with a colour, device frames, Brand tab
  (logo, intro/outro title cards that fade over the first/last seconds, saved brand kits), combine
  takes (Recordings window: Combine button / context menu).
- **AI (Captions tab):** summary, chapters and step-by-step guide from the transcript with Apple
  Intelligence; chunked at 5000 characters. Shows why it is unavailable otherwise.
- **Automation:** `takeshot://record[?source=display|window|area]`, `stop`, `toggle`, `pause`,
  `resume`, `cancel`, `recordings`, `open-folder`, `open-last`. Shortcuts App Intents are not built:
  SwiftPM doesn't run the App Intents metadata processor.
- **Cloud upload (export sheet → Upload button renders to a temp file and uploads; after a normal export → "Upload and copy link"; Settings → Accounts):** Google Drive, Dropbox (YouTube was removed: ~6 uploads/day per app and private-only before Google's audit).
  Needs `GoogleOAuthClientID` (an iOS-type Google OAuth client; redirect is the reversed client ID +
  `:/oauth2redirect`) and `DropboxAppKey` (redirect `db-<key>://oauth`) in Info.plist; the Google one is set
  (Matt's project `takeshot-514916`, Drive API, `drive.file` only; published to production, no Google review needed) and so is Dropbox (app "TakeshotApp", App folder, so files go to `Apps/TakeshotApp/`; development mode, production approval needed after 50 users). Never commit secrets; Vimeo isn't
  built because its API needs a client secret.

## Releases and automatic updates (Sparkle)
- `App/Updater.swift` wraps Sparkle. It only starts when Info.plist has both `SUFeedURL` and
  `SUPublicEDKey`.
- **Hosting: GitHub Releases of the public repo `https://github.com/jakobsze/TakeShot`.**
  `SUFeedURL` = `https://github.com/jakobsze/TakeShot/releases/latest/download/appcast.xml`. Every
  release must upload **both** the zip and `appcast.xml` to a GitHub release marked "Latest". The
  feed and the zip URL point at `latest/download/`, so the newest release must contain both files.
- The private update-signing key is in the maintainer's login Keychain ("Private key for signing Sparkle
  updates"). Never export it into the repo. Back it up with
  `.build/artifacts/sparkle/Sparkle/bin/generate_keys -x <file>`; losing it means existing
  installs can't be updated.
- Publishing (GitHub CLI is installed and logged in as jakobsze):
  `gh release create v<ver> release/Takeshot-<ver>.zip release/appcast.xml --repo jakobsze/TakeShot --title "Takeshot <ver>" --latest`.
  Commit the bumped `Resources/Info.plist`, then tag and push first.
- Release: copy `release.config.example` to `release.config`, fill in `FEED_URL` and
  `DOWNLOAD_URL_PREFIX`, run `./scripts/release.sh 0.3.1`, and upload `release/appcast.xml` plus
  the zip. `generate_appcast` is on the signing key's Access Control list in Keychain Access, so
  it signs without a prompt (shells run by an AI assistant cannot show Keychain prompts; if the
  binary path changes, add it there again). `release.sh` exits 0 even when the appcast step
  fails, so check that `release/appcast.xml` lists the new version before publishing.
- Other Macs will only open the app once it is signed with a Developer ID certificate and
  notarized. The script does both automatically when the certificate and `NOTARY_PROFILE` exist.
- Local test of the whole flow: serve `release/` with `python3 -m http.server 8765`, give an older
  copy `SUFeedURL=http://127.0.0.1:8765/appcast.xml` plus `NSAllowsLocalNetworking`, re-sign it,
  and launch it with `TAKESHOT_CHECK_UPDATES=1`.
- Builds: the Intel half uses `--scratch-path .build-intel`; sharing `.build` between
  architectures corrupts SwiftPM's build database.
- **On every release, update the public changelog page `docs/changelog.html`:**
  - Move the "In progress" card into a new "Released" article marked "Latest", and remove "Latest"
    from the previous one.
  - Bump the version in the footers of `docs/index.html`, `changelog.html` and `feedback.html`,
    and the version list in the feedback form.
  - The page has short, user-facing notes written from `CHANGELOG.md`, which stays local only.
    Keep internal details out, and use versions, not dates.

## Website (`docs/`, live at https://takeshot.co; SEO: canonical/OG/JSON-LD in each page head,
  `sitemap.xml` (bump `lastmod` when a page changes), `llms.txt` + `llms-full.txt` for AI
  assistants (keep them in step with the page and version); `docs/` is not committed: it holds the paid OT Sono font files)
- `index.html` is the landing page (v7: v6's sections in an OT Sono / dark-and-light bands /
  orange-accent style). OT Sono is a paid font Matt holds a licence for; its files are in
  `docs/assets/fonts/` (Regular, Medium, Semibold `.woff2`). The secondary pages still use Inter. `v1.html` to `v6.html` are earlier designs kept for comparison. A "dashboard"-style redesign (website `v8.html` and an app mockup `design/app-v2.html`) was tried on 2026-12-04 and removed at Matt's request; the live design stays v7. The hero laptop is a photo (`assets/macbook.png`, 2574 × 1568). The live
  screen `.display` sits on the photo's screen area, measured from Matt's white-screen copy of the
  same image: left 5.905%, top 0.957%, width 88.228%, height 93.75%, corners 2.026% / 3.129%
  (46 px). `changelog.html` holds release notes and plans. `feedback.html` is the feedback form. `assets/site.css` is the shared style for the secondary pages; the landing page keeps its
  own inline copy of the same tokens.
- Camera demo clip: `.cam-video` in `index.html` plays `assets/camera.mp4` (silent H.264; every
  layout crops with `object-fit: cover`). "Remove background" swaps to the cut-out copy:
  `data-src-cutout` (`camera-cutout.webm`, VP9 alpha) or, on Apple WebKit, `data-src-cutout-hevc`
  (`camera-cutout.mov`, HEVC alpha). `scripts/landing-video/` remakes all three (see its README).
  Empty `data-src` = the drawn person shows and nothing is requested.
  The v7 build script is gone; edit `index.html` directly.
- Feedback can't be uploaded from the static site. The form builds a report, then opens a
  pre-filled GitHub issue on `jakobsze/TakeShot` or a `mailto:` to Matt's Gmail. The person
  attaches screenshots or videos there. The page checks files against GitHub's 10 MB limit.
- Figma: the landing pages are on the "Landing page (v6)" page (node 12:855) of the app's Figma file
  (`L4T15owPmyb8BQa4MRUyew`): frame "Landing page — v6 (1440)" and, 200 px to its right, frame
  "Landing page — v7 (1440)" (node 39:847). OT Sono is not available in Figma, so the v7 frame
  uses Inter with letter spacing fitted so each line keeps the site's width. It is made of editable shapes and text,
  with the MacBook, the card visuals and the demo stages as images. `scripts/landing-to-figma/` rebuilds it
  (see its README); re-run it when the page changes.
- `privacy.html` is the privacy policy (linked from every footer and from Settings → Accounts).
  Keep it true when the app's network use changes (new upload service, telemetry, scopes), and
  bump its "Last updated" date. Google's OAuth consent screen points at it.
- Analytics: `assets/analytics.js` (loaded in every page's `<head>`) shows the cookie banner and
  loads Google Analytics 4 only after Accept. `GA_ID` = `G-NH7B9JHBWK` (property "Takeshot
  website" in Matt's "www.touchdesign.pl" GA account; retention 14 months, Google signals off,
  as the privacy policy states). Emptying `GA_ID` turns everything off and hides "Cookie settings". New pages need the script tag and the footer
  links.
- Domain: **takeshot.co**, bought by Matt at Namecheap (account mattjak) on 1 Dec 2026 for $3.48
  with the Black Friday code; Domain Privacy on, auto-renew on (about $38.48/yr at Namecheap).
  Plan: transfer it to Cloudflare Registrar (about $30/yr at cost) once the 60-day transfer lock
  ends, from about 30 Jan 2027. Nameservers: ns1–3.cyberfolks.pl (DNS zone lives in cyberfolks
  DirectAdmin). Hosted on Matt's cyberfolks shared hosting "cyber_UP! v2.0" (account `touchdes`,
  server s149.cyber-folks.pl, IP 195.78.67.17, DirectAdmin, with his other sites). Web root:
  `domains/takeshot.co/public_html` = the live pages + `assets/` (no v1–v6), uploaded as a zip in
  the DirectAdmin file manager and unpacked there. To update: zip `index.html changelog.html
  feedback.html privacy.html google89a46b081ca8303a.html robots.txt sitemap.xml llms.txt
  llms-full.txt assets` from `docs/`, upload, "Rozpakuj". HTTPS: free Let's Encrypt
  via DirectAdmin "auto_Keeper" (Certyfikaty SSL; untick mail.takeshot.co), then tick "Wymuś
  przekierowanie strony na https". The app's privacy link (`ProjectsWindow.swift`), the GA4 web
  stream ("Takeshot website") and privacy.html's Hosting section all point at takeshot.co /
  cyber_Folks. Delete the upload zip from the web root after unpacking. Never delete
  `google89a46b081ca8303a.html`: it keeps https://takeshot.co/ verified in Google Search Console
  (needed for the Google sign-in app's authorised domain). No GitHub Pages: the old
  `.github/workflows/pages.yml` was removed.
- Preview: the `takeshot-landing` config in `~/Desktop/.claude/launch.json` serves a copy of
  `docs/` from a session scratchpad, because the preview server can't read `~/Desktop`. Copy
  `docs/` there again before previewing. A second config, `takeshot-docs` (port 8091), serves
  another scratchpad copy of `docs/`.

## Support / donations
- `App/Support.swift`, built from the project's Figma designs:
  - **Recordings banner** (`SupportBanner`, Figma node 14:30): one banner pinned below the toolbar
    of the Recordings window, outside the scroll view so it stays visible while scrolling. The ✕
    hides it for 7 days.
  - **Export card** (`ExportSupportCard`, node 14:102): shown in the export sheet while the video
    renders.
  - Both use an orange (#FF4800) button and the images in `Resources/Donation/`, which the
    Makefile and `release.sh` copy into the bundle. The system font stands in for the design's
    Inter.
  - The yellow `CoffeeToolbarButton` (native prominent button, same shape as Export) is at the far
    right of the editor toolbar. Menus have a plain
    "Buy Me a Coffee…" item.
  - The URL is Info.plist `DonateURL` = `https://buymeacoffee.com/touchdesign`.

## Open issues / ideas (not done)
- **Roadmap:** `TODO.md` (local only, in `.gitignore`) lists planned fixes, features and
  strategic work in priority order. Move an item to the CHANGELOG when it ships.
- **Cloud upload** works with Google Drive and Dropbox (keys set; the Google app is published, Dropbox is still in
  development mode until 50 users, see "Recording, export and sharing features"). Vimeo is not built.
- Distribution: releases are on GitHub (see "Releases and automatic updates"). Without a
  Developer ID certificate + notarization, other Macs need "Open Anyway" once (README explains).
  Releases are currently signed with an Apple Development certificate.
- Window-resize presets before recording are not built.
- Swift 6 strict-concurrency warnings remain (the package builds in Swift 5 mode). They are harmless
  for now.
