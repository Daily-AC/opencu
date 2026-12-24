# OpenCU on macOS

On macOS, OpenCU reads and operates app windows through Accessibility,
CoreGraphics and ScreenCaptureKit, and it can work in a background app while you
keep using the one in front.

**Status (v0.9.5):** npm package and source builds for Apple silicon. At the first release, 9 of 10
runs of the 18-check background GUI suite passed on the development Mac. The suite is
not re-run for every release, and the committed record is an earlier
[12-check run](../evidence/opencu-background-gui-2026-10-12.json). It has completed
a handful of real tasks. Read [Limitations](limitations.md) before relying on it.

## What it does

- **Works in the background.** Input goes to the target app's process and window
  only. Your foreground app keeps the keyboard and your cursor does not move. If
  the target brings itself to the front, for example a browser opening a tab,
  OpenCU hands the foreground back to you.
- **Holds its own permissions.** You grant Accessibility and Screen Recording to
  OpenCU once. Whichever agent starts it, macOS attributes the work to OpenCU,
  not to your terminal or agent app.
- **Minimal, reliable safety chrome.** A V in the menu bar with **Stop** (and
  permanent `STOPPED_BY_PERSON` latch) appears while an agent is active. Decorative
  pointer overlays, swarm animations and title-bar badges were removed.
- **Fast capture and local waits.** Screenshots default to `1x / <=1280px` JPEG
  (q=80) with `lossless: true` PNG opt-in and `region` ROI crops (0 px coordinate
  drift). `wait_for_change` waits locally via `AXObserver`, scoped polling and a
  `160×120` luma `FrameGate`, and `run_actions` runs batches in-Swift with optional
  semantic `target` matching (`MACRO_DRIFT`) and inline `until` waits.
- **Reads menus without opening them**, and reads web content in Chrome-family
  browsers and Electron apps.

## Reading a subtree or a specific app instance

Pass `scope` with an element number from the latest state to read only that
element's subtree, numbered again from `[1]`. Input tools and `run_actions` accept
the same option for their final state. Actions use the latest returned numbers;
scope keeps the original element object across polling and retries. If that object
disappears or leaves the observed window/menu bar, the result shows the whole
window with a notice. Omit `scope` to read the whole window again. Screenshots and
their coordinates still cover the window, not the subtree.

Within web areas, anonymous containers with children and only `AXPress` or passive
actions fold only when their subtree has another non-static-text element that
will remain listed. A pressable card containing only text keeps its indexed click
handle; wrappers above that card can fold. Ordinary anonymous layout is not a
replacement handle. Each candidate checks at most 200 descendants; an incomplete
probe keeps the container. Probe attributes and child lists are cached for the
main walk. Native interfaces do not run this probe and keep their existing
filtering. A retained link, button or article is not proof that its action equals
the wrapper's own click handler: a wrapper with a distinct action can still lose
its indexed target. A destination beyond the probe budget can leave extra
wrappers listed. Screenshots and coordinate input remain available.

Use `app: "pid:123"` to select one running instance when names, bundle IDs or paths
are ambiguous. `list_apps` retains its existing fields and adds `pidTargets`, a
list such as `["pid:123", "pid:456"]`, for running instances grouped by app path.
PID targets never launch an app; a process that has exited returns
`APP_NOT_RUNNING`. OpenCU's own process remains an invalid target.

Some background-launched apps have WindowServer windows before they publish
`AXWindows`. The no-window state and `NO_ACCESSIBLE_WINDOW` input error identify
this condition and suggest a shortcut such as `super+n` or one activation. OpenCU
does not perform either step automatically.

## Requirements

- Apple silicon Mac with macOS 14 or later. Developed on macOS 26.6 and also run
  on 15.6 in a VM; macOS 14 itself has not been tested.
- Standalone `--pure-swift` archives need no Node.js runtime (`opencu-engine mcp`
  serves MCP directly over stdio). npm installs and the `OPENCU_USE_NODE=1`
  fallback require Node.js 22+. A source build needs Apple's Command Line Tools.

## Install

```sh
npm install -g @z10/opencu
opencu setup
opencu doctor
```

The npm package contains the compiled engine, signed with OpenCU's own release
certificate. It is not notarized. npm does not mark the files it installs as
quarantined, so Gatekeeper lets the engine run; the same package downloaded in a
browser would be blocked. Every release is signed with the same certificate, so
permissions survive upgrades.

### From source

Source builds need Apple's Command Line Tools:

```sh
git clone https://github.com/Daily-AC/opencu.git
cd opencu
npm ci --ignore-scripts
npm run build
./bin/opencu setup
./bin/opencu doctor
```

The first `npm run build` creates a signing identity
for this Mac in `~/Library/Application Support/OpenCU/signing`, in its own
keychain; the login keychain is not modified. Every build is signed with it, so
permission grants survive rebuilds, and another app claiming OpenCU's bundle
identifier is refused. Deleting that directory means granting permissions again.

`opencu setup` opens a window in English or Simplified Chinese with live
Accessibility and Screen Recording status. Choose **Allow…** beside each one.
`opencu doctor` should then report both permissions and `ownPermissions: true`.
Screen Recording can need a new connection before it takes effect; text-only
reads work without it. If permissions are missing when an agent first calls
OpenCU, the setup window opens once by itself, without taking the foreground.

## How it runs

OpenCU opens no network port. By default on macOS, `bin/opencu` execs the single
Pure-Swift binary `OpenCU.app/Contents/MacOS/opencu-engine mcp` directly (set
`OPENCU_USE_NODE=1` to run the Node.js `src/server.mjs` fallback). On the first
tool call that needs desktop access, the frontend lazily launches its own
self-responsible engine worker as a `launchd` job over an authenticated local
socket, and the worker exits when the client disconnects. To build a standalone
zero-Node archive, run `python3 scripts/package-opencu.py --pure-swift` and verify
it offline with `python3 scripts/verify-release.py --pure-swift`.

The pi coding agent can load OpenCU as an extension (tested with pi 0.83):
`pi -e ./adapters/pi/opencu.ts`. See the [pi adapter guide](../adapters/pi/README.md).

## Stopping it

In ordinary macOS mode, the V appears while an agent is using OpenCU and hides
15 seconds after its last call. Menu-bar **Stop** refuses input, activation and
screenshots with `STOPPED_BY_PERSON`; text-only reads remain available in that mode.

In **macOS agent desktop** mode the menu-bar item stays for the desktop lifetime.
Closing or minimizing the preview only puts it in the Dock; click its Dock tile to
watch again. The preview's **Stop** button, menu-bar **Stop**, or a macOS Stop
Sharing control for the preview permanently stops that MCP connection. All app
calls, including text reads, then fail; only desktop status and cleanup remain
available. Windows return to their recorded frames when eligible; apps and unsaved
content stay open. A tool-requested stop alone permits a later explicit start.
Agents should stop the desktop when their task no longer needs it; a macOS desktop
with no tool calls for 5 minutes stops itself the same way.

Hosts using Swift MCP should drain stdout while sending requests and close
stdin when leaving. If the host closes stdin while a full output pipe has
stalled, OpenCU can abandon the unfinished reply to cancel the wait and
restore the desktop. Treat a missing reply as an unknown outcome. Never
repeat an input just because its reply was lost.

Stop does not undo delivered input and applies to its connection. Agents must
never reconnect around it without permission. It is a person-facing brake, not a
barrier against another local client or automation running as the same user.

## Agent desktop

On 2026-10-21, the owner passed all **7/7** product acceptance checks on a Mac
(macOS 26.6) with a **single built-in display and Stage Manager on**, both before
and after the 0.4.1 rebase and localization; the second run showed the Chinese
interface. The fixture returned its own window via a command file, standing in for
a person or app moving it back. The
[fixture-only evidence](../evidence/opencu-macos-agent-desktop-2026-10-21.json)
records the checks and scope. The first capture from a new build path showed the
macOS screen-capture reminder once, correctly naming “opencu”.

On 2026-10-22 the final 0.5.0 build passed all **8/8** checks on the same Mac in one
automated run that pressed only OpenCU's own consent card, preview buttons and Dock
tile through Accessibility, with fixtures only. It repeated the start, consent,
background input, manual return, tool stop and EOF checks. In addition, closing
and minimizing tucked the preview into the Dock and its tile brought it back; keep on top and clean view switched and were remembered; clean view kept the
agent display's shape; Stop latched; and an unused desktop stopped itself after
318 seconds and returned its window. Full-screen sharpness and the clean view's
hover were checked by the owner by hand
([evidence](../evidence/opencu-macos-agent-desktop-2026-10-22.json)).

The same `agent_desktop({action: "start" | "stop" | "status"})` tool automatically
opens a small **OpenCU agent desktop** window and a virtual monitor. The preview is
always **watch-only**: clicking it never forwards input. It is an ordinary window:
it can be resized, minimized, made full screen, kept on top with the pin button, or
switched to a picture-only clean view; its title bar returns on hover. Until then
its buttons are hidden from assistive technologies too; the menu-bar Stop remains. The picture
follows the window's size up to the virtual monitor's own pixels; the agent's
screenshots are captured separately and do not depend on it. The host, consent card
and Stop controls follow the first preferred system language:
Simplified Chinese for zh-Hans/zh-CN/zh-SG, English otherwise. MCP text and error
codes stay English; Windows host text stays English in this release.
Start moves no app window.
By default, an explicit `get_app_state` on a window outside the monitor presents **Move once**
and **Keep here** in the preview, bringing it back from the Dock if needed. The card expires after 60 seconds.
Declined or expired windows stay text-only/read-only for that desktop's lifetime.
Lock or request cancellation is not a decline; a later explicit read may ask again.
Full-screen, minimized and other nonmovable windows remain readable as reduced
text-only state, with the refusal reason in `opencu/agentDesktop` metadata. Internal
reads, waits and final action reads never ask or move a new window.

**Always allow moves to the agent display** is off by default. Change it in the
preview or in **Permissions…** (also available through `opencu setup` without
starting a desktop). The setting applies to all callers and apps for this Mac
user across connections and restarts. Only future explicit requests to move
ordinary background windows skip the card. A pending card still needs your
decision. The frontmost app, dialogs, file panels and uncertain window identities
keep their checks. Turning it off restores prompts on the next move, even for
running workers. It leaves already admitted windows in place. Both modes return
eligible moved windows on stop. Neither changes system permissions, background
input eligibility, host approvals or a previous refusal.

The bottom line distinguishes window reads, moves, input, timed delays,
waits for screen changes and wait timeouts. **Waiting for the next step**
means there is no current operation to show. The blue border fades over
1.8 seconds, then the preview stays still. Activity can interrupt the fade.
Reduce Motion keeps the active border still and skips both the text sweep
and the fade. The existing Stop button remains available.

[Pi](../adapters/pi/README.md) can report the start and end of a reasoning
block. Only then does the preview say **Thinking**. A tool, a request for a
decision, a pause or a stop takes precedence. Silence never implies thinking
or completion. A host that sends no signals needs no configuration.
Only the local authorization card identifies the window being requested.

The preview briefly marks input sent by OpenCU. Its pointer moves on mouse-down,
contracts while pressed and follows actual drag samples. After release a short
ring marks the actual target, even if the pointer is still moving. At the edges
the pointer faces inward. One short action label travels with the visible tip,
usually just below and to its right. It switches sides to stay inside the
picture and clear of the tip and click location. A new action interrupts the
previous animation. Reduce Motion disables travel, scaling and ring expansion.
Keyboard and coordinate-free AX actions show just the category in the upper
right, with no pointer, text value, key name or clipboard content. These marks
stay in the preview, even in clean view. They do not move your cursor or appear
in agent screenshots. Check the app's state to verify the result of an action.

A new window already on the agent display can inherit admission from an admitted
window of the same process; OpenCU does not move it and records no return frame.
A window of a different process already there gets an **Allow this window for the
agent?** card on an explicit read. Approval admits it without moving or restoring
it. macOS chooses where such unmoved windows go when the virtual display is
removed. Declined or previously returned windows cannot inherit admission.

Move once permits that exact window's move and its disclosed return on stop,
close or MCP EOF. New moves ask again by default. All input is restricted to admitted
windows still on the virtual monitor; `activate_app` is refused there. Return all
moved windows with the preview's or menu-bar **Stop**. To return just one, use that app's
own **Window > Move to** command for your display: activate the app first, or the
menu belongs to whichever app is in front. The same menu offers the agent display
for your own windows too; a window you move there yourself shows in the preview,
is not automatically available to the agent unless it inherits admission from the
same process as described above. Another process still needs an Allow this window
card. macOS relocates these unmoved windows when the agent display closes. The
invisible monitor cannot be dragged through the watch-only preview. The preview
opens without taking keyboard focus. If a window leaves the agent
display by any means, admission is revoked for this desktop lifetime and cleanup
leaves it where it went. No input is replayed. Apps, accounts, clipboard and files are
still shared with your session; this is not an isolation/security boundary.

Tool stop restores eligible windows, leaves apps and unsaved content open, and
confirms display removal from a fresh process. A later explicit start may ask
again. The preview's **Stop** button or menu-bar **Stop** permanently latches
`STOPPED_BY_PERSON` for the MCP connection, including when no tool call is running;
closing the preview does not. With no tool call for 5 minutes, and no pending
consent or lock, the desktop stops itself like a tool stop; the next app call returns
`AGENT_DESKTOP_IDLE_STOPPED` without sending input, until `agent_desktop` is called again.
Only status/cleanup remain available; never reconnect to bypass a stop. EOF also
cleans up. A crash relies on OS resource cleanup and cannot restore exact frames.

macOS pauses while locked (`SCREEN_LOCKED`, `status.parentLocked: true`) and keeps
ownership for cleanup. Unlock requires a fresh observation; queued input never
resumes. Preview errors and display-layout changes fail closed and clean up,
without recreating a worker/display or falling back to the person's windows.
Status/stop remain responsive while a consent card is waiting. The preview may
show macOS's screen-recording indicator for its lifetime. If the person stops
preview sharing through macOS, `STOPPED_BY_PERSON` latches; other stream failures
return `AGENT_DESKTOP_LOST` and clean up without restarting the stream.

You can keep using the Mac while the desktop starts and windows move. A move stops
only if you start using that window: its app comes forward, or a mouse button is
held over it. Then `AGENT_DISPLAY_PERSON_ACTIVE` affects that move only: OpenCU restores that window,
keeps the other approved windows and the desktop, and leaves the target reduced.
A later explicit read may ask again; there is no automatic retry. If restoring that
window fails, cleanup fails rather than losing its recovery record. An interrupted
start fails cleanly and removes its display. One agent display
per GUI session; another connection receives `AGENT_DISPLAY_BUSY`.

Custom-drawn (opaque) windows that expose only title-bar controls in Accessibility
remain refused outside `agent_desktop` (`BACKGROUND_INPUT_UNSUPPORTED`). Once
explicitly admitted onto the agent desktop, background coordinate clicks, drags,
scrolls, keyboard input and paste are unlocked with enforced `BackgroundFocus`,
one-time off-bounds key-window priming (`primeOpaqueKeyWindow`, bypassing Qt
`acceptsFirstMouse:`), and an active `OPAQUE_FOCUS_STOLE` circuit breaker that
restores the prior foreground app and permanently latches background input off
for that app in the session if it steals focus. Honest limits: Qt modal/pop-out
windows rely on reactive latch recovery rather than kernel focus prevention, the
one-time key-window prime can dismiss an already-open transient popup, and live
Chinese Pinyin IME in background Qt windows is unverified (use `paste` for CJK).

On an authorized idle Mac, the owner can run the fixture-only acceptance:

```sh
node scripts/verify-agent-desktop-mac.mjs --owner-present
```

The script needs Stage Manager already enabled and existing OpenCU permissions.
It asks the person to answer consent cards and use the preview's window controls; a fixture moves its
own window back to stand in for the person taking it back;
it never targets personal applications. See [ADR 0003](adr/0003-macos-agent-desktop-virtual-display.md).

Limitations that apply on macOS are in [Limitations](limitations.md).
