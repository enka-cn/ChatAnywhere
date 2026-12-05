import { ConversationNode } from '@app/core_model';
import { ModelProfile } from '@app/core_protocol';
import { AttachmentRef } from '../ChatRuntimeApi';
import { RuntimeHost, setRuntimeError } from './RuntimeTypes';
import { SessionController } from './SessionController';
import { SettingsController } from './SettingsController';
import { StreamTurnExecutor } from './StreamTurnExecutor';

const NO_KEY_HINT: string = '还没有配置模型密钥，请到「设置」里填写后再聊';

/** 编排提问、重新生成和整理记忆。会话操作由 ChatRuntime 串行调度。 */
export class TurnCoordinator {
  private host: RuntimeHost;
  private sessions: SessionController;
  private settings: SettingsController;
  private turn: StreamTurnExecutor;

  constructor(host: RuntimeHost, sessions: SessionController, settings: SettingsController, turn: StreamTurnExecutor) {
    this.host = host;
    this.sessions = sessions;
    this.settings = settings;
    this.turn = turn;
  }

  private async guardProfile(): Promise<ModelProfile | null> {
    const profile = await this.settings.ensureProfile();
    const snapshot = this.host.snapshot();
    const hasKey = snapshot.hasApiKey;
    if (profile !== null && !hasKey) {
      setRuntimeError(snapshot, NO_KEY_HINT);
    }
    if (!hasKey || profile === null) {
      this.host.notifyNow();
      return null;
    }
    return this.turn.isStopped() ? null : profile;
  }

  private async generate(errorPrefix: string,
    action: (profile: ModelProfile, sessionId: string) => Promise<void>): Promise<void> {
    const snapshot = this.host.snapshot();
    setRuntimeError(snapshot, '');
    try {
      if (snapshot.historyError.length > 0) {
        return;
      }
      const profile = await this.guardProfile();
      if (profile === null) {
        return;
      }
      snapshot.noticeMessage = '';
      snapshot.searchTrace = [];
      snapshot.sources = [];
      snapshot.generating = true;
      this.host.notifyNow();
      await action(profile, this.sessions.currentSessionId());
    } catch (e) {
      setRuntimeError(snapshot, `${errorPrefix}：${(e as Error).message}`, snapshot.errorCode, false,
        snapshot.attachmentNodeId, snapshot.attachmentItemId);
    } finally {
      snapshot.streaming = false;
      snapshot.generating = false;
      snapshot.streamingText = '';
      snapshot.streamingReasoning = '';
      await this.sessions.refreshNodes(true);
    }
  }

  async send(text: string, attachments?: AttachmentRef[], onSaved?: () => void): Promise<void> {
    const content = text.trim();
    if (content.length === 0 && (attachments === undefined || attachments.length === 0)) {
      return;
    }
    await this.generate('发送失败', async (profile: ModelProfile, sessionId: string): Promise<void> => {
      const leafId = await this.host.appServices().requireModel().trajectory.getActiveLeafId(sessionId);
      if (this.turn.isStopped()) {
        return;
      }
      const userNode = await this.sessions.appendUserNode(content, leafId, attachments);
      if (onSaved !== undefined) {
        onSaved();
      }
      await this.turn.runAssistantTurn(sessionId, profile, userNode.nodeId);
    });
  }

  async retryLast(): Promise<void> {
    await this.generate('重新生成失败', async (profile: ModelProfile, sessionId: string): Promise<void> => {
      const path = await this.host.appServices().requireModel().trajectory.activePath(sessionId);
      for (let i = path.length - 1; i >= 0; i--) {
        if (path[i].role === 'user') {
          await this.turn.runAssistantTurn(sessionId, profile, path[i].nodeId);
          return;
        }
      }
      this.host.snapshot().noticeMessage = '还没有可以重新生成的内容';
    });
  }

  async regenerateNode(nodeId: string): Promise<void> {
    await this.generate('重新生成失败', async (profile: ModelProfile, sessionId: string): Promise<void> => {
      const trajectory = this.host.appServices().requireModel().trajectory;
      const source = await trajectory.getNode(nodeId);
      if (source === null || source.sessionId !== sessionId || source.role !== 'assistant' || source.parentId === null) {
        this.host.snapshot().noticeMessage = '这条回答暂时不能重新生成';
        return;
      }
      await this.turn.runAssistantTurn(sessionId, profile, source.parentId);
    });
  }

  async editUserNode(nodeId: string, newText: string, onSaved?: () => void, attachments?: AttachmentRef[]): Promise<void> {
    const content = newText.trim();
    if (content.length === 0 && (attachments === undefined || attachments.length === 0)) {
      return;
    }
    await this.generate('修改提问失败', async (profile: ModelProfile, sessionId: string): Promise<void> => {
      const source = await this.host.appServices().requireModel().trajectory.getNode(nodeId);
      if (source === null || source.sessionId !== sessionId || source.role !== 'user') {
        throw new Error('找不到要修改的提问');
      }
      if (this.turn.isStopped()) {
        return;
      }
      const userNode = await this.sessions.appendEditedUserNode(content, source, attachments);
      if (onSaved !== undefined) {
        onSaved();
      }
      await this.turn.runAssistantTurn(sessionId, profile, userNode.nodeId);
    });
  }

  async compactNow(): Promise<void> {
    await this.generate('整理对话记忆失败', async (profile: ModelProfile, sessionId: string): Promise<void> => {
      const trajectory = this.host.appServices().requireModel().trajectory;
      const leafId = await trajectory.getActiveLeafId(sessionId);
      const path: ConversationNode[] = await this.sessions.requestPathTo(leafId);
      if (!this.turn.isStopped()) {
        await this.turn.compactMemory(profile, path, false);
      }
    });
  }
}
