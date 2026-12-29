# "Take Me Out to the Ball Game" (Albert Von Tilzer, 1908, free) on a ballpark organ, computed: tone wheels, a turning
# speaker, the park's own echo. A real one is a synthesizer, too: nine sine waves for each key, mixed by drawbars.
import numpy as np
import wave
import sys

R = 44100
BPM = 172
Q = 60 / BPM
rng = np.random.default_rng(8)
N = {"C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11}
tune = "C42 C51|A41 G41 E41|G43|D43|C42 C51|A41 G41 E41|G46|.|A41 G#41 A41|E41 F41 G41|A42 F41|D43|A42 A41|A41 B41 C51|D51 B41 A41|G41 E41 D41|C42 C51|A41 G41 E41|G43|D42 D41|C42 D41|E41 F41 G41|A44|. A41 B41|C53|C53|C51 B41 A41|G41 F#41 G41|A43|B43|C55|."
chords = "C C G7 G7 C C G7 G7 A7 A7 Dm Dm D7 D7 G7 G7 C C G7 G7 C C7 F F F F#o C A7 D7 G7 C G7".split()
notes = []  # start in beats, length in beats, midi, what it is


def midi(name, octave):
    return 12 * (octave + 1) + N[name[0]] + ("#" in name)


beat = 0
for i, bar in enumerate(tune.split("|")):
    at = i * 3
    if bar.startswith(". "):
        at = i * 3 + 1
        bar = bar[2:]
    if bar != ".":
        for w in bar.split():
            sharp = "#" in w
            name = w[:2] if sharp else w[0]
            o, l = int(w[-2]), int(w[-1])
            notes.append((at, l - 0.16, midi(name, o) + 12, "tune"))
            at += l
kinds = {"": (0, 4, 7), "7": (0, 4, 7, 10), "m": (0, 3, 7), "o": (0, 3, 6, 9)}
for i, c in enumerate(chords):
    root = c[0] + ("#" if "#" in c else "")
    kind = c[len(root) :]
    r = midi(root, 3)
    bass = r - 12 if i % 2 == 0 else r - 12 + (7 if kind != "o" else 6) - (12 if r - 12 + 7 > 52 else 0)
    notes.append((i * 3, 0.9, bass, "bass"))
    tones = sorted(((r + k - 55) % 12) + 55 for k in kinds[kind])  # close to the middle, so the hand hardly moves
    for b in (1, 2):
        for t in tones:
            notes.append((i * 3 + b, 0.5, t, "hand"))
length = int(32 * 3 * Q * R)
tail = int(3 * R)
out = np.zeros(length + tail)
bars = {
    "tune": [8, 3, 8, 8, 2, 5, 1, 0, 2],
    "hand": [0, 0, 7, 5, 0, 3, 0, 0, 0],
    "bass": [8, 0, 6, 2, 0, 0, 0, 0, 0],
}  # nine drawbars
steps = [-12, 7, 0, 12, 19, 24, 28, 31, 36]
loud = {"tune": 0.30, "hand": 0.10, "bass": 0.34}
for at, l, m, kind in notes:
    a = int((at * Q + rng.normal(0, 0.004)) * R)
    a = max(a, 0)
    n = int(l * Q * R)
    r = int(0.03 * R)
    t = np.arange(n + r) / R
    s = np.zeros(n + r)
    for d, st in zip(bars[kind], steps):
        f = 440 * 2 ** ((m + st - 69) / 12)
        while f > 6000:
            f /= 2  # the highest wheels are used twice
        if d:
            s += 10 ** ((d - 8) * 3 / 20) * np.sin(2 * np.pi * f * t + (m * 7 + st) % 6)
    if kind == "tune":
        s += (
            1.1 * np.sin(2 * np.pi * 880 * 2 ** ((m - 69) / 12) * t) * np.exp(-t / 0.11)
        )  # the short bright knock of each new key
    e = np.minimum(1, t / 0.003)
    e[n:] *= np.linspace(1, 0, r)
    s *= e
    k = int(0.006 * R)
    s[:k] += rng.normal(0, 0.35, k) * np.linspace(1, 0, k)  # the click of a key
    if a + len(s) <= len(out):
        out[a : a + len(s)] += loud[kind] * s
out *= 1 - 0.24 * np.cos(
    2 * np.pi * np.arange(len(out)) / R / (12 * Q)
)  # the foot on the pedal, a swell every four bars
out += 0.0012 * rng.normal(0, 1, len(out))
out = np.tanh(1.1 * out / np.abs(out).max() * 1.6)  # valves


def low(x, hz):
    F = np.fft.rfft(x)
    f = np.fft.rfftfreq(len(x), 1 / R)
    return np.fft.irfft(F / (1 + (f / hz) ** 4) ** 0.5, len(x))


lo = low(out, 800)
hi = out - lo
t = np.arange(len(out)) / R


def turn(x, hz, ms, depth, phase):  # a speaker that turns: nearer and farther, louder and softer
    d = ms / 1000 * R * (0.5 + 0.5 * np.sin(2 * np.pi * hz * t + phase))
    i = np.arange(len(x)) - d
    return np.interp(i, np.arange(len(x)), x) * (1 - depth * (0.5 - 0.5 * np.sin(2 * np.pi * hz * t + phase)))


L = turn(hi, 6.6, 0.75, 0.45, 0) + turn(lo, 5.6, 0.35, 0.22, 0)
Rr = turn(hi, 6.6, 0.75, 0.45, 2.2) + turn(lo, 5.6, 0.35, 0.22, 1.9)


def park(x, seed):  # tin loudspeakers under a roof, and the stand across
    g = np.random.default_rng(seed)
    n = int(2.2 * R)
    h = g.normal(0, 1, n) * np.exp(-np.arange(n) / R * 3.1)
    h = low(h, 2600)
    h /= np.sqrt((h**2).sum())
    for ms, v in ((0, 2.4), (37 + seed, 0.7), (168 + seed * 3, 0.55), (331, 0.32)):
        h[int(ms / 1000 * R)] += v
    m = len(x) + n
    y = np.fft.irfft(np.fft.rfft(x, m) * np.fft.rfft(h, m), m)[: len(x)]
    F = np.fft.rfft(y)
    f = np.fft.rfftfreq(len(y), 1 / R)
    return np.fft.irfft(F * (f / (f + 110)) ** 2 / (1 + (f / 4600) ** 4) ** 0.5, len(y))


L, Rr = park(L, 3), park(Rr, 8)
mid, side = (L + Rr) / 2, (L - Rr) / 2 * 0.62
air = low(rng.normal(0, 1, len(L)), 700) * np.abs(mid).max() * 0.012
L, Rr = mid + side + air, mid - side + np.roll(air, 900)
# a loop: what rings past the end belongs over the beginning
two = np.stack([L, Rr])
loop = two[:, :length].copy()
loop[:, :tail] += two[:, length : length + tail]
loop *= 0.5 / np.abs(loop).max()
w = wave.open(sys.argv[1], "wb")
w.setnchannels(2)
w.setsampwidth(2)
w.setframerate(R)
w.writeframes((loop.T * 32767).astype("<i2").tobytes())
w.close()
print(round(length / R, 3), "s", len(notes), "notes")
