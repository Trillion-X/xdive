// A video that plays a part of its file (`with.cut`), at its speed, and is heard. The app plays its sound, like every
// sound, so the picture follows the sound: it starts with it, and from then on goes by the clock the sound started on.
// See "A video is heard" in HOW-THE-PARTS-TALK.md.

/** A moment waits this long at most for a picture and its sound, so that neither starts without the other. */
export const READY_MS = 2000;
/** Off by more than this many seconds, the picture is put there. Under it, it plays a hair faster or slower until it fits. */
const JUMP = 0.12;
const NEAR = 0.012;
/** A part this much longer than the time it is there for does not go round. */
const SLACK = 40;

/** From where to where the part goes, in seconds, of a file `long` seconds. */
export function bounds(cut, long) {
  const from = Math.min(Math.max(0, (cut?.[0] ?? 0) / 1000), long);
  return [from, Math.max(from, Math.min(long, cut?.[1] > 0 ? cut[1] / 1000 : long))];
}

/** Where in the file it is after `ms` at `speed`. `round`: after the end of the part it begins again, else it stays there. */
export function placeAt(ms, { cut, long, speed = 1, round = false }) {
  const [from, to] = bounds(cut, long);
  const gone = (Math.max(0, ms) / 1000) * speed;
  return round && to > from ? from + (gone % (to - from)) : Math.min(from + gone, to);
}

/** Does this thing need any of this? A video with none of it plays as it always did. */
export const needsPart = (thing, voice) => !!voice || !!thing.with.cut || (thing.with.speed ?? 1) !== 1;

/**
 * The part a thing plays. It stays with the thing, so a card that is made anew goes on where the old one was.
 * `time`: the clock sounds start on, in ms. `hand`: a film is made, and its maker puts each picture where it belongs.
 */
export function openPart(thing, { time, hand }) {
  const part = {
    video: null,
    /** When its sound began, on `time`. Null: it has none, or none yet, and goes by the age of the thing. */
    began: null,
    waits: true,
    /** How long the last jump took, in seconds of the file: the next one aims that much further on. */
    lead: 0,
    get speed() { return thing.with.speed ?? 1; },
    /** How long one round of it is on the screen, in ms. */
    get long() {
      const [from, to] = bounds(thing.with.cut, part.video.duration);
      return ((to - from) * 1000) / (part.speed || 1);
    },
    get round() { return thing.for === 'stay' || thing.for > part.long + SLACK; },
    /** Where in the file it is, `ms` after it began. A hair past the start of a frame, so it is that frame and not the one before. */
    at(ms) {
      const there = placeAt(ms, { cut: thing.with.cut, long: part.video.duration, speed: part.speed, round: part.round });
      return Math.min(there + 0.002, part.video.duration - 0.005);
    },
    take(video) {
      part.video = video;
      video.loop = false;
      video.momentPart = part;
      video.born = thing.born;
      video.follow = part.follow;
    },
    /** `age`: how long the thing is there, by the moment's clock. */
    follow(age) {
      const video = part.video;
      if (hand || part.waits || !video.duration) return;
      const gone = part.began === null ? age : time() - part.began;
      const [from, to] = bounds(thing.with.cut, video.duration);
      const over = !part.speed || (!part.round && (gone / 1000) * part.speed >= to - from);
      // A jump on its way lands first: asking again would only start it anew, on every frame, and it would never get there.
      if (video.seeking) return;
      const want = part.at(gone);
      const off = want - video.currentTime;
      if (over) {
        if (!video.paused) video.pause();
        if (Math.abs(off) > NEAR) video.currentTime = want;
        return;
      }
      if (Math.abs(off) > JUMP) {
        const asked = time();
        video.addEventListener('seeked', () => { part.lead = Math.min(0.5, ((time() - asked) / 1000) * part.speed); }, { once: true });
        video.currentTime = part.at(gone + (part.lead * 1000) / part.speed);
      }
      const rate = part.speed * (Math.abs(off) > NEAR && Math.abs(off) <= JUMP ? 1 + Math.max(-0.08, Math.min(0.08, off)) : 1);
      const fits = Math.min(16, Math.max(0.0625, rate));
      if (video.playbackRate !== fits) video.playbackRate = fits;
      if (video.paused) video.play()?.catch(() => {});
    },
    /** Resolves when the first picture of the part can be drawn. */
    ready() {
      const video = part.video;
      return new Promise((done) => {
        const go = () => {
          video.addEventListener('seeked', done, { once: true });
          video.addEventListener('error', done, { once: true });
          const from = bounds(thing.with.cut, video.duration)[0];
          // A seek to where it is already never says it is there.
          if (from === 0 && video.currentTime === 0) video.readyState >= 2 ? done() : video.addEventListener('loadeddata', done, { once: true });
          else video.currentTime = part.at(0);
        };
        video.readyState >= 1 ? go() : video.addEventListener('loadedmetadata', go, { once: true });
      });
    },
  };
  return part;
}
