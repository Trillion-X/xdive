// A made-up line between computers, with a clock that only goes when it is told to. The same seed gives the same line.
import { chance } from '../show/motion.mjs';

/**
 * `late`: milliseconds one way. `uneven`: up to so many more. `lost`, `twice`: shares of the messages of the fast lane.
 * The sure lane loses nothing and stays in order, as the real one. `breaks`: [[from, till]], when nothing gets through:
 * the sure lane keeps it for later.
 */
export function openLine({ late = 80, uneven = 0, lost = 0, twice = 0, breaks = [], seed = 1 } = {}) {
  const way = [];
  const sent = {};             // `name lane` -> bytes
  const seconds = {};          // `name` -> bytes in each second
  let [now, count, sure] = [0, 0, {}];
  const luck = (what) => chance(seed * 1000 + count, what);
  const broken = (at) => breaks.find(([from, till]) => at >= from && at < till);
  const line = {
    longest: 0,
    sent,
    seconds,
    get now() { return now; },
    clock: () => now,
    breaks,
    /** `deliver(message)` is called when it arrives. */
    send(message, lane, name, deliver) {
      count += 1;
      const text = JSON.stringify(message);
      const size = new TextEncoder().encode(text).length;
      line.longest = Math.max(line.longest, size);
      sent[`${name} ${lane}`] = (sent[`${name} ${lane}`] ?? 0) + size;
      const second = Math.floor(now / 1000);
      (seconds[name] ??= [])[second] = (seconds[name][second] ?? 0) + size;
      const put = (at) => way.push({ at, order: count, text, deliver });
      const at = now + late + luck('late') ** 2 * uneven;
      if (lane === 'control') {
        const free = broken(now)?.[1];
        // In order: never before the one that was sent earlier.
        sure[name] = Math.max(sure[name] ?? 0, free === undefined ? at : free + late);
        return put(sure[name]);
      }
      if (broken(now) || luck('lost') < lost) return;
      put(at);
      if (luck('twice') < twice) put(at + luck('again') * 60);
    },
    /** Time passes, and what is due arrives. */
    go(ms) {
      const till = now + ms;
      for (;;) {
        way.sort((one, other) => one.at - other.at || one.order - other.order);
        if (!way.length || way[0].at > till) break;
        const { at, text, deliver } = way.shift();
        now = Math.max(now, at);
        deliver(JSON.parse(text));
      }
      now = till;
    },
  };
  return line;
}
