// tools/screens/show/screen-layer-host/steps.ts

/** One thing you did, and how it is taken back. */
export interface Step {
  again: () => void;
  back: () => void;
}

/** What you did here, in order. Taking a step back never cuts anything out of the list of lines: that is a change like any other. */
export class Steps {
  private done: Step[] = [];
  private undone: Step[] = [];

  get canGoBack(): boolean {
    return this.done.length > 0;
  }

  remember(step: Step): void {
    this.done.push(step);
    this.undone = [];
  }

  take(step: Step): void {
    this.remember(step);
    step.again();
  }

  /** Put this drawing back even if another step came after it. */
  restore(step: Step): void {
    const index = this.done.indexOf(step);
    if (index < 0) return;
    this.done.splice(index,1);
    this.undone.push(step);
    step.back();
  }

  /** `before`: what is taken back when nothing is left from this time. */
  back(before?: Step): boolean {
    if (before && !this.canGoBack) this.done.push(before);
    return this.move(this.done, this.undone, 'back');
  }

  again(): boolean {
    return this.move(this.undone, this.done, 'again');
  }

  private move(from: Step[], to: Step[], way: keyof Step): boolean {
    const step = from.pop();
    if (!step) return false;
    to.push(step);
    step[way]();
    return true;
  }
}
