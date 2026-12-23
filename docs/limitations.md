# Limitations

Measurements of the first macOS engine are in
[measured behavior and limits](opencu-independent-2026-10-12.md); later ones are in
the evidence files linked below.

## Install and permissions

- Apple silicon only. The npm package is signed with OpenCU's own release
  certificate and is not notarized. npm does not quarantine what it installs, so
  Gatekeeper lets it run; a package downloaded in a browser is blocked. Source
  builds are signed with a per-Mac identity instead, so switching between the npm
  package and a source build means granting permissions again.
- On macOS 15 and later, the system periodically asks whether OpenCU may keep
  capturing the screen ("…is requesting to bypass the system private window
  picker…"). Choose **Allow**. **Open System Settings** does not count as an
  answer, and the prompt comes back. macOS keeps the answer per engine location,
  so the first screenshot after building in a new directory asks again; after
  that, about every 30 days. This confirmation can take the foreground; OpenCU
  refuses or interrupts the current input with `AGENT_DISPLAY_PERSON_ACTIVE` when
  it does. A foreground SecurityAgent or UserNotificationCenter prompt does not
  destroy an already running agent desktop or return its windows. Dismiss the
  prompt, then explicitly observe before continuing; input is never replayed.
  Agent desktop preview uses the same existing Screen
  Recording permission and verified worker responsibility; it does not suppress
  or replace this macOS reminder with a sharing picker.
- A caller sandbox that denies networking also blocks the local socket, so
  OpenCU cannot run from such a sandbox. Conversely, the worker runs outside any
  caller sandbox: a sandbox does not confine what OpenCU does.
- OpenCU cannot operate a locked Mac.

## Background operation

- **Windows agent desktop (0.4.0, ordinary window since 0.5.0).** Windows 11 VM
  acceptance established separate foreground/input, no-password sign-in/refusal,
  Escape, Stop and EOF cleanup. Setup, nonactivating open, watch-only hover,
  pointer isolation, Escape and the locked-screen refusal were accepted on the VM
  ([evidence](../evidence/opencu-windows-agent-desktop-2026-10-21-v0.4.0.json)); in
  0.5.0, close-to-minimize with the child still working, Stop, keep on top,
  maximize and clean view were accepted with real clicks
  ([evidence](../evidence/opencu-windows-regression-2026-10-22-v0.5.0.json)).
  Administrator approval is needed once, possibly followed by one sign-out/in;
  smart-card-only sign-in is unsupported and unmeasured. While the parent screen
  is locked, the child stays alive for reads, screenshots and supported indexed
  control patterns. Locked button click/value setting and refused typing were
  accepted on a Windows 11 VM (the button used Invoke, the text box
  Value.SetValue). Other input returns `SCREEN_LOCKED`. A read-triggered launch
  while locked opens the app without activating it. Nobody at the machine
  can see the child while the lock screen is shown.
  Status reports `parentLocked`. After unlocking, press the host's Stop button or
  click the view and press Escape to stop; the caller can also end the MCP connection.
  Console/remote disconnect and logoff still end the child. One child session per
  machine; apps still share your account, profiles and files. Single-instance apps
  can refuse another instance. Covered/partly off-screen views, GPU/video apps
  and unsupported Windows editions remain unmeasured. This is UI
  isolation, not a security sandbox.
- **macOS agent desktop.** A watch-only virtual monitor in the same macOS session,
  not a Windows-style separate session. OpenCU asks for each move by default. The person can
  opt into future moves of ordinary background windows across agents, apps and
  sessions in the preview or `opencu setup`. Foreground windows, dialogs and
  ambiguous cases retain their checks. Turning it off applies to the next move,
  including in running desktops. Separate macOS permission prompts still apply.
  Background-capable windows work as usual; custom-drawn (opaque) windows admitted
  into `agent_desktop` gain guarded background input with `BackgroundFocus`,
  key-window priming and the `OPAQUE_FOCUS_STOLE` circuit breaker (see below), while
  opaque windows outside `agent_desktop` retain `BACKGROUND_INPUT_UNSUPPORTED`.
  App launch may appear on your display
  first. Creating the display can push an on-stage window into the Stage Manager
  strip. External monitors are untested; unsupported layouts are refused. The
  owner passed all seven product checks on 2026-10-21 on macOS 26.6 with one
  built-in display and Stage Manager on, before and after the 0.4.1 rebase and
  localization ([evidence](../evidence/opencu-macos-agent-desktop-2026-10-21.json)).
  The final 0.5.0 build passed the eight checks of the ordinary-window version on
  2026-10-22, driven through Accessibility on OpenCU's own controls
  ([evidence](../evidence/opencu-macos-agent-desktop-2026-10-22.json)).
  Full 8-check `node scripts/verify-agent-desktop-mac.mjs --owner-present`
  acceptance remains owner-attended (it requires Stage Manager, physical pointer
  activity and manual 60-second consent card clicks). This does not establish
  other display layouts.
- **Stage Manager.** A window in the Stage Manager strip cannot become the key
  window: many commands are disabled, Chromium stops rendering its pages, and a
  screenshot may show only the thumbnail. Reading and indexed actions still work.
  The macOS agent desktop can move a window with your consent to keep it rendered
  for background work. Outside that mode, use `activate_app` or turn Stage Manager off. For apps that accept background
  input, putting the app full screen in its own Space also worked (Keynote); it
  does not help custom-drawn apps.
- A Chromium window that is fully covered by other windows also stops rendering
  its pages.
- **Custom-drawn (opaque) apps** expose only title-bar controls in Accessibility.
  - **Outside `agent_desktop`:** OpenCU fails closed and refuses background pointer
    and keyboard input (`BACKGROUND_INPUT_UNSUPPORTED`). Apps such as Blender that
    read the real pointer still need the foreground while nobody touches the mouse.
  - **Inside an admitted `agent_desktop` window:** background coordinate pointer,
    scroll, keyboard and paste input are enabled with enforced `BackgroundFocus`,
    one-time off-bounds key-window priming (`primeOpaqueKeyWindow`, bypassing
    `acceptsFirstMouse:` in Qt/custom views), and an active `OPAQUE_FOCUS_STOLE`
    circuit breaker.
  - **Honest limits of guarded opaque opt-in:**
    1. Qt modal dialogs and pop-out windows are handled via reactive focus-steal
       detection, foreground restoration and a permanent per-session
       `OPAQUE_FOCUS_STOLE` latch rather than kernel-level focus prevention.
    2. The one-time off-bounds key-window prime can dismiss an already-open
       transient popup or dropdown.
    3. Live Chinese Pinyin IME composition in background Qt windows remains
       unverified; use `paste` for CJK text.
    4. Because custom-drawn controls are invisible to Accessibility, rely on fresh
       screenshots (`1x` JPEG or `lossless: true` / `region` crop) to verify input.
- **System Open/Save panels** run in a separate process. While the app is in the
  background, keyboard and coordinate input to them is refused
  (`BACKGROUND_REMOTE_FOCUS`); `set_value` and exposed press actions still work.
- Apps can move windows, change focus or handle synthesized input differently.
  A successful action means the input was sent, not that the task succeeded.

## App coverage

- Accepted: the 22-check AppKit background GUI fixture suite (covering 1× JPEG,
  2× lossless PNG, 0 px ROI crop clicks, native `run_actions` semantic targets /
  `MACRO_DRIFT`, `wait_for_change`, menus, file panels and windowless transitions)
  on both Pure-Swift and Node fallback, a disposable custom-drawn opaque fixture
  (admitted key-window prime, CJK paste + clipboard restore, and hostile
  `OPAQUE_FOCUS_STOLE` latch), and typing in TextEdit. Observed in
  real use: a five-slide Keynote deck built from Keynote's own Space, a web task
  in a disposable Chrome profile (with occluded-window throttling disabled to
  emulate a visible window), reading VS Code, and a Blender model built in the
  foreground through its Python console.
- Not yet accepted: Safari and other WebKit apps, Qt and Java apps.
- No public benchmark yet. Treat reliability on your own tasks as unmeasured.

## Known defects

- An app with several windows and no focused or main window, such as Blender with
  a render window open, fails with `AMBIGUOUS_WINDOW`, and the tools cannot yet
  choose a window.
- A non-Latin input source, such as a Chinese pinyin input method, can swallow
  letter shortcuts. OpenCU does not detect this; switch to a Latin layout.
- Some apps report an Accessibility action as failed after performing it. OpenCU
  reports the outcome as unknown and requires a new read rather than retrying.
  Some text areas refuse selection through Accessibility
  (`TEXT_SELECTION_UNSUPPORTED`); click at the text position instead.
- A state read occasionally fails once with no accessible window and succeeds on
  the next try.
- A background-launched macOS app can have normal-layer WindowServer windows but
  no `AXWindows` yet. The no-window state and `NO_ACCESSIBLE_WINDOW` error explain
  this and suggest a harmless shortcut such as `super+n` or one activation;
  neither happens automatically.
- macOS `scope` reads a retained subtree; if its root disappears or leaves the
  observed window/menu bar, it falls back to the whole window with a notice.
  Anonymous web containers with children and only `AXPress` or passive actions
  fold only when a probe finds another non-static-text element that remains
  listed. Text-only pressable cards keep their handle; wrappers above them can
  fold. The probe checks at most 200 descendants per candidate and keeps the
  wrapper on incomplete reads or budget exhaustion. Extra wrappers may remain,
  and a retained link, button or article may still have a different action from
  its wrapper. Native UI does not run the probe; its filtering is unchanged.

## Safety and privacy

- There is no per-app allowlist or task approval system. The calling agent is
  responsible for its requests. macOS agent desktop adds local consent before
  moving each window by default, and before using an already-present window of another
  process. That card is a person-facing check, not a barrier against other local
  automation running as the same user (including Accessibility automation).
- OpenCU's signature identifies it to macOS; it does not restrict callers. Any
  local process that can run `bin/opencu` uses OpenCU's permissions.
- macOS agent desktop also stops through its preview's Stop button or a macOS
  preview Stop Sharing control; closing the preview does not stop it. See
  [Stopping it](macos.md#stopping-it).
- `paste` temporarily replaces the clipboard and restores it afterwards, unless
  another app changed it meanwhile.
- Decorative macOS presence overlays (agent cursor, swarm animations and the
  title-bar text badge) were removed to cut overhead and avoid echoing typed or
  pasted text in screen recordings; the menu-bar **Stop** button and
  `STOPPED_BY_PERSON` latch remain intact. Only the local virtual-display preview
  marks delivered actions. Its pointer interpolates between known locations, with
  no target or input text. A posted event does not prove the app acted on it.
  After an operation the border fades for up to 1.8 seconds. Only a host
  that reports reasoning block boundaries (currently the Pi adapter) can
  show **Thinking**. A missing end expires after 90 seconds, so longer blocks
  can outlast the indicator. Silent gaps say nothing about task completion.
- While connected, OpenCU turns on `AXEnhancedUserInterface` in Chrome-family
  browsers so their pages are readable. This slows window moves by window
  managers; OpenCU turns it off again on disconnect.

## Linux

- X11 only; Wayland sessions, including XWayland, are refused. Input uses the
  foreground: there is no background operation and no agent desktop on Linux.
- A person's input is fully attributed only when it arrives through a device other
  than XTEST. Xvnc (TigerVNC, KasmVNC) and hardware input qualify. Remote and
  shared-input tools that inject through XTEST (x11vnc, Barrier, on-screen
  keyboards) count as activity between OpenCU's calls, but not during one, and
  their Escape does not stop OpenCU.
- Input is refused while the screen is locked: logind, an
  `org.freedesktop.ScreenSaver` service, or a full-screen locker window on top
  (i3lock, xscreensaver, xfce4-screensaver) reveal it. A locker that reports in
  none of these ways is not detected. Disable screen savers on agent-owned
  desktops: an active one blocks input.
- Only desktop entries are launched; a program without one must be started
  another way.
- Flatpak apps report their sandbox PID, so two of them can be taken for one app.
  Typing assumes the first keyboard group without an active input method; use
  `paste` otherwise.
- Apps without an AT-SPI tree, and Chromium or Electron apps started without
  `--force-renderer-accessibility` (OpenCU adds it when it launches them), work only
  through screenshots and coordinates. Chromium in an unprivileged container also
  needs `--no-sandbox`.
- While connected, OpenCU announces assistive technology to the session
  (`org.a11y.Status.IsEnabled`) and turns it off again afterwards, unless a screen
  reader or another OpenCU connection still uses it.
- After `paste`, the restored clipboard lives in the engine process and is lost
  when the connection ends unless a clipboard manager keeps it.
- `scope` is not supported yet.

## Android (milestones 1 and 2)

- Android 14/API 34 main-display and virtual-display modes are implemented. The
  fixture checks passed three consecutive rounds in each mode on the OPPO PGBM10;
  task reuse, permission activities and display lock transitions remain OEM risks.
- The phone-only `app_process ... Main mcp --elements` switch is off by default.
  When enabled, state and input results carry structured element metadata in
  `_meta["opencu/elements"]` plus screen geometry in `_meta["opencu/screen"]`;
  the text response remains unchanged. The metadata path has offline coverage;
  its behavior on other OEM accessibility trees remains unmeasured.
- Requires Android shell uid 2000 and API 34+. Unicode indexed editing, clicks,
  list scrolling, back, batch guards and idle EOF are covered by the fixture
  suite. Settings on the acceptance ColorOS build requires a real touch to enter
  search mode; the engine uses touch-first clicks. `type_text` and `paste` set the
  focused editor's text through accessibility and never use the clipboard or the
  keyboard, so a field that acts only on typed keys may not react. Editors that
  ignore accessibility set-text do not receive type_text. Coordinate
  gestures and custom accessibility
  actions have not been verified on the owner's apps. Timings are in the evidence;
  no general app performance claim follows from these samples.
- The connection uses hidden UiAutomation construction/connection and system
  context/task-display APIs. These are checked at startup, reported by doctor,
  and can break on an OEM build or future Android version.
- Physical monitoring needs readable `/dev/input/event*` through `getevent`;
  failure refuses input. Android-injected events bypass evdev; kernel virtual
  input devices are conservatively treated as physical. Real interruption and
  the three-volume-down stop gesture await owner testing.
- Screen-off or locked input is refused without wake/unlock. A new connection may
  change foreground once the power service's last user activity, read after the
  input monitor is live, is ten seconds old; a contact already held at that moment
  is known only through that time.
- Android has no standard action for a wheel picker's (time/date picker's) value,
  so `set_value` steps it by scrolling and reads the result back. `set_value` also
  sets editable fields and range elements such as sliders. The scroll
  fallbacks (an enclosing element's action, a touch swipe), wheel paging and the
  stable final-state wait were added for ColorOS Clock and Calculator behaviour
  and have host checks only so far.
- A batch holds its next step for up to 450 ms after input that changed nothing, so a
  delayed popup stops it. A popup later than that, or one that follows an immediate
  change on screen, can still receive the next input; use `until` or separate calls.
  A full-screen dialog, as ColorOS draws them, stops the next indexed step with
  `stale_element` rather than `popup`, and does not stop a key press.
- Unicode uses accessible editable fields; custom editors and opaque content
  may not expose enough information. There is no OCR or keyboard replacement.
  No scope/select_text, arbitrary keycodes, power/volume tool keys or rich paste.
- Screenshots cover the full active display, including overlays, and use scaled
  JPEG coordinates. Agent-display screenshots come from that display's own
  frames, because Android 14's UiAutomation screenshot always shows display 0;
  this path is not yet verified on a device. `--attach-display ID` can use a host-created
  virtual display when it is non-main, trusted and own-focus; a failed check returns
  `AGENT_DESKTOP_UNAVAILABLE` and never falls back to display 0. Attached-display screenshots
  use a temporary mirror display. The agent display requires a trusted, own-focus display that
  cannot take the top focus and a local IME policy, all read back; a phone that
  cannot provide them gets `AGENT_DESKTOP_UNAVAILABLE`. External displays and
  other OEM builds are untested. Secure windows are not bypassed. Window polling can miss
  transient overlays entirely between reads. A permission request or picker that
  runs in the app's task counts as that app; OEM dialogs in a task of their own
  may be reported as `app_switched` rather than `system_dialog`.

- The optional companion app (status island, live preview, Stop) was checked on
  the PGBM10 only. Its overlay permission must be turned on in Settings where an OEM
  (ColorOS) refuses `appops` from shell. Main-display screenshots include the
  island. The preview uses a hidden Android 14 mirror-display call. An OEM may
  freeze or end the app's process; the engine attaches again on its next call.
  Views that refuse obscured touches ignore taps right under the island.

See [Android behavior and validation](android.md). Fixture acceptance
does not establish reliable general app coverage.

## Virtual display compatibility

The macOS virtual display is exposed through the consented `agent_desktop` product
path. Its OS-exported display SPI remains a compatibility boundary. Creating it
can put a window from your current stage into the Stage Manager strip; external
monitors are untested. The old consent-free experimental engine commands and their
probe script have been removed. [The probe record](agent-display-probe.md)
is historical evidence, not a command to run or acceptance of the product UI.
