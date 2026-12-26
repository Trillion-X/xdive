// tools/screens/show/screen-layer-host/sound.ts
//
// Each hand plays a little differently. When it rests, the paper is quiet.

type Recordings = Readonly<Record<string, string>>;
type Point = { x: number; y: number; at?: number; press?: number };
type Voice = { tape: AudioBufferSourceNode; tone: BiquadFilterNode; gain: AudioParam; pan: AudioParam };

/** What something sounds like: going over paper, and coming down on it. Names of recordings here, or `data:audio/` addresses. */
export interface Sounds {
  rub: readonly string[];
  touch?: readonly string[];
}

/** A hand this quick, in points per thousandth of a second, is as loud as it gets. */
const QUICK = 2.6;
/** Nothing new from the hand for so long, in seconds, and it stands still. */
const STILL = 0.04;
/** How it gets louder, how it goes quiet when the hand stands still, and how when it lifts, in seconds. Bristles leave the paper one after another. */
const SWELLS = 0.016;
const FADES = 0.011;
const LEAVES = 0.024;
/** Right on the screen, without a sheet: how loud it is there, and how bright. */
const BARE = { loud: 0.56, bright: 0.8 };
/** The end of a recording runs over into its beginning for so long, so a long line has no seam. */
const JOINS = 0.12;
/** After so long without a line the sound card can rest, in thousandths of a second. */
const RESTS = 15_000;

/** What a hand sounds like: how loud it is, from 0 to 1, how bright, in waves a second, and how fast the recording runs. A slow one is quieter
 * and hardly duller: a brush scratches also when it creeps, and one that gets dull sounds like somebody sighing. */
export function heard(speed: number, press = 0.5, width = 22): { loud: number; bright: number; pace: number } {
  const quick = Math.min(1, Math.max(0, speed) / QUICK);
  const wide = Math.min(2.5, Math.max(0.4, width / 22));
  return { loud: Math.min(1, quick ** 0.6 * (0.6 + 0.8 * press)), bright: (8000 + 9000 * quick) / wide ** 0.3, pace: (0.92 + 0.2 * quick) / wide ** 0.12 };
}

export class Ear {
  private context?: BaseAudioContext;
  private out?: GainNode;
  private unpacker?: OfflineAudioContext;
  private asked?: ReadonlyArray<Sounds | null>;
  private loudness = 0;
  private readonly kept = new Map<string, Promise<void>>();
  private readonly rubs = new Map<string, AudioBuffer>();
  private readonly touches = new Map<string, AudioBuffer>();
  private readonly beginnings = new Map<string, number>();
  private readonly next: Voice[] = [];
  private hand?: Point & { at: number; speed: number; width: number; pace: number; paper: boolean; voice?: Voice; sounds: Sounds };
  private lastRub = '';
  private lastTouch = '';
  private resting = 0;

  constructor(
    private readonly recordings: Recordings,
    private readonly open: () => BaseAudioContext = () => new AudioContext({ latencyHint: 'interactive' }),
  ) {}

  /** A brush can bring a recording along, but can never ask for one on the web. */
  readSounds(raw: unknown): Sounds | null {
    const names = (from: unknown) => (Array.isArray(from) ? from : [from]).filter((name): name is string =>
      typeof name === 'string' && (Object.hasOwn(this.recordings, name) || name.startsWith('data:audio/')));
    const row = (raw ?? {}) as Record<string, unknown>;
    const [rub, touch] = [names(row.rub), names(row.touch)];
    return rub.length + touch.length ? { rub, touch } : null;
  }

  setLoudness(share: number): void {
    this.loudness = Math.min(1, Math.max(0, Number(share) || 0));
    if (!this.out || !this.context) {
      // The pen was out before anybody wanted to hear it.
      if (this.asked) void this.ready(...this.asked);
      return;
    }
    // Keep following the hand during a call. It may still be drawing when the call ends.
    try {
      this.out.gain.setTargetAtTime(this.loudness, this.context.currentTime, 0.004);
      if (this.loudness && this.hand && !this.hand.voice) void this.ready(this.hand.sounds);
    } catch {
      this.out.disconnect();
    }
  }

  /** Unpack recordings, without the sound card: opening it pulls headphones over to this Mac that are playing on a phone. */
  async load(...all: ReadonlyArray<Sounds | null>): Promise<void> {
    if (!this.loudness) return;
    await Promise.all(all.flatMap((sounds) => [
      ...(sounds?.rub ?? []).map((name) => this.unpack(name, true)),
      ...(sounds?.touch ?? []).map((name) => this.unpack(name, false)),
    ]));
  }

  /** The pen is out: open the sound card and wire everything before it comes down. */
  async ready(...all: ReadonlyArray<Sounds | null>): Promise<void> {
    this.asked = all;
    if (!this.loudness) return;
    try {
      if (this.context?.state === 'closed') {
        this.next.length = 0;
        this.context = this.out = undefined;
        if (this.hand) this.hand.voice = undefined;
      }
      if (!this.context) {
        const context = this.open();
        const out = context.createGain();
        out.gain.value = this.loudness;
        out.connect(context.destination);
        this.context = context;
        this.out = out;
      }
      this.wake();
      this.prepare();
      await this.load(...all);
      if (this.hand && !this.hand.voice) this.startRub();
      if (!this.hand) this.restLater();
    } catch {
      // Drawing works even when the sound card doesn't.
    }
  }

  down(sounds: Sounds | null, point: Point & { width?: number; paper?: boolean }): void {
    this.lift();
    if (!sounds) return;
    const { x, y, at = 0, press = 0.5, width = 22, paper = true } = point;
    this.hand = { sounds, x, y, at, press, width, paper, speed: 0, pace: 0.97 + Math.random() * 0.06 };
    if (this.context?.state === 'closed') void this.ready(sounds);
    if (!this.loudness || !this.context) return;
    this.wake();
    if (sounds.touch?.length) this.once(sounds.touch, { x, loud: 0.5 + press * 0.6, paper });
    this.startRub();
  }

  private startRub(): void {
    const hand = this.hand;
    if (!hand || !this.loudness) return;
    hand.voice = this.play(hand.sounds.rub, true, hand.x, 0, hand.paper, hand.pace);
  }

  /** Follow the whole path, including a turn back between two frames. */
  move(way: readonly Point[]): void {
    const { hand, context } = this;
    if (!hand) return;
    if (context?.state === 'closed') void this.ready(hand.sounds);
    let long = 0;
    const began = hand.at;
    for (const { x, y, at, press } of way) {
      long += Math.hypot(x - hand.x, y - hand.y);
      Object.assign(hand, { x, y, at: Math.max(at ?? hand.at, hand.at), press: press ?? hand.press });
    }
    if (!long || !context || !hand.voice) return;
    if (this.loudness && context.state === 'suspended') this.wake();
    const time = Math.max(1, hand.at - began);
    hand.speed += (long / time - hand.speed) * (1 - Math.exp(-time / 22));
    const { loud, bright, pace } = heard(hand.speed, hand.press, hand.width);
    const now = context.currentTime;
    const { gain, tape, tone, pan } = hand.voice;
    try {
      gain.cancelScheduledValues(now);
      gain.setTargetAtTime(loud * (hand.paper ? 1 : BARE.loud), now, SWELLS);
      // The next move takes this back. Without one the hand stands still.
      gain.setTargetAtTime(0, now + STILL, FADES);
      tone.frequency.setTargetAtTime(bright * (hand.paper ? 1 : BARE.bright), now, SWELLS);
      tape.playbackRate.setTargetAtTime(hand.pace * pace, now, 0.05);
      pan.setTargetAtTime(this.from(hand.x), now, 0.03);
    } catch {
      this.lift();
    }
  }

  putAway(): void {
    this.asked = undefined;
    this.lift();
  }

  lift(): void {
    const { hand, context } = this;
    this.hand = undefined;
    if (!hand || !context) return;
    if (hand.voice) {
      const now = context.currentTime;
      try {
        hand.voice.gain.cancelScheduledValues(now);
        hand.voice.gain.setTargetAtTime(0, now, LEAVES);
        hand.voice.tape.stop(now + LEAVES * 8);
      } catch {
        hand.voice.tape.disconnect();
      }
    }
    this.restLater();
  }

  once(names: readonly string[], { x, loud = 1, paper = true }: { x?: number; loud?: number; paper?: boolean } = {}): void {
    if (!this.loudness || !this.context) return;
    this.wake();
    this.play(names, false, x, loud, paper);
    if (!this.hand) this.restLater();
  }

  private from(x: number): number {
    return Math.max(-0.6, Math.min(0.6, (x / Math.max(1, innerWidth) - 0.5) * 1.2));
  }

  /** A source plays only once. Keep the next two strokes ready. */
  private prepare(): void {
    const context = this.context!;
    while (this.next.length < 4) {
      const tape = context.createBufferSource();
      const tone = context.createBiquadFilter();
      const swell = context.createGain();
      const side = context.createStereoPanner();
      tone.Q.value = -3;
      tape.connect(tone).connect(swell).connect(side).connect(this.out!);
      this.next.push({ tape, tone, gain: swell.gain, pan: side.pan });
    }
  }

  private play(names: readonly string[], loop: boolean, x: number | undefined, loud: number, paper: boolean, pace = 1): Voice | undefined {
    const ready = loop ? this.rubs : this.touches;
    const there = names.filter((name) => ready.has(name));
    const others = there.filter((name) => name !== (loop ? this.lastRub : this.lastTouch));
    const name = (others.length ? others : there)[Math.floor(Math.random() * (others.length || there.length))];
    if (!name) return;
    const voice = this.next.pop();
    if (!voice) return;
    window.setTimeout(() => {
      try { this.prepare(); } catch { /* Keep drawing. */ }
    }, 0);
    try {
      if (loop) this.lastRub = name;
      else this.lastTouch = name;
      const take = ready.get(name)!;
      const { tape, tone, gain, pan } = voice;
      tape.buffer = take;
      tape.loop = loop;
      tone.frequency.value = loop ? 8000 : paper ? 20000 : 20000 * BARE.bright;
      pan.value = x === undefined ? 0 : this.from(x);
      gain.value = loud * (paper ? 1 : BARE.loud);
      const now = this.context!.currentTime;
      tape.playbackRate.value = loop ? pace : 0.95 + Math.random() * 0.1;
      if (!loop && x !== undefined) gain.setTargetAtTime(0, now + STILL, FADES);
      tape.start(now, loop ? Math.random() * take.duration : this.beginnings.get(name) ?? 0);
      return voice;
    } catch {
      return;
    }
  }

  private wake(): void {
    window.clearTimeout(this.resting);
    const context = this.context;
    if (context instanceof AudioContext && context.state === 'suspended') void context.resume().catch(() => undefined);
  }

  private restLater(): void {
    window.clearTimeout(this.resting);
    const { context } = this;
    if (context instanceof AudioContext) this.resting = window.setTimeout(() => void context.suspend().catch(() => undefined), RESTS);
  }

  private unpack(name: string, loop: boolean): Promise<void> {
    const key = loop ? 'rub:' + name : 'once:' + name;
    let take = this.kept.get(key);
    if (!take) {
      take = this.decode(name, loop);
      this.kept.set(key, take);
    }
    return take;
  }

  private async decode(name: string, loop: boolean): Promise<void> {
    try {
      const address = this.recordings[name] ?? name;
      if (!address.startsWith('data:audio/')) return;
      const comma = address.indexOf(',');
      const payload = address.slice(comma + 1);
      const letters = address.slice(0, comma).endsWith(';base64') ? atob(payload)
        : payload.replace(/%([0-9a-f]{2})/gi, (_, byte) => String.fromCharCode(parseInt(byte, 16)));
      const bytes = Uint8Array.from(letters, (letter) => letter.charCodeAt(0));
      this.unpacker ??= new OfflineAudioContext(1, 1, 48000);
      const take = await this.unpacker.decodeAudioData(bytes.buffer);
      if (loop) {
        this.rubs.set(name, joined(take));
      } else {
        // Some players leave a little silence at the front of an MP3.
        const start = take.getChannelData(0).findIndex((sample) => Math.abs(sample) > 0.0005);
        this.beginnings.set(name, Math.max(0, start / take.sampleRate - 0.001));
        this.touches.set(name, take);
      }
    } catch {
      // A broken recording stays quiet.
    }
  }
}

/** The recording without its first and last moment (a packed one begins and ends with nothing), its end run over into its beginning. */
function joined(take: AudioBuffer): AudioBuffer {
  const { sampleRate, numberOfChannels } = take;
  const [skip, over] = [Math.round(0.05 * sampleRate), Math.round(JOINS * sampleRate)];
  const length = take.length - skip * 2 - over;
  if (length < over * 2) return take;
  const round = new AudioBuffer({ numberOfChannels, length, sampleRate });
  for (let channel = 0; channel < numberOfChannels; channel += 1) {
    const from = take.getChannelData(channel);
    const to = round.getChannelData(channel);
    to.set(from.subarray(skip, skip + length));
    for (let at = 0; at < over; at += 1) {
      const share = (at / over) * (Math.PI / 2);
      to[at] = from[skip + at]! * Math.sin(share) + from[skip + length + at]! * Math.cos(share);
    }
  }
  return round;
}
