// Which recording of a sound plays, so that no host has to know the pieces. Never the same one twice in a row.
import { chance } from '../show/motion.mjs';

/** `rows`: the joined rows. Gives `({kind, name}) → {file, starts_ms, ms}`; `ms` is one round of what goes round. */
export function openTakes(rows, seed = 1) {
  const heard = new Map();
  return ({ kind = 'sound', name }) => {
    const takes = rows[`${kind}s`]?.[name]?.takes;
    if (!takes?.length) return {};
    const times = heard.get(name) ?? Math.floor(chance(seed, name) * takes.length);
    heard.set(name, times + 1);
    const { file, starts_ms = 0, ms } = takes[times % takes.length];
    return { file, starts_ms, ...(ms && { ms }) };
  };
}
