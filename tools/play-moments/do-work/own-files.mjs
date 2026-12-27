// A person's own pictures, sounds and videos: copied into one folder, each under the fingerprint of its bytes. What a file is
// is read in the file, never believed from its name.
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import path from 'node:path';

const MB = 1024 * 1024;
/** How big each may be, and how its file begins, by the ending it gets. A browser and the Mac can play all of these. */
const KINDS = {
  picture: { most: 10 * MB, starts: { png: /^\x89PNG/, jpg: /^\xff\xd8\xff/, gif: /^GIF8/, webp: /^RIFF.{4}WEBP/s } },
  sound: { most: 20 * MB, starts: { wav: /^RIFF.{4}WAVE/s, mp3: /^(ID3|\xff[\xf2\xf3\xfa\xfb])/, m4a: /^.{4}ftypM4[AB]/s, aiff: /^FORM.{4}AIF/s, flac: /^fLaC/ } },
  video: { most: 50 * MB, starts: { mov: /^.{4}ftypqt/s, mp4: /^.{4}ftyp/s } },
};

/** How long a sound is. The Mac itself reads it, so one that it can't play is found out here. */
function lengthOf(file) {
  try {
    const said = execFileSync('/usr/bin/afinfo', [file], { encoding: 'utf8', timeout: 5000, stdio: ['ignore', 'pipe', 'ignore'] });
    return Math.round(1000 * Number(/estimated duration: ([\d.]+)/.exec(said)[1]));
  } catch {
    throw new Error('This Mac can’t play that sound.');
  }
}

/** A video is heard: its sound is written beside it, as a file every player starts on the instant. None: it is silent. */
function heardBeside(video) {
  const wav = video.replace(/\.\w+$/, '.wav');
  try {
    if (!existsSync(wav)) execFileSync('/usr/bin/afconvert', ['-f', 'WAVE', '-d', 'LEI16@48000', video, wav], { timeout: 30000, stdio: 'ignore' });
    return { heard: `own/${path.basename(wav)}`, ms: lengthOf(wav) };
  } catch {
    return {};
  }
}

/** `my_dog-final.png` as a person would say it. */
function inWords(file) {
  const words = path.basename(file, path.extname(file)).replace(/[\s_.-]+/g, ' ').trim();
  return words.charAt(0).toUpperCase() + words.slice(1);
}

export function openOwnFiles(folder) {
  return {
    folder,
    /** Copies a file in, and gives what the keeper's `moment:piece` takes. Throws with words for the person. */
    take(from, name) {
      if (typeof from !== 'string' || !path.isAbsolute(from) || !statSync(from, { throwIfNoEntry: false })?.isFile()) throw new Error('There is no such file.');
      const { size } = statSync(from);
      if (size > KINDS.video.most) throw new Error(`That is ${Math.round(size / MB)} MB. ${KINDS.video.most / MB} MB is the most.`);
      const bytes = readFileSync(from);
      const start = bytes.toString('latin1', 0, 16);
      for (const [kind, { most, starts }] of Object.entries(KINDS)) {
        const ending = Object.keys(starts).find((one) => starts[one].test(start));
        if (!ending) continue;
        if (size > most) throw new Error(`That is ${Math.round(size / MB)} MB. A ${kind} may be ${most / MB} MB at most.`);
        const kept = `${createHash('sha256').update(bytes).digest('hex').slice(0, 24)}.${ending}`;
        const to = path.join(folder, kept);
        const more = kind === 'sound' ? { ms: lengthOf(from) } : {};
        if (!existsSync(to)) {
          mkdirSync(folder, { recursive: true });
          writeFileSync(to, bytes);
        }
        return { kind, name: name || inWords(from), file: `own/${kept}`, ...more, ...(kind === 'video' && heardBeside(to)) };
      }
      throw new Error('That is no picture, sound or video I know. PNG, JPEG, GIF, WebP, WAV, MP3, M4A, AIFF, FLAC, MP4 and MOV work.');
    },
    /** Where `own/…` lies. Null when it is none of these. */
    at(file) {
      const [, name] = /^own\/([0-9a-f]{24}\.[a-z0-9]{3,4})$/.exec(file) ?? [];
      return name ? path.join(folder, name) : null;
    },
  };
}
