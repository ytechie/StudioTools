# StudioTools

Small native utilities for this desk setup. The first feature, **Displays**, makes
the Apple Studio Display (left) and Studio Display XDR (right) work as one setup:

- **Linked brightness.** You set brightness by hand, and both screens stay in step.
  Adjust either screen with the keyboard, Control Center or the slider. After you
  match the displays, the shared slider goes past 100% to brighten just the XDR.
- **Real stereo.** The left channel plays on both speakers of the left screen, and the
  right channel plays on both speakers of the right screen. Nothing reaches the
  screens' other channels. There is one shared volume and mute.
- **Native volume (optional driver).** With the StudioTools Stereo driver installed,
  Control Center and the volume keys set the pair's volume like any other output.
- **Speaker timing.** Delay either screen by up to 50 ms, in 0.1 ms steps, so both
  play in step.

## Match brightness

Quit any other copy of StudioTools before opening `build/brightness/StudioTools.app`.
Use the displays as separate desktops. In System Settings > Displays, turn off
automatic brightness and temporarily disable True Tone and Night Shift.

1. In the menu bar, choose **Match Brightness…**, then **Start Matching**.
2. Both displays show light gray. From your usual seat, adjust the XDR until
   the two screens look equally bright. Choose **Next** after each match.
   The regular display steps through 100%, 75%, 50% and 25%.
3. Choose **Save and Link** to return to the regular display’s starting brightness
   and apply the matching XDR setting. **Cancel** restores both original settings.

StudioTools saves the matches for this pair and interpolates between them.
**100%** returns to the brightest match. Above it, each extra point moves only
the XDR by one slider point. For example, if the XDR matches at 80%, the linked
slider ends at 120%. These percentages describe settings, not measured nits.
If the match already uses the full XDR range, the slider stops at 100%.

Use **Recalibrate…** after changing display presets. **Remove Matches…**
restores the previous per-screen offsets for future adjustments. Turning off
**Link brightness** lets you adjust each display independently without losing the matches.

## Stereo Displays (0.6, macOS 26 or later)

Use this mode with the regular Studio Display on the left and the XDR on the right.
It needs no virtual driver or Accessibility permission. Stop the Terminal trial
with Control-C before opening the menu app. If the previous stereo pair or its
background playback is on, turn those off first.

1. Copy `build/brightness/StudioTools.app` to Applications or `~/Applications` and open it.
2. Choose **Studio Display XDR Speakers** in Sound and **System Default** in Teams.
3. Turn on **Stereo Displays** and allow StudioTools to use system audio. Start at
   low volume and use **Test Left** and **Test Right** to check the speakers.
4. Turn on **Launch at login** to start StudioTools when you sign in. If macOS
   asks for approval, follow the Login Items link.

The volume keys control the XDR. The left display follows its volume and mute.
StudioTools remembers the two speakers and resumes when both return and the XDR
is selected. After laptop fallback, it can select the XDR if the volume setting
won’t increase and mute is preserved. If it stays paused, select the XDR in Sound.
Selecting headphones pauses stereo. Quitting releases the audio tap. Turning off
**Stereo Displays** also forgets the pair and exposes the previous stereo controls.

With the menu closed, StudioTools skips unlinked brightness and menu-only updates.
It listens for device and XDR volume changes, checks active playback and speaker
levels once a second, and rescans devices every ten seconds in case it missed a change.

Under **Apps on XDR only**, **Keep Teams on XDR only** is checked by default.
Uncheck it to route Teams and its known helpers through both displays with the
selected EQ. StudioTools remembers this choice separately from other app
exclusions. Switching rebuilds the audio route and may briefly interrupt sound.
Use **Add App** to exclude other apps. This applies to apps using
the XDR output. Shared WebView2 helpers can affect other apps, and a separate
helper may still play in stereo. Use stereo sources: only channels 1 and 2
play, so multichannel movies may lose center-channel dialogue.

To rebuild this version with the Command Line Tools on this Mac:

```sh
SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ./scripts/build-app.sh build/brightness/StudioTools.app
```

## Optional Terminal trial (macOS 26 or later)

This Terminal-only experiment assumes a Studio Display on the left and a Studio Display XDR
on the right. Quit the menu app and stop any existing stereo pair first. Select **Studio
Display XDR Speakers** in Sound and **System Default** in Teams. Start at low volume.

```sh
cd ~/src/StudioTools
SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ./scripts/build-app.sh build/XDRTrial.app
build/XDRTrial.app/Contents/MacOS/StudioTools --check-xdr
build/XDRTrial.app/Contents/MacOS/StudioTools --xdr-trial
```

The check inspects the route and tap configuration without capturing audio. The trial
needs System Audio Recording permission. If macOS names Terminal, that grant can
cover other commands run there. Revoke any temporary grant after the trial in
System Settings > Privacy & Security > Screen & System Audio Recording.

The trial sends stereo channels 1 and 2 to the two displays and copies XDR volume
and mute to the left display. Teams and the WebView2 helpers printed by the check
stay on the XDR if Core Audio honors the exclusions. Other apps using those helpers
may also stay on the XDR. Use stereo content: multichannel movies can lose dialogue
because the trial drops the center and surround channels.

Press **Control-C** to release the tap. The left display keeps its last matched level.
The trial leaves other outputs alone except when it sees the XDR disconnect and the
MacBook Pro speakers take over. Once both displays return, it can reselect the XDR
if its volume setting is no higher and the switch preserves mute. If it stays paused,
select the XDR in Sound. The trial installs no driver or login item.

Before relying on it, try a Teams test call with music playing. Check that speech
comes only from the XDR, music spans both displays, and volume and mute affect both.
Repeat after restarting Teams, switching to headphones, sleeping and redocking.
Stop the trial if audio disappears, echoes or doubles. Check recording permission
if you hear silence. A running callback alone
cannot confirm permission, app separation or audible playback.

## Build and run

```sh
./scripts/build-app.sh          # creates build/StudioTools.app (ad hoc signed)
open build/StudioTools.app      # menu bar icon: two displays
```

The app build includes `Packaging/StudioTools.icns`. To regenerate it after
editing the artwork, run `swift scripts/render-icon.swift` followed by
`iconutil -c icns .build/StudioTools.iconset -o Packaging/StudioTools.icns`.

Read-only diagnostics, which change nothing:

```sh
build/StudioTools.app/Contents/MacOS/StudioTools --diagnose
```

Silent check of the playback device: it builds StudioTools' private engine device
without taps or audio, prints its layout and removes it.

```sh
build/StudioTools.app/Contents/MacOS/StudioTools --verify-engine-device
```

Tests use fake hardware and an in-process host for the driver: `swift test`. To
build a second copy beside a running one:
`./scripts/build-app.sh build/staged/StudioTools.app`.

The driver and its installer package (no admin rights needed to build):

```sh
./scripts/build-driver.sh       # build/staged/StudioToolsAudio.driver and .pkg
```

## Install the StudioTools Stereo driver (optional)

Without the driver, everything works except Control Center and the normal volume
keys. To add them:

1. Quit StudioTools.
2. Double-click `build/staged/StudioToolsAudio.pkg` and follow Installer. It asks for
   your password and copies only `StudioToolsAudio.driver` into
   `/Library/Audio/Plug-Ins/HAL`. It runs no scripts.
3. Restart audio so macOS loads it: run `sudo killall coreaudiod` in Terminal (sound
   stops for a second or two), or restart the Mac.
4. Open StudioTools. **Play Stereo Through Both Screens** now selects "StudioTools
   Stereo" and removes the older StudioTools aggregate. macOS asks once to let
   StudioTools use system audio (Screen & System Audio Recording).

StudioTools Stereo is a 2-channel output with no input, so apps can't record from it.
It starts at 50% volume. Its volume and mute are the one control for both screens: the menu
slider, Control Center and the volume keys all change it, from silent to the screens' full
volume.

While the pair plays, StudioTools sets both screens' own speakers to that volume and mutes or
unmutes them both with it, so the volume is applied once, by the screens. If a screen drifts,
comes back from sleep or a reconnect at a different level, was left muted, or was turned down
when sound fell back to it, StudioTools sets it back to match. If it can't, the menu says which
screen didn't match and StudioTools tries again every couple of seconds; a screen stuck louder
than the volume is kept silent until it matches. StudioTools never changes the screens' speakers
while headphones or another output is selected.

Because the screens are never left above the chosen volume, sound that falls back to one of them,
or that you send to it directly, plays at the level you were already hearing.

The first time 0.5 plays, it moves the volume onto the screens at the loudness you were already
hearing (for example, screens at 39.7% with StudioTools Stereo at 50% both move lower, to the
level that sounds the same on the screens' own volume curve, and the slider shows that level). It lowers before it raises, so nothing gets louder during the switch.

To remove the driver: quit StudioTools, run
`sudo rm -rf /Library/Audio/Plug-Ins/HAL/StudioToolsAudio.driver`, then
`sudo killall coreaudiod` (or restart). **Play Stereo Through Both Screens** then
uses the aggregate pair again.

## How to use

1. Click the menu bar icon. Turn on **Link brightness**, then drag **Both screens**.
   Use **Match Brightness…** for the Studio Display and XDR, or **Per-screen offset**
   for a fixed adjustment before calibration.
2. Open **Screens and speakers** to check which screen and speakers are on each side.
   **Swap** reverses them.
3. Next to **Test**, click **Left** or **Right** to play a short, quiet tone on both
   speakers of that screen.
4. Click **Play Stereo Through Both Screens**. This creates the "StudioTools Stereo"
   output and selects it. The first time, macOS asks to let StudioTools use system
   audio (Screen & System Audio Recording). Allow it, then play something. Use the
   **Volume** slider, or Control Center and the volume keys with the driver installed.
5. Without the driver, you can turn on **Volume keys control the pair**. This asks
   for Accessibility permission. The keys only act on the pair while it is the
   selected output; for any other output (headphones, for example) they behave
   normally. With the driver this option is hidden because macOS handles the keys.
6. **Stop Stereo Pair** switches back to the previous output, set no louder than what you were
   hearing (muted if the pair was muted), and removes the StudioTools aggregate. If no output can
   be set safely, the pair keeps playing and the menu says so. If headphones or another output is
   already selected, Stop leaves it alone. The driver stays installed.

### Frequency response

With **Stereo Displays** on, open **Frequency Response**. Choose the same mic
you use for timing or select another one. Set it at your listening position,
pause other audio, disable automatic gain and voice processing if possible,
and start at low volume. Use a mic running at 44.1 kHz or higher.

**Measure Response** plays four logarithmic sweeps from 40 Hz to 18 kHz,
alternating left and right for about 11 seconds. Keep the mic and volume
steady. Closing the window cancels the measurement. StudioTools saves no
audio and changes neither the system input nor the EQ.

- **Both displays** compares 27 one-third-octave bands centered from 40 Hz
  to 16 kHz. Each curve is relative to the same average across both displays
  from 500 Hz to 2 kHz. These are relative levels at the mic, not calibrated SPL.
- **Difference** shows XDR minus Studio Display in dB. Positive means the XDR
  is louder. The mean is the signed average across usable bands.
- **Values** lists the levels and difference for each usable band.

The analysis compares each sweep with the source signal and estimates noise
from the opening silence. A band must clear the noise threshold on both passes
and agree within 3 dB for each speaker. Unreliable bands are omitted. Room
reflections and microphone placement affect the result. Repeat at a nearby
position before drawing conclusions about the speakers themselves.

### Auto-Match

Open **Frequency Response** with Stereo Displays active. Use a movable mic
with fixed gain. Pause other audio, including calls, and keep the volume steady.

1. Put the mic at ear level where you normally sit. Choose **Match Speakers**
   to measure the center. Each position takes about 11 seconds.
2. Move the mic 15 cm (6 in) left of center and choose **Measure Left**.
   Move it 15 cm right of the original center and choose **Measure Right & Apply**.
   Keep the same height and orientation. Both speakers play at each position.
3. Return the mic to center and choose **Verify at Center**. The comparison
   uses the mean absolute left/right gap on common bands from 100 Hz to 8 kHz.
   It also counts how many bands are within 1.5 dB. The goal is a smaller gap.

Use **Target Curve** in the menu or response window to compare settings
without restarting playback. Matched can sound quieter: it uses up to
eight cuts, including an optional balance trim, and reserves 1 dB of headroom.
The fit targets differences that keep the same direction and vary by no more
than 4 dB across the three positions. It avoids boosting dips. Filters can
also affect neighboring frequencies. Excluded audio bypasses EQ.

Setup measures with EQ bypassed. **Cancel Measurement** stops the current
pass. **Cancel Setup** or closing the window restores the previous selection.
A successful match replaces the saved profile. StudioTools remembers the
speaker IDs, mic ID, volume, center band differences, filters and playback
selection locally. It restores EQ only for the same pair. No mic audio is saved.
Manual timing and speaker tests bypass EQ. **Measure Response** measures
whichever playback setting is selected.

### Target Curve

Existing profiles keep their Original or Matched setting. They saved only the
difference between speakers. Run **Single Level** or **Adaptive EQ** again to
measure peaks shared by both displays. New calibrations select **Balanced**
when enough bands repeat across the three mic positions.

| Setting | Sound |
|---|---|
| Original | Bypasses EQ. Stereo routing and timing stay on. |
| Matched | Reduces differences between speakers. |
| Balanced | Adds shared peak reduction with a gentle downward target of 0.8 dB per octave. |
| Reference | Trims shared peaks toward a flat target. |
| Warm | Leaves more bass and softens highs with a 1.5 dB per octave downward target. |

The last three settings build on Matched. They trim only peaks present on both
speakers across all three positions, using 1 kHz as the target reference.
The mic's own frequency response affects these cuts. A calibrated measurement
mic gives a better reference. Compare at similar loudness because trimming
peaks can sound quieter than Matched.
Each measured level adds up to three identical cuts per side, centered from
100 Hz to 8 kHz, with up to 4 dB of shared reduction at the measured bands.
They never boost bass or fill dips. Adaptive EQ blends the cuts of adjacent
levels. If there are no qualifying peaks, a curve can sound the same as Matched.
The last measurement keeps its original label when you switch curves. Use
**Measure Again** for a new graph. **Verify at Center** compares left/right
balance, not how flat the combined response is.

### Volume-adaptive EQ

**Frequency Response → Adaptive EQ** measures three listening levels at each
of the same three mic positions. Pause music and calls first. Hardware volume
changes also affect apps that bypass StudioTools.

1. Select a mic with fixed gain and position it at ear level in the center.
   Set the Mac to your highest comfortable listening level. Choose low, mid
   and high percentages at least five points apart, at or below that volume.
2. Choose **Run Three Levels**. Each position takes about 35 seconds. The app
   restores the starting volume after each set, including cancellation. If you
   change the Mac volume or switch outputs, it stops and respects that choice.
3. Inspect **Volume Response** for the original center differences from 100 Hz
   to 8 kHz. If the lines nearly overlap, **Cancel Setup** keeps your old match.
   Otherwise move 6 inches left of center, then 6 inches right of center, and
   run each set when prompted. The final set replaces the saved match on success.
4. Return to center and choose a saved level from **Verify at Center**. The
   app steps down to that level, measures with EQ on and restores your volume.
   Levels above the current volume are disabled.

Matched uses up to eight shared filter centers. It interpolates the signed cuts
in dB between measured levels and holds the nearest setting outside the range.
Volume changes crossfade over 20 ms. The microphone stays off during normal
playback. Existing single-level profiles continue to work. Choose **Original**
to bypass EQ, or **Single Level** to start a new fixed-volume calibration.

### Speaker timing

With **Stereo Displays** on, expand **Speaker timing** and select a microphone.
Put it near where you listen, pause music, stop any test clicks and start at low
volume. Choose **Measure Timing**. The first run asks for microphone access.
The mic choice is remembered separately from the Mac's default input.

StudioTools plays alternating sweeps for about five seconds with your current
delay applied. It compares five readings and suggests a total delay when at least
four agree within 0.2 ms of the median. The result includes sound travel time
to the mic. An off-center mic can bias it. Set the suggested delay manually
and measure again to check the remaining difference.

Measurement never changes your saved timing. The app reads the selected input
only during the test, processes samples in memory and saves no recording.
Choose **Cancel Measurement** to stop early.

If one screen sounds slightly early, open **Speaker timing**:

1. Start at low volume, then click **Play Sync Clicks**. Both displays click every
   half second until stopped. The clicks are about 14 dB louder than in 0.6.3.
2. Choose the screen that sounds early and move the slider (or use the stepper, 0.1 ms
   per click) until the clicks sound like one. The panel states which screen is
   delayed and by how much.
3. Click **Stop Sync Clicks** to resume normal playback. **Reset** removes the delay.

The delay is saved, applies to music
and the **Test** tones, and stays with the physical screen if you swap sides. Changes
fade over 10 ms so they don't click.

### How the stereo works

Apps play to "StudioTools Stereo": the 2-channel driver output when it's installed,
otherwise a 16-channel aggregate (8 per screen). StudioTools reads that output's mix through a system audio tap, which keeps the raw output
silent, and copies the left channel to the left screen's front left and front right
speakers and the right channel to the right screen's. The left screen's clock drives
the pair, and the right screen is drift-corrected. StudioTools leaves its own sound
out of the tap, so it never hears itself. Audio isn't stored, sent anywhere or
amplified: the gain is at most 1 (the driver's volume, squared, or unity with the
aggregate).

StudioTools only reads system audio after you click **Play Stereo Through Both
Screens** (or **Start Stereo Playback**) in this version. If an older version left the
pair selected, the panel says **Selected, stereo playback not started** and waits for
you. If playback can't start at launch, on wake or after **Apply Changes**, StudioTools
switches to the output you used before (or a screen's speakers) the same protected way as the
guardian below: the new output is set no louder than what you were hearing, or muted when that
isn't known, before it's selected. Only then is the pair turned off, and the panel says why. If
no output can be switched to safely, StudioTools Stereo stays selected (silent), stereo stays on,
and it tries again a few times over about a minute; after that, choose an output yourself.

If the panel says **Waiting for sound** while something is playing, allow StudioTools
under Privacy & Security › Screen & System Audio Recording (**Open Privacy
Settings…**), then turn the pair off and on.

Changing sides or speakers while the pair exists doesn't change what's playing. The
panel shows **Not applied yet** with the differences; while the pair plays, the
**Test** buttons use the applied setup. Click **Apply Changes** to rebuild or remap
the pair. The
app reads the result back and reports any mismatch. If a step fails, a partly built
pair is removed and the message says which output is now playing.

If volume or mute reaches only one screen, the message names the speakers that failed.
While the pair is the selected output, volume keys always go to the pair, even if a
write fails. They are never passed to another output.

## Background playback (0.4, optional)

**Keep playing when StudioTools quits** (in the menu, under the speaker settings) moves stereo
playback into two per-user background services. Both are registered through macOS Login Items,
with no administrator rights:

- **Renderer** (`local.StudioTools.renderer`) plays the pair. It keeps playing if the menu app
  quits or crashes. launchd restarts it if it crashes.
- **Guardian** (`local.StudioTools.guardian`) watches the renderer. If the renderer dies, freezes,
  or its audio stops reaching the screens while StudioTools Stereo is selected, the guardian switches the output
  to the left screen's speakers (or the right screen's, then the output you used before). Before
  switching, it sets that output no louder than what you were hearing and checks it took. If that
  level isn't known (StudioTools Stereo muted, at zero, or unreadable) or the output has no volume
  control, the output is muted instead; an output that can't be muted is skipped. If none is safe,
  StudioTools Stereo stays selected and silent, and the guardian tries again with growing gaps (up
  to a minute). It only acts when a StudioTools output is selected, so headphones or any output
  you picked are never changed. Quiet audio and sleep don't trigger it.
- After three crashes within two minutes, playback pauses with sound on the speakers until you click
  **Start Again**.

| Action | What happens |
|---|---|
| Quit StudioTools (menu or ⌘Q) | Only the menu closes. Sound keeps playing. (Without background playback, quitting moves sound back to the previous output, set no louder than it was.) |
| **Stop Stereo Pair** | The previous output comes back no louder than what you were hearing (muted if the pair was muted), then playback stops. If that can't be done, playback continues and the menu says why. |
| Turn off **Keep playing when StudioTools quits** | Both services are removed from Login Items, and playback moves back into the menu app. |
| Log out or shut down | The renderer stops cleanly and the output isn't changed. Both services start again at the next login, and the renderer resumes playing only if stereo was on. |
| Not allowed yet, or turned off in Login Items | The menu app plays instead (and quitting it stops sound). The panel says what's missing. |
| Renderer not answering | The menu app takes over once the renderer lets go of the screens; until then the guardian moves sound to the speakers. |

The menu app plays from the background service only while the renderer is allowed and answering.
Only one process can play the screens at a time, so the two never play together. If both services
are turned off in Login Items while the menu app isn't running, nothing plays until you open
StudioTools again or choose another output.

### Deploy 0.4

1. Turn off **Play Stereo Through Both Screens** (or leave it on). Then quit the running StudioTools.
   Version 0.3 doesn't know about the services, so it must not run alongside 0.4.
2. Copy `build/staged-0.4/StudioTools.app` to `~/Applications/StudioTools.app` and open it.
   Brightness and speaker settings carry over, because they're stored by bundle ID.
3. In the menu, turn on **Keep playing when StudioTools quits**. If macOS asks, allow StudioTools in
   System Settings ▸ General ▸ Login Items. The renderer may also need **Screen & System Audio
   Recording** permission the first time it plays.

### Upgrade from 0.4 to 0.5

The services run from the app, so remove them before replacing it.

1. Turn off **Keep playing when StudioTools quits**, then check both services are gone (step 2 below).
2. Quit StudioTools, replace the installed `StudioTools.app` (in `/Applications` or `~/Applications`) with `build/staged-0.5/StudioTools.app`,
   and open it. Brightness, timing and stereo settings carry over.
3. Turn **Keep playing when StudioTools quits** back on. If macOS asks, allow it in Login Items.

To go back to 0.4, do the same with the 0.4 app. 0.4 also applies the volume itself, so it plays
quieter until you raise it.

### Turn off or roll back

1. Turn off **Keep playing when StudioTools quits**. This removes both services.
2. Check both are gone before going back: neither StudioTools item is listed in System Settings ▸
   General ▸ Login Items, and in Terminal both
   `launchctl print gui/$(id -u)/local.StudioTools.renderer` and
   `launchctl print gui/$(id -u)/local.StudioTools.guardian` report that the service can't be found.
   If either is still there, open 0.4 again and turn the switch off again (or remove it in Login Items).
   Don't open 0.3 while either service is still registered.
3. Quit 0.4 and open `build/staged/StudioTools.app` (0.3).
4. Then delete `~/Applications/StudioTools.app` and `~/Library/Application Support/StudioTools/Service` if you want.

The app has to stay in an Applications folder while the services are on, because launchd runs them from the app.

## What it will not do

- It doesn't change brightness when it launches or wakes. It changes audio then only to
  resume stereo you already turned on, or to move sound safely off StudioTools Stereo when
  playback can't resume (see above).
- It doesn't modify any other aggregate device, including an existing "Aggregate
  Device". It doesn't switch the output away from headphones or other devices.
- The app itself needs no admin rights and makes no network access or telemetry. It adds
  Login Items only when you turn on **Keep playing when StudioTools quits**. Only the optional
  driver package needs your password to install.

## Notes

- Turn off **Automatically adjust brightness** for the XDR (System Settings ›
  Displays). Otherwise its automatic changes are copied to the other screen.
  The app shows a warning when this applies.
- After each rebuild the ad hoc signature changes. Re-allow StudioTools under
  Screen & System Audio Recording, and under Accessibility if you use volume keys.
- System sleep stops the stereo engine (in the menu app or the background renderer), and it
  restarts on wake; the guardian waits a few seconds after wake before judging it. Screen
  sleep doesn't interrupt sound.
- When volume keys control the pair, macOS doesn't show its volume overlay.
- Previous versions are kept in `build/previous-0.1/` and `build/previous-0.2/`. To
  go back to 0.2, quit StudioTools, remove the driver (above) if you installed it, and
  open `build/previous-0.2/StudioTools.app`. Brightness settings are shared.
- To upgrade from 0.2 to 0.3: quit StudioTools, replace `build/StudioTools.app` with
  `build/staged/StudioTools.app`, then open it. Brightness settings carry over. After
  replacing the app, re-allow it under Screen & System Audio Recording.
- To remove everything: quit, remove the driver if installed, delete `build/`, and
  run `defaults delete local.StudioTools`.
