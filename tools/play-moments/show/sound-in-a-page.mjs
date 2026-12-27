// Plays the player's sounds in a plain browser. An app that has its own sound does this itself.

const MOST = 6;
const HUSH = 0.025;
/** A one-off that takes longer than this to arrive is left out: a late bonk is worse than none. */
const LATE = 0.4;
const SLEEP_AFTER = 4000;

/** `address(command)` says where the take's file is; `bytes(address)` gets it. */
export function openSound({
  address = (command) => command.file,
  bytes = (at) => fetch(at).then((answer) => (answer.ok ? answer.arrayBuffer() : Promise.reject(new Error(`${answer.status} ${at}`)))),
  context = new AudioContext(),
  speech = globalThis.speechSynthesis,
} = {}) {
  // Everything goes through one limiter, so six things at once are loud but never harsh.
  const master = context.createGain();
  const limiter = context.createDynamicsCompressor();
  for (const [name, value] of Object.entries({ threshold: -8, knee: 3, ratio: 20, attack: 0.002, release: 0.14 })) limiter[name].value = value;
  // The browser's own compressor turns everything up after it has squeezed. This takes that back.
  const trim = context.createGain();
  trim.gain.value = 0.7;
  master.connect(limiter).connect(trim).connect(context.destination);

  const voices = new Map(); // piece -> what plays for it
  const kept = new Map();   // address -> the decoded sound
  let count = 0;
  let sleeping = null;

  function decoded(at) {
    if (!kept.has(at)) {
      const job = Promise.resolve(bytes(at)).then((data) => context.decodeAudioData(data));
      job.catch(() => kept.delete(at));
      kept.set(at, job);
    }
    return kept.get(at);
  }

  function rest() {
    clearTimeout(sleeping);
    if (voices.size) return;
    sleeping = setTimeout(() => { if (!voices.size) context.suspend?.(); }, SLEEP_AFTER);
    sleeping.unref?.();
  }

  function end(key) {
    const voice = voices.get(key);
    if (!voice) return;
    voices.delete(key);
    if (voice.source) {
      const now = context.currentTime;
      voice.gain.gain.cancelScheduledValues?.(now);
      voice.gain.gain.setValueAtTime(voice.gain.gain.value, now);
      voice.gain.gain.linearRampToValueAtTime(0, now + HUSH);
      voice.source.stop(now + HUSH + 0.004);
    }
    rest();
  }

  /** Room for one more: the oldest one-off goes first, a loop only when there is nothing else. */
  function makeRoom() {
    while (voices.size >= MOST) {
      const all = [...voices].sort(([, a], [, b]) => a.loop - b.loop || a.order - b.order);
      end(all[0][0]);
    }
  }

  async function sound(command) {
    if (!command.file) return;
    const key = command.piece ?? `extra-${count}`;
    end(key);
    makeRoom();
    clearTimeout(sleeping);
    context.resume?.();
    const voice = { loop: !!command.loop, order: (count += 1), source: null, gain: null };
    voices.set(key, voice);
    const asked = context.currentTime;
    let buffer;
    try {
      buffer = await decoded(address(command));
    } catch (error) {
      console.warn(`moments: no sound ${command.name}: ${error.message ?? error}`);
      if (voices.get(key) === voice) voices.delete(key);
      return rest();
    }
    // Hushed, or replaced, while it was on its way.
    if (voices.get(key) !== voice) return;
    if (!voice.loop && context.currentTime - asked > LATE) { voices.delete(key); return rest(); }
    // A part of the file (`cut`) says itself where it begins and ends. Else it is the take.
    const part = command.cut;
    const source = context.createBufferSource();
    const gain = context.createGain();
    source.buffer = buffer;
    source.loop = voice.loop;
    // A round is as long as the take says, not as long as its file, which may end in silence.
    const begins = part ? Math.min(part[0] / 1000, buffer.duration) : 0;
    const ends = part?.[1] > 0 ? Math.min(part[1] / 1000, buffer.duration) : command.ms ? command.ms / 1000 : buffer.duration;
    if (voice.loop && (part || command.ms)) Object.assign(source, { loopStart: begins, loopEnd: ends });
    source.playbackRate.value = command.speed || 1;
    gain.gain.value = command.loud ?? 1;
    source.connect(gain).connect(master);
    source.onended = () => { if (voices.get(key) === voice) { voices.delete(key); rest(); } };
    Object.assign(voice, { source, gain });
    // A take is started at its hit, so the hit is heard when the thing is seen to hit.
    if (part) source.start(0, begins, ...(voice.loop ? [] : [Math.max(0, ends - begins)]));
    else source.start(0, voice.loop ? 0 : Math.max(0, (command.starts_ms ?? 0) - 10) / 1000);
    // How long until it is heard, for a picture that goes along.
    return (context.outputLatency || context.baseLatency || 0) * 1000;
  }

  function hush(command = {}) {
    if (command.piece !== undefined && command.piece !== null) return end(command.piece);
    for (const key of [...voices.keys()]) end(key);
    speech?.cancel();
  }

  return {
    sound,
    hush,
    /** The file is decoded, so the sound can start the moment it is asked for. */
    ready: (command) => (command.file ? decoded(address(command)).then(() => context.resume?.()).catch(() => {}) : Promise.resolve()),
    say({ words, voice, loud = 1 }) {
      if (!speech) return;
      const said = new SpeechSynthesisUtterance(words);
      said.volume = loud;
      said.voice = speech.getVoices().find((v) => v.name === voice) ?? null;
      speech.speak(said);
    },
    loud(value) { master.gain.value = Math.min(1, Math.max(0, value)); },
    get playing() { return voices.size; },
    close() {
      hush();
      clearTimeout(sleeping);
      context.close?.();
    },
  };
}
