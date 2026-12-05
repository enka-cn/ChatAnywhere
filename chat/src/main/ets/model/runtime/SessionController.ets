/**
 * 会话控制器：会话 CRUD、当前会话与记忆摘要、节点加载缓存、分支操作、标题回写。
 *
 * 所有会改变 UI 的写入都「先落盘再刷新快照」；节点缓存 nodeList 由本模块独占，
 * 门面的 nodes() 只读委派到这里，避免多处各自维护一份消息列表。
 */
import {
  ConversationNode, SessionMeta, SettingsKeys, estimateNodeTokens, selectBranchCheckpoint
} from '@app/core_model';
import { ModelProfile } from '@app/core_protocol';
import { BranchOption, AttachmentRef } from '../ChatRuntimeApi';
import { RuntimeHost, setRuntimeError } from './RuntimeTypes';
import { RoundResult } from './RoundTypes';
import { buildUserNode } from './NodeFactory';
import { collectNodeText } from './RuntimeUtils';

/** 新会话标题。 */
const DEFAULT_TITLE: string = '新对话';

export class SessionController {
  private host: RuntimeHost;
  /** 已落盘节点（活动路径）缓存。 */
  private nodeList: ConversationNode[] = [];
  private sessionIdValue: string = '';
  /** 当前会话记忆摘要（重启后从最近 checkpoint 恢复）。 */
  private memorySummaryText: string = '';
  private coveredCount: number = 0;

  constructor(host: RuntimeHost) {
    this.host = host;
  }

  // -------------------------------------------------------------------------
  // 只读访问
  // -------------------------------------------------------------------------

  /** 当前会话节点列表（门面 nodes() 直接返回该引用）。 */
  nodes(): ConversationNode[] {
    return this.nodeList;
  }

  currentSessionId(): string {
    return this.sessionIdValue;
  }

  memorySummary(): string {
    return this.memorySummaryText;
  }

  setMemorySummary(text: string): void {
    this.memorySummaryText = text;
  }

  contextNodes(): ConversationNode[] {
    return this.nodeList.slice(this.coveredCount);
  }

  // -------------------------------------------------------------------------
  // 会话 CRUD
  // -------------------------------------------------------------------------

  listSessions(limit: number, offset: number, title: string): Promise<SessionMeta[]> {
    return this.host.appServices().requireModel().repo.listSessions(limit, offset, title);
  }

  /** 恢复上次会话；没有就新建（v3.2 无可用模型时也建空会话，不阻断 init）。 */
  async openLastOrNewSession(): Promise<void> {
    const repo = this.host.appServices().requireModel().repo;
    const lastId: string = await repo.getString(SettingsKeys.LAST_SESSION_ID, '');
    if (lastId.length > 0) {
      const meta: SessionMeta | null = await repo.getSession(lastId);
      if (meta !== null) {
        await this.applySession(meta);
        return;
      }
    }
    // 无模型时 ensureProfile 会写中文引导并返回 null；这里仍建一个空会话保证界面可用。
    const profile: ModelProfile | null = await this.host.ensureProfile();
    await this.createNewSessionInternal(profile);
  }

  /** 新建会话（门面已确保运行时就绪；无模型时建空会话，由快照 hasModel 引导去设置）。 */
  async newSession(): Promise<string> {
    const profile: ModelProfile | null = await this.host.ensureProfile();
    const id: string = await this.createNewSessionInternal(profile);
    this.host.notifyNow();
    return id;
  }

  /** 切换会话；切换前先停掉上一段会话的生成，避免内容写串。 */
  async openSession(sessionId: string): Promise<void> {
    if (sessionId.length === 0 || sessionId === this.sessionIdValue) {
      await this.refreshNodes(true);
      return;
    }
    let meta: SessionMeta | null = null;
    try {
      meta = await this.host.appServices().requireModel().repo.getSession(sessionId);
    } catch (e) {
      setRuntimeError(this.host.snapshot(), `打开这段对话失败：${(e as Error).message}`);
      this.host.notifyNow();
      return;
    }
    if (meta === null) {
      setRuntimeError(this.host.snapshot(), '找不到这段对话，可能已经被删除了');
      this.host.notifyNow();
      return;
    }
    await this.applySession(meta);
    const snapshot = this.host.snapshot();
    setRuntimeError(snapshot, '');
    snapshot.noticeMessage = '';
    snapshot.streaming = false;
    snapshot.streamingText = '';
    snapshot.streamingReasoning = '';
    this.host.resetTurnTrace();
    await this.refreshNodes(true);
  }

  async deleteSession(sessionId: string): Promise<void> {
    const repo = this.host.appServices().requireModel().repo;
    await repo.deleteSession(sessionId);
    this.host.appServices().requireModel().trajectory.invalidate(sessionId);
    if (sessionId === this.sessionIdValue) {
      const profile: ModelProfile | null = await this.host.ensureProfile();
      await this.createNewSessionInternal(profile);
      await this.refreshNodes(true);
    }
  }

  async renameSession(sessionId: string, title: string): Promise<void> {
    const trimmed: string = title.trim();
    if (trimmed.length === 0) {
      return;
    }
    await this.host.appServices().requireModel().repo.renameSession(sessionId, trimmed);
    if (sessionId === this.sessionIdValue) {
      this.host.snapshot().title = trimmed;
      this.host.notifyNow();
    }
  }

  // -------------------------------------------------------------------------
  // 会话状态与节点刷新
  // -------------------------------------------------------------------------

  /** 应用会话元信息并加载记忆摘要。 */
  async applySession(meta: SessionMeta): Promise<void> {
    if (this.sessionIdValue !== meta.sessionId) {
      this.nodeList = [];
    }
    this.sessionIdValue = meta.sessionId;
    const snapshot = this.host.snapshot();
    snapshot.sessionId = meta.sessionId;
    snapshot.title = meta.title;
    this.memorySummaryText = '';
    this.coveredCount = 0;
    snapshot.lastCompactionBeforeTokens = 0;
    snapshot.lastCompactionAfterTokens = 0;
    this.host.metrics().usageInputTokens = 0;
    this.host.metrics().cacheHitRatio = 0;
    try {
      await this.host.appServices().requireModel().repo.putString(SettingsKeys.LAST_SESSION_ID, meta.sessionId);
    } catch (e) {
      // 记住"上次会话"只是偏好，失败不影响本次使用
    }
  }

  /** 建会话（profile 为 null 表示 v3.2「暂无真实模型」：仍落盘空会话，模型字段留空）。 */
  private async createNewSessionInternal(profile: ModelProfile | null): Promise<string> {
    const repo = this.host.appServices().requireModel().repo;
    const modelId: string = profile === null ? '' : profile.modelId;
    const providerId: string = profile === null ? '' : profile.providerId;
    const meta: SessionMeta = await repo.createSession(DEFAULT_TITLE, modelId, providerId);
    this.sessionIdValue = meta.sessionId;
    const snapshot = this.host.snapshot();
    snapshot.sessionId = meta.sessionId;
    setRuntimeError(snapshot, '');
    snapshot.noticeMessage = '';
    snapshot.historyError = '';
    snapshot.title = meta.title.length > 0 ? meta.title : DEFAULT_TITLE;
    this.nodeList = [];
    this.memorySummaryText = '';
    this.coveredCount = 0;
    snapshot.lastCompactionAt = 0;
    snapshot.lastCompactionBeforeTokens = 0;
    snapshot.lastCompactionAfterTokens = 0;
    snapshot.lastCompactionSummary = '';
    this.host.metrics().usageInputTokens = 0;
    this.host.metrics().cacheHitRatio = 0;
    snapshot.nodeCount = 0;
    snapshot.streamingText = '';
    snapshot.streamingReasoning = '';
    snapshot.searchTrace = [];
    snapshot.sources = [];
    this.host.resetTurnTrace();
    // v3：新对话继承全局默认角色的模型与思考档位（写入设置 + 快照）。
    await this.host.applyPersonaDefaults();
    try {
      await repo.putString(SettingsKeys.LAST_SESSION_ID, meta.sessionId);
    } catch (e) {
      // 忽略：下次启动退化为新建会话
    }
    return meta.sessionId;
  }

  /** 刷新消息列表与记忆条指标。 */
  async refreshNodes(notifyNowFlag: boolean): Promise<void> {
    const snapshot = this.host.snapshot();
    try {
      const path = await this.host.appServices().requireModel().trajectory.activePath(this.sessionIdValue);
      this.coveredCount = await this.applyBranchMemory(path);
      this.nodeList = path;
      snapshot.historyError = '';
    } catch (e) {
      snapshot.historyError = '暂时无法完整读取这段对话，请重试';
    }
    snapshot.nodeCount = this.nodeList.length;
    this.host.recomputeMetrics();
    if (notifyNowFlag) {
      this.host.notifyNow();
    } else {
      this.host.notifyImmediate();
    }
  }

  // -------------------------------------------------------------------------
  // 节点落盘 / 路径
  // -------------------------------------------------------------------------

  /** 落盘 + 设为父节点的激活子分支（先落盘再通知 UI 的红线在这里统一保证）。 */
  async appendNode(node: ConversationNode): Promise<void> {
    await this.host.appServices().requireModel().trajectory.append(node, true);
  }

  /** 用户提问：构造 + 落盘 + 刷新列表（返回落盘节点；v3 附件一并映射进 items）。 */
  async appendUserNode(text: string, parentId: string | null,
    attachments?: AttachmentRef[]): Promise<ConversationNode> {
    const node: ConversationNode = buildUserNode(this.sessionIdValue, text, parentId, attachments);
    await this.appendNode(node);
    await this.refreshNodes(false);
    return node;
  }

  /**
   * 编辑历史提问：在原提问的父节点下开一条新分支并刷新列表。
   * 返回新提问节点，供调用方继续生成助手回复。
   */
  async appendEditedUserNode(newText: string, source: ConversationNode,
    attachments?: AttachmentRef[]): Promise<ConversationNode> {
    const node: ConversationNode = buildUserNode(source.sessionId, newText, source.parentId, attachments);
    if (attachments === undefined) {
      for (const item of source.items) {
        if (item.kind === 'image' || item.kind === 'file_ref') {
          node.items.push(item);
        }
      }
    }
    node.tokenEstimate = estimateNodeTokens(node);
    await this.appendNode(node);
    this.host.snapshot().noticeMessage = '已经按你的修改开了一条新分支，原来的回答还能切换回去';
    await this.refreshNodes(false);
    return node;
  }

  /** 刷新会话 updated_at（只影响会话列表排序，失败不影响对话）。 */
  async touchSession(): Promise<void> {
    try {
      await this.host.appServices().requireModel().repo.touchSession(this.sessionIdValue);
    } catch (e) {
      // 会话 updated_at 只是列表排序用；saveNode 里也会刷新，失败不影响本轮
    }
  }

  /** 从叶子回溯到根（按 parentId，不依赖 activeChildId）。 */
  async pathTo(leafId: string | null): Promise<ConversationNode[]> {
    if (leafId === null || leafId.length === 0) {
      return [];
    }
    const trajectory = this.host.appServices().requireModel().trajectory;
    const nodes = await trajectory.sessionNodes(this.sessionIdValue);
    const byId = new Map<string, ConversationNode>();
    for (const node of nodes) {
      byId.set(node.nodeId, node);
    }
    const chain: ConversationNode[] = [];
    const visited: Set<string> = new Set<string>();
    let cursor: string | null = leafId;
    while (cursor !== null && cursor.length > 0) {
      if (visited.has(cursor)) {
        throw new Error('历史分支存在循环，请检查恢复的备份');
      }
      visited.add(cursor);
      const node = byId.get(cursor);
      if (node === undefined) {
        throw new Error('历史分支缺少上级消息，请刷新后重试');
      }
      chain.push(node);
      cursor = node.parentId;
    }
    chain.reverse();
    return chain;
  }

  /** 只移除当前分支的摘要已覆盖的历史前缀。 */
  async requestPathTo(leafId: string | null): Promise<ConversationNode[]> {
    const full = await this.pathTo(leafId);
    return full.slice(await this.applyBranchMemory(full));
  }

  async activatePathTo(nodeId: string): Promise<string | null> {
    const trajectory = this.host.appServices().requireModel().trajectory;
    const path = await this.pathTo(nodeId);
    if (path.length === 0 || path[0].parentId !== null) {
      throw new Error('无法打开这条历史消息');
    }
    const target = path[path.length - 1];
    const summary = target.items.find(item => item.kind === 'checkpoint_summary');
    if (summary !== undefined) {
      return summary.text ?? '';
    }
    await trajectory.activatePath(this.sessionIdValue, path);
    await this.refreshNodes(true);
    return null;
  }

  private async applyBranchMemory(path: ConversationNode[]): Promise<number> {
    const trajectory = this.host.appServices().requireModel().trajectory;
    const nodes = await trajectory.sessionNodes(this.sessionIdValue);
    const checkpoint = selectBranchCheckpoint(path, nodes);
    this.memorySummaryText = checkpoint?.text ?? '';
    const snapshot = this.host.snapshot();
    if (snapshot.lastCompactionAt !== (checkpoint?.createdAt ?? 0)) {
      snapshot.lastCompactionBeforeTokens = 0;
      snapshot.lastCompactionAfterTokens = 0;
    }
    snapshot.lastCompactionAt = checkpoint?.createdAt ?? 0;
    snapshot.lastCompactionSummary = this.memorySummaryText;
    return this.memorySummaryText.length > 0 ? checkpoint?.coveredNodeIds?.length ?? 0 : 0;
  }

  // -------------------------------------------------------------------------
  // 分支
  // -------------------------------------------------------------------------

  /** 某个节点同父的所有兄弟分支（checkpoint 与空预览按兜底文案处理）。 */
  async branches(nodeId: string): Promise<BranchOption[]> {
    const branches = await this.branchOptions(this.sessionIdValue, [nodeId]);
    return branches.get(nodeId) ?? [];
  }

  async branchOptions(sessionId: string, nodeIds: string[]): Promise<Map<string, BranchOption[]>> {
    const nodes = await this.host.appServices().requireModel().trajectory.sessionNodes(sessionId);
    const byId = new Map<string, ConversationNode>();
    const byParent = new Map<string, ConversationNode[]>();
    for (const node of nodes) {
      if (node.items.some(item => item.kind === 'checkpoint_summary')) {
        continue;
      }
      byId.set(node.nodeId, node);
      const key = node.parentId ?? '';
      const group = byParent.get(key) ?? [];
      group.push(node);
      byParent.set(key, group);
    }
    const result = new Map<string, BranchOption[]>();
    for (const id of nodeIds) {
      const node = byId.get(id);
      if (node === undefined) {
        continue;
      }
      const siblings = byParent.get(node.parentId ?? '') ?? [];
      if (siblings.length > 1) {
        result.set(id, siblings.map((child: ConversationNode): BranchOption => {
          const text = collectNodeText(child).trim();
          const active = child.nodeId === id;
          return { childId: child.nodeId, createdAt: child.createdAt, active: active,
            preview: text.length > 40 ? `${text.substring(0, 40)}…` : text || (active ? '当前这条' : '另一条分支') };
        }));
      }
    }
    return result;
  }

  /** 切换活动分支（先停生成，避免在切换过程中继续写节点）。 */
  async switchBranch(parentId: string, childId: string): Promise<void> {
    if (childId.length === 0) {
      return;
    }
    const pid: string | null = parentId.length === 0 ? null : parentId;
    try {
      await this.host.appServices().requireModel().trajectory.switchBranch(this.sessionIdValue, pid, childId);
      const snapshot = this.host.snapshot();
      snapshot.noticeMessage = '已经切换到另一条分支';
      setRuntimeError(snapshot, '');
      this.host.metrics().usageInputTokens = 0;
    } catch (e) {
      setRuntimeError(this.host.snapshot(), `切换分支失败：${(e as Error).message}`);
    }
    await this.refreshNodes(true);
  }

  // -------------------------------------------------------------------------
  // 标题回写
  // -------------------------------------------------------------------------

  /** 标题：优先用服务端标题，否则第一轮本地生成一个。 */
  async applyTitle(profile: ModelProfile, result: RoundResult, node: ConversationNode,
    path: ConversationNode[]): Promise<void> {
    const fromServer: string = result.title.trim();
    if (fromServer.length > 0) {
      await this.writeTitle(node.sessionId, fromServer);
      return;
    }
    const current: string = this.host.snapshot().title;
    if (current.length > 0 && current !== DEFAULT_TITLE) {
      return;
    }
    let firstUserText: string = '';
    for (const one of path) {
      if (one.role === 'user') {
        firstUserText = collectNodeText(one);
        break;
      }
    }
    const assistantText: string = collectNodeText(node);
    try {
      const title: string = await this.host.appServices().requireProtocol()
        .synthesizeTitle(profile, firstUserText, assistantText);
      if (title.trim().length > 0) {
        await this.writeTitle(node.sessionId, title.trim());
      }
    } catch (e) {
      const trimmed = firstUserText.trim();
      if (trimmed.length > 0) {
        const title = trimmed.length > 16 ? `${trimmed.substring(0, 16)}…` : trimmed;
        await this.writeTitle(node.sessionId, title);
      }
    }
  }

  private async writeTitle(sessionId: string, title: string): Promise<void> {
    try {
      await this.host.appServices().requireModel().repo.renameSession(sessionId, title);
      if (this.sessionIdValue === sessionId) {
        this.host.snapshot().title = title;
      }
    } catch (e) {
      // 标题只是展示，写失败不影响对话
    }
  }

}
