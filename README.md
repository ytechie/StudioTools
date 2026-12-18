# StudioTools

StudioTools turns the built-in speakers of two Apple displays into **one wide stereo soundstage**. Your Studio Display plays the left channel and your Studio Display XDR plays the right. A lead vocal can sound like it’s coming from the space between your screens.

Your Mac’s volume and mute keys control both displays. You can also link their brightness from the menu bar. Each feature works on its own.

| Stereo Displays | Linked brightness |
| :---: | :---: |
| ![Stereo Displays with the Balanced EQ preset and separate left and right speaker tests](docs/screenshots/stereo-dark.png) | ![Linked brightness at 112%, using the XDR’s extra range](docs/screenshots/brightness-dark.png) |

## Tune the speakers to your desk

If the bass sounds stronger on one side, [Auto-Match](docs/reference.md#auto-match) can help. It uses a microphone to measure each display where you sit and six inches to either side. It then applies EQ to each display to reduce differences that show up in all three positions.

Switch between **Original** and **Matched** while music plays to hear the difference. Try **Balanced** to tame peaks both speakers share or **Warm** for softer highs. [Adaptive EQ](docs/reference.md#volume-adaptive-eq) adjusts the correction as you change the volume.

![Frequency Response compares the left and right speakers from 40 Hz to 16 kHz, with Balanced selected](docs/screenshots/frequency-response-light.png)

*The graph shows sample data before EQ. Use **Verify at Center** to see how closely your speakers match after calibration.*

## Everyday playback

**Calls and headphones.** Music can fill both screens while Teams calls stay on the XDR by default. Choose **System Default** in Teams. Switching to headphones pauses display stereo.

**Playback recovery.** StudioTools remembers your speakers and resumes stereo when both return and the XDR is selected. If the audio engine stalls, StudioTools automatically retries playback.

**Low overhead.** StudioTools skips menu-only updates when you close the menu. Its audio mixer reuses preallocated memory and never waits on locks while processing sound.

## Match screen brightness

Adjust either display and the other follows. If the same percentage looks different on each screen, [match them by eye](docs/reference.md#match-brightness) at four brightness levels. StudioTools fills in the settings between them. **100%** brings both screens to their brightest match. If the XDR has room to go brighter, the slider continues past 100% for that screen alone.

## Get started

Build with the latest Xcode or Command Line Tools. Stereo Displays needs no extra driver.

```sh
git clone https://github.com/ytechie/StudioTools.git
cd StudioTools
./scripts/build-app.sh
open build/StudioTools.app
```

Click the two-display icon in the menu bar.

- **Stereo:** Select **Studio Display XDR Speakers** in **System Settings → Sound → Output**. Start at low volume, turn on **Stereo Displays** and allow system audio access. Try **Test Left** and **Test Right**. For movies, choose a stereo soundtrack so you don’t lose center-channel dialogue.
- **Brightness:** Use separate desktops, turn off automatic brightness in **System Settings → Displays** and enable **Link brightness** in StudioTools.

Audio stays on your Mac. Only speaker measurements use the microphone, and StudioTools saves no recordings.

[Speaker timing](docs/reference.md#speaker-timing) · [EQ presets](docs/reference.md#target-curve) · [Full technical reference](docs/reference.md)
