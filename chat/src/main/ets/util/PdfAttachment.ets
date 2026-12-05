import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import { ConversationNode, newId } from '@app/core_model';

const MAX_PDF_BYTES: number = 4 * 1024 * 1024;
export const MAX_PDFS_PER_REQUEST: number = 3;

/** PDF 原件保存在应用沙箱，只有请求副本携带 Base64。 */
export class PdfAttachment {
  static async import(uri: string, context: common.UIAbilityContext): Promise<string> {
    const buffer = await PdfAttachment.readPdf(uri);
    const folder = `${context.filesDir}/attachments`;
    if (!fileIo.accessSync(folder)) {
      await fileIo.mkdir(folder, true);
    }
    const path = `${folder}/${newId('pdf')}.pdf`;
    const file = fileIo.openSync(path, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE);
    try {
      if (await fileIo.write(file.fd, buffer) !== buffer.byteLength) {
        throw new Error('PDF 保存不完整');
      }
      return path;
    } finally {
      fileIo.closeSync(file);
    }
  }

  static async toDataUrl(path: string, context: common.UIAbilityContext): Promise<string> {
    const prefix = `${context.filesDir}/attachments/`;
    if (!path.startsWith(prefix) || !/^pdf_[a-zA-Z0-9_]+\.pdf$/.test(path.substring(prefix.length))) {
      throw new Error('请重新选择 PDF 文件');
    }
    const data = await PdfAttachment.readPdf(path);
    return 'data:application/pdf;base64,' + new util.Base64Helper().encodeToStringSync(new Uint8Array(data));
  }

  static async encodeRecent(nodes: ConversationNode[], context: common.UIAbilityContext,
    cache: Map<string, string>, onUnreadable: (nodeId: string, itemId: string) => void): Promise<boolean> {
    let remaining = MAX_PDFS_PER_REQUEST;
    let latestUser = true;
    let missing = false;
    for (let i = nodes.length - 1; i >= 0 && remaining > 0; i--) {
      const node = nodes[i];
      if (node.role !== 'user') {
        continue;
      }
      for (const item of node.items) {
        if (item.kind !== 'file_ref' || item.mimeType !== 'application/pdf' || remaining === 0) {
          continue;
        }
        const path = item.fileId ?? '';
        try {
          const encoded = cache.get(path) ?? await PdfAttachment.toDataUrl(path, context);
          item.dataUrl = encoded;
          cache.set(path, encoded);
          remaining--;
        } catch (e) {
          if (latestUser) {
            onUnreadable(node.nodeId, item.id);
            throw new Error(`PDF 读取失败：${(e as Error).message}`);
          }
          missing = true;
        }
      }
      latestUser = false;
    }
    return missing;
  }

  private static async readPdf(path: string): Promise<ArrayBuffer> {
    const file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
    try {
      const size = (await fileIo.stat(file.fd)).size;
      if (size > MAX_PDF_BYTES) {
        throw new Error('单个 PDF 最大支持 4 MB');
      }
      const data = new ArrayBuffer(size);
      if (await fileIo.read(file.fd, data) !== size || size < 5 ||
        util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(data, 0, 5)) !== '%PDF-') {
        throw new Error('文件不是可读取的 PDF');
      }
      return data;
    } finally {
      fileIo.closeSync(file);
    }
  }
}
