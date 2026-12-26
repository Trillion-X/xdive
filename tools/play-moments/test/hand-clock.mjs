// Time for a test: it only goes when it is told to.

/** `clock`, `wait` and `forget` as `openMoments` takes them. `go(ms)` does everything that comes due on the way. */
export function handClock(now = 1_798_000_000_000) {
  const timers = new Set();
  return {
    timers,
    clock: () => now,
    wait(job, ms) {
      const timer = { at: now + ms, job };
      timers.add(timer);
      return timer;
    },
    forget: (timer) => timers.delete(timer),
    go(ms) {
      for (const end = now + ms; ;) {
        const [next] = [...timers].filter((timer) => timer.at <= end).sort((one, other) => one.at - other.at);
        now = next ? Math.max(now, next.at) : end;
        if (!next) return;
        timers.delete(next);
        next.job();
      }
    },
  };
}
