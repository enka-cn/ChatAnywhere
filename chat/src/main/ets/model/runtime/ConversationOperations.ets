/** 会话变更等当前生成收尾，生成期间固定会话和分支。 */
export class ConversationOperations {
  private turn: Promise<void> | null = null;
  private navigation: Promise<void> = Promise.resolve();
  private pendingNavigation: number = 0;

  isBusy(): boolean {
    return this.turn !== null || this.pendingNavigation > 0;
  }

  async runTurn(action: () => Promise<void>): Promise<void> {
    if (this.isBusy()) {
      return;
    }
    const running = Promise.resolve().then(action);
    this.turn = running;
    try {
      await running;
    } finally {
      this.turn = null;
    }
  }

  async navigate<T>(stop: () => void, action: () => Promise<T>, stopCurrent: boolean = true): Promise<T> {
    this.pendingNavigation += 1;
    const active = stopCurrent ? this.turn : null;
    const next = this.navigation.then(async (): Promise<T> => {
      if (active !== null) {
        await active.catch(() => {});
      }
      return await action();
    });
    this.navigation = next.then(() => {}, () => {});
    try {
      if (active !== null) {
        stop();
      }
      return await next;
    } finally {
      this.pendingNavigation -= 1;
    }
  }
}
