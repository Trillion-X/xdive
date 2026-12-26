import { Ear, type Sounds } from '../sound.ts';
import { RECORDINGS } from './recordings.ts';

export const brush: Sounds = {
  rub: ['brush-753284-12020', 'brush-753283-2220', 'brush-753283-21810'],
  touch: ['dry-brush-touch-1', 'dry-brush-touch-2', 'dry-brush-touch-3', 'dry-brush-touch-4'],
};
export const rubber: Sounds = { rub: ['rubber-486378'] };
/** Your hand on the sheet. */
export const hand: Sounds = { rub: ['hand-331989'] };
export const slides = ['paper-slides-in-1', 'paper-slides-in-2'];
export const goes = ['paper-goes-1', 'paper-goes-2'];

export const ear = new Ear(RECORDINGS);

declare global {
  interface Window {
    __xdiveInitialLoudness?: number;
  }
}

export function setLoudness(share: number): void {
  ear.setLoudness(share);
  void ear.load(brush, rubber, hand, { rub: [], touch: [...slides, ...goes] });
}

setLoudness(window.__xdiveInitialLoudness ?? 0);
