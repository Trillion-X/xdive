/** Where each hand is and what it presses, as shares of the screen, so that no hand has to see the picture. */
export const HANDS = {
  'sea-pong': { a: (t) => ({ at: [0.08, 0.5 + 0.38 * Math.sin(t / 700)] }), b: (t) => ({ at: [0.92, 0.5 + 0.3 * Math.sin(t / 1900 + 2)] }) },
  tug: { a: () => ({ press: [0.09, 0.55], every: 520 }), b: () => ({ press: [0.91, 0.55], every: 260 }) },
  'penalty-dock': { a: (t) => ({ at: [0.5 + 0.3 * Math.sin(t / 800), 0.9] }), b: () => ({ press: [0.5, 0.3], every: 2600 }) },
};
