// Runs in each page's own JavaScript world, before any page script, on macOS only.
//
// Firefox on macOS captures a microphone through Apple's voice processing as soon as one microphone
// track in a page wants processing (echo cancellation, noise suppression or auto gain), but bypasses
// that processing unless every track on the device wants both echo cancellation and noise
// suppression. With processing bypassed, the built-in microphone of recent MacBooks is about 50 dB
// too quiet. So, within a page:
//   - a request for any processing gets full processing (partial mixes would be bypassed);
//   - while any microphone track wants processing, every microphone track gets full processing;
//   - a page that only asks for unprocessed audio is left alone (that capture works normally).
(() => {
  "use strict";

  const VERSION = "1.0.0";
  if (Object.prototype.hasOwnProperty.call(window, "__macMicFix")) {
    return;
  }
  const isMac = /^Mac/.test(navigator.platform || "") || /Macintosh/.test(navigator.userAgent || "");
  if (!isMac || !window.MediaDevices || !window.MediaStreamTrack) {
    return;
  }
  Object.defineProperty(window, "__macMicFix", { value: VERSION });

  const KEYS = ["echoCancellation", "noiseSuppression", "autoGainControl"];
  // Apple's voice processing stays allocated for ~10 s after the last processed track stops, and an
  // unprocessed capture opened meanwhile is just as quiet. Treat that window as still processed.
  const RECENT_MS = 15000;

  const nativeGetUserMedia = MediaDevices.prototype.getUserMedia;
  const nativeApplyConstraints = MediaStreamTrack.prototype.applyConstraints;
  const nativeGetConstraints = MediaStreamTrack.prototype.getConstraints;
  const nativeStop = MediaStreamTrack.prototype.stop;
  const nativeClone = MediaStreamTrack.prototype.clone;

  // Microphone tracks this page got from getUserMedia, and whether each one is processed.
  const live = new Map();
  let lastProcessedEnd = -Infinity;

  function keyValue(set, key) {
    if (!set || typeof set !== "object" || !(key in set)) {
      return undefined;
    }
    const value = set[key];
    if (typeof value === "boolean") {
      return value;
    }
    if (value && typeof value === "object") {
      if (typeof value.exact === "boolean") {
        return value.exact;
      }
      if (typeof value.ideal === "boolean") {
        return value.ideal;
      }
    }
    return undefined;
  }

  // Whether audio constraints ask for any processing. Firefox turns every unspecified one on.
  function wantsProcessing(audio) {
    if (!audio || typeof audio !== "object") {
      return true;
    }
    return KEYS.some((key) => {
      let value = keyValue(audio, key);
      if (value === undefined && Array.isArray(audio.advanced)) {
        for (const set of audio.advanced) {
          value = keyValue(set, key);
          if (value !== undefined) {
            break;
          }
        }
      }
      return value === undefined ? true : value;
    });
  }

  function withProcessing(audio) {
    const out = audio && typeof audio === "object" ? Object.assign({}, audio) : {};
    for (const key of KEYS) {
      out[key] = true;
    }
    if (Array.isArray(out.advanced)) {
      out.advanced = out.advanced.map((set) => {
        if (!set || typeof set !== "object") {
          return set;
        }
        const copy = Object.assign({}, set);
        for (const key of KEYS) {
          if (key in copy) {
            copy[key] = true;
          }
        }
        return copy;
      });
    }
    return out;
  }

  function forget(track) {
    const info = live.get(track);
    if (!info) {
      return;
    }
    live.delete(track);
    if (info.processed) {
      lastProcessedEnd = Date.now();
    }
  }

  function remember(track, processed) {
    if (!track || track.kind !== "audio" || live.has(track)) {
      return;
    }
    live.set(track, { processed });
    track.addEventListener("ended", () => forget(track), { once: true });
  }

  function prune() {
    for (const track of Array.from(live.keys())) {
      if (track.readyState !== "live") {
        forget(track);
      }
    }
  }

  function processingInUse(except) {
    prune();
    for (const [track, info] of live) {
      if (track !== except && info.processed) {
        return true;
      }
    }
    return Date.now() - lastProcessedEnd < RECENT_MS;
  }

  // Turn processing on for this page's unprocessed microphone tracks, so the device is never asked
  // for a mix of processed and unprocessed audio.
  function processRawTracks(except) {
    prune();
    const pending = [];
    for (const [track, info] of live) {
      if (track === except || info.processed) {
        continue;
      }
      info.processed = true;
      const current = nativeGetConstraints.call(track);
      pending.push(
        nativeApplyConstraints.call(track, withProcessing(current)).catch(() => {
          info.processed = false;
        })
      );
    }
    return Promise.all(pending);
  }

  async function getUserMedia(constraints) {
    if (!constraints || typeof constraints !== "object" || !constraints.audio) {
      return nativeGetUserMedia.call(this, constraints);
    }
    const processed = wantsProcessing(constraints.audio) || processingInUse(null);
    if (processed) {
      await processRawTracks(null);
      constraints = Object.assign({}, constraints, { audio: withProcessing(constraints.audio) });
    }
    const stream = await nativeGetUserMedia.call(this, constraints);
    for (const track of stream.getAudioTracks()) {
      remember(track, processed);
    }
    return stream;
  }
  MediaDevices.prototype.getUserMedia = getUserMedia;

  MediaStreamTrack.prototype.applyConstraints = async function applyConstraints(constraints) {
    const info = live.get(this);
    if (!info) {
      return nativeApplyConstraints.call(this, constraints);
    }
    const wanted = constraints === undefined || constraints === null || wantsProcessing(constraints);
    if (wanted || processingInUse(this)) {
      await processRawTracks(this);
      info.processed = true;
      return nativeApplyConstraints.call(this, withProcessing(constraints));
    }
    info.processed = false;
    return nativeApplyConstraints.call(this, constraints);
  };

  MediaStreamTrack.prototype.stop = function stop() {
    forget(this);
    return nativeStop.call(this);
  };

  MediaStreamTrack.prototype.clone = function clone() {
    const copy = nativeClone.call(this);
    const info = live.get(this);
    if (info) {
      remember(copy, info.processed);
    }
    return copy;
  };

  // Legacy callback APIs, routed through the same logic.
  for (const name of ["getUserMedia", "mozGetUserMedia"]) {
    if (window.Navigator && typeof Navigator.prototype[name] === "function") {
      Navigator.prototype[name] = function legacyGetUserMedia(constraints, onSuccess, onError) {
        getUserMedia
          .call(this.mediaDevices, constraints)
          .then(onSuccess, (error) => (typeof onError === "function" ? onError(error) : undefined));
      };
    }
  }
})();
