// tools/screens/show/screen-layer-host/steps.ts

/** One thing you did, and how it is taken back. */
export interface Step {
  again: () => void;
  back: () => void;
}

export type StepCommand = 'remember' | 'restore' | 'back' | 'again';
export type StepResult = 'back' | 'again' | 'forget';

/** What you did here, in order. Taking a step back never cuts anything out of the list of lines: that is a change like any other. */
export class Steps {
  private done: Step[] = [];
  private undone: Step[] = [];
  private keys = new Map<number, Step>();
  private next = 0;
  private there = { back:false, again:false };
  constructor(private send?: (command: StepCommand, key?: number) => void) {}

  sync(back: boolean, again: boolean): void { this.there = { back, again } }

  run(key: number, result: StepResult): void {
    if (result === 'forget') this.keys.delete(key);
    else this.keys.get(key)?.[result]();
  }

  private key(step: Step): number {
    const key = ++this.next;
    this.keys.set(key,step);
    return key;
  }

  get canGoBack(): boolean {
    return this.send ? this.there.back : this.done.length > 0;
  }

  get canGoAgain(): boolean {
    return this.send ? this.there.again : this.undone.length > 0;
  }

  remember(step: Step): void {
    if (this.send) {
      this.send('remember',this.key(step));
      return;
    }
    this.done.push(step);
    this.undone = [];
  }

  take(step: Step): void {
    this.remember(step);
    step.again();
  }

  /** Put this drawing back even if another step came after it. */
  restore(step: Step): void {
    if (this.send) {
      const key = [...this.keys].find(([,one]) => one === step)?.[0];
      if (key !== undefined) this.send('restore',key);
      return;
    }
    const index = this.done.indexOf(step);
    if (index < 0) return;
    this.done.splice(index,1);
    this.undone.push(step);
    step.back();
  }

  /** `before`: what is taken back when nothing is left from this time. */
  back(before?: Step): boolean {
    if (this.send) {
      this.send('back',before && this.key(before));
      return this.canGoBack || !!before;
    }
    if (before && !this.canGoBack) this.done.push(before);
    return this.move(this.done, this.undone, 'back');
  }

  again(): boolean {
    if (this.send) {
      this.send('again');
      return this.canGoAgain;
    }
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
