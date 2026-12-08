# Mic Volume Fix for Mac

A Firefox extension that fixes a Firefox bug on macOS: websites such as Google Meet get almost no
sound from the built-in MacBook microphone. Other people barely hear you, and the site's mic meter
hardly moves. Only the built-in microphone has been tested; other microphones may or may not be
affected.

It works in Firefox and in Firefox-based browsers such as Zen. On Windows and Linux it does nothing.

## Install

- **From addons.mozilla.org:**
  [Mic Volume Fix for Mac](https://addons.mozilla.org/firefox/addon/mic-volume-fix-for-mac/).
- **From source, for testing changes:** build the zip with `scripts/package.sh`, then in Firefox
  open `about:debugging` → This Firefox → Load Temporary Add-on (removed on restart).

Remove it once Firefox fixes the bug (see below); it does no harm in the meantime.

## What goes wrong

On macOS, Firefox captures the microphone through Apple's voice processing (the VoiceProcessingIO
audio unit) as soon as one microphone track in a page wants echo cancellation, noise suppression or
auto gain. But it asks Apple's unit only for the processing that *every* track on that microphone
has in common. When that is partial, Firefox puts the unit in **bypass**, and on recent MacBooks a
bypassed unit delivers the built-in microphone about 50 dB too quietly.

Pages hit this when they:

1. open two microphone tracks with different processing. Google Meet opens a processed track and,
   12 ms later, an unprocessed one;
2. ask for a partial mix on one track, e.g. echo cancellation without noise suppression, or only
   auto gain.

Measured on an M5 MacBook Pro (macOS 27.2), same speech each time:

| Capture mode | Level |
|---|---|
| Plain capture, no voice processing | −22.8 dBFS |
| Apple's voice processing, on | −22.2 dBFS |
| Apple's voice processing, **bypassed** (Firefox's state in Meet) | **−72.1 dBFS** |

Older Macs (e.g. M2) don't show the quiet bypass, which is why the bug is hard to reproduce for
some developers.

Mozilla bugs: [1896938](https://bugzilla.mozilla.org/show_bug.cgi?id=1896938) (microphone volume
extremely low on Mac), [1914046](https://bugzilla.mozilla.org/show_bug.cgi?id=1914046) (be stricter
on allowed processing combinations), [2098592](https://bugzilla.mozilla.org/show_bug.cgi?id=2098592)
(macOS 27).

## What the extension does

It rewrites microphone requests in each page so Firefox never asks Apple's unit for a partial mix:

- a request for any processing gets full processing (echo cancellation, noise suppression, auto gain);
- while any microphone track in the page wants processing, every microphone track in the page gets
  full processing (including tracks opened shortly after a processed one stopped);
- a page that only asks for unprocessed audio, like a music or recording site, is left alone. That
  capture doesn't use Apple's unit and works normally.

What Apple's unit did for each request pattern, read from the macOS log, in a throwaway Zen
(Firefox 161) with and without the extension (`test/browser`):

| Pattern | Without | With |
|---|---|---|
| Google Meet's two tracks | bypassed | processing |
| Unprocessed track, then a processed one | bypassed | processing |
| Echo cancellation only | bypassed | processing |
| Auto gain only | bypassed | processing |
| Processed track switched to unprocessed | briefly bypassed, then ~10 s quiet | same (see limits) |
| One processed track | processing | processing |
| Unprocessed only | unit not used, works | unit not used, works |

In a real Google Meet call on the same Mac, Meet received −60 to −84 dBFS from the built-in
microphone without the extension and −27 to −34 dBFS with it.

### Trade-offs and limits

- A site that wants an unprocessed track *next to* a processed one gets processed audio on both.
- A page that switches its only track from processed to unprocessed mid-call still gets about 10
  seconds of near-silence while Apple's unit shuts down. The extension leaves that switch alone so
  sites that want clean, unprocessed audio keep it.
- It works per page and per frame; it can't coordinate tracks in different tabs.
- It tells macOS apart from other systems by what the browser reports to websites. Browsers that
  hide the operating system (`privacy.resistFingerprinting`, e.g. LibreWolf or Mullvad Browser)
  report Windows, so the extension stays off there.
- `getSettings()` reports the processing the track really has, which may differ from what the site
  asked for.

### Permissions and privacy

The extension needs access to all websites because any site may use the microphone. It only wraps
`getUserMedia` and a few `MediaStreamTrack` methods in the page. It collects no data, makes no
network requests, and stores nothing.

## Testing it yourself

- `test/browser/run-repro.sh <stock|ext> <mode>` opens a request pattern in a throwaway, headless
  Firefox or Zen (temporary profile) and prints what Apple's voice-processing unit did, read from
  the macOS log. Modes are listed in `test/browser/test.html`. The browser needs microphone
  permission in System Settings. The script refuses to run while a microphone is in use or a
  browser update is waiting to be installed.
- `test/mic-level/run-mic-test.sh` measures the built-in microphone's level in each capture mode,
  without any browser. Speak at a steady volume for about 50 seconds when it chimes. Nothing is
  recorded.

## License

MIT, see [LICENSE](LICENSE).
