import { ConversationNode, nodeFromJson, nodeToJson } from '@app/core_model';
import { ImageEncoder } from '../../util/ImageEncoder';

const IMAGE_ERROR_PREFIX: string = '图片读取失败，请重新选择图片后重试：';

/**
 * v3.9：构造「请求专用」节点列表。
 * - 用 nodeToJson → nodeFromJson 深拷贝，持久化节点保持原样（RDB 只存沙箱路径）；
 * 历史图片原件缺失时只替换请求副本中的图片；本次提问的附件读取失败时提示重新选择。
 */
export async function prepareRequestPath(nodes: ConversationNode[], folder: string,
  imageCache: Map<string, string>, onUnreadable: (nodeId: string, itemId: string) => void,
  onMissingHistory: () => void): Promise<ConversationNode[]> {
  const out: ConversationNode[] = [];
  let currentUserId = '';
  let historyMissing = false;
  for (let i = nodes.length - 1; i >= 0; i--) {
    if (nodes[i].role === 'user') {
      currentUserId = nodes[i].nodeId;
      break;
    }
  }
  for (const node of nodes) {
    const cloned: ConversationNode | null = nodeFromJson(nodeToJson(node));
    if (cloned === null) {
      if (hasImageItem(node)) {
        throw new Error(`${IMAGE_ERROR_PREFIX}图片消息数据损坏`);
      }
      out.push(node);
      continue;
    }
    for (const item of cloned.items) {
      if (item.kind === 'file_ref') {
        item.dataUrl = undefined;
      }
      if (item.kind !== 'image') {
        continue;
      }
      if (item.dataUrl !== undefined && item.dataUrl.length > 0) {
        continue;
      }
      const fileId: string = item.fileId ?? '';
      if (/^(file-api-|data:image\/|https?:\/\/)/.test(fileId)) {
        continue;
      }
      const cached: string | undefined = imageCache.get(fileId);
      if (cached !== undefined && cached.length > 0) {
        item.dataUrl = cached;
        continue;
      }
      try {
        if (!fileId.startsWith(folder) || !/^img_[a-zA-Z0-9_]+\.jpg$/.test(fileId.substring(folder.length))) {
          throw new Error('本地图片原件缺失');
        }
        const dataUrl: string = await ImageEncoder.toDataUrl(fileId);
        item.dataUrl = dataUrl;
        imageCache.set(fileId, dataUrl);
      } catch (e) {
        if (node.nodeId === currentUserId) {
          onUnreadable(node.nodeId, item.id);
          throw new Error(`${IMAGE_ERROR_PREFIX}${(e as Error).message}`);
        }
        item.kind = 'text';
        item.text = '[历史图片原件缺失]';
        item.fileId = undefined;
        historyMissing = true;
      }
    }
    out.push(cloned);
  }
  if (historyMissing) {
    onMissingHistory();
  }
  return out;
}

/** 节点是否含图片 item（深拷贝失败时用于决定是否必须中止）。 */
function hasImageItem(node: ConversationNode): boolean {
  for (const item of node.items) {
    if (item.kind === 'image') {
      return true;
    }
  }
  return false;
}
