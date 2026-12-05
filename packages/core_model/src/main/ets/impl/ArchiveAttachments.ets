import { fileIo } from '@kit.CoreFileKit';
import { CanonicalItem, ConversationNode } from '../interfaces/ModelTypes';
import { newId } from '../util/Ids';

const ARCHIVE_ASSETS: string = 'attachments';
const MAX_IMAGE_BYTES: number = 16 * 1024 * 1024;
const MAX_PDF_BYTES: number = 4 * 1024 * 1024;

function isLocalAttachment(item: CanonicalItem): boolean {
  return (item.kind === 'image' && !/^(https?:\/\/|file-api-|data:image\/)/.test(item.fileId ?? '')) ||
    (item.kind === 'file_ref' && item.mimeType === 'application/pdf');
}

function validName(item: CanonicalItem, name: string): boolean {
  return item.kind === 'image' ? /^img_[A-Za-z0-9_]+\.jpg$/.test(name) : /^pdf_[A-Za-z0-9_]+\.pdf$/.test(name);
}

function available(path: string, item: CanonicalItem): boolean {
  try {
    const stat = fileIo.lstatSync(path);
    const maxBytes = item.kind === 'image' ? MAX_IMAGE_BYTES : MAX_PDF_BYTES;
    return stat.isFile() && !stat.isSymbolicLink() && stat.size > 0 && stat.size <= maxBytes;
  } catch (e) {
    return false;
  }
}

function markMissing(item: CanonicalItem): void {
  item.fileId = undefined;
  item.attachmentMissing = true;
}

export class ArchiveAttachments {
  private readonly localDir: string;
  private readonly archiveDir: string;
  private readonly ensureDir: (path: string) => void;

  constructor(localDir: string, archiveDir: string, ensureDir: (path: string) => void) {
    this.localDir = localDir;
    this.archiveDir = archiveDir;
    this.ensureDir = ensureDir;
  }

  async pack(nodes: ConversationNode[], entries: string[]): Promise<number> {
    let missing = 0;
    const packed = new Set<string>();
    const prefix = `${this.localDir}/`;
    for (const node of nodes) {
      for (const item of node.items) {
        item.dataUrl = undefined;
        if (!isLocalAttachment(item)) {
          continue;
        }
        const source = item.fileId ?? '';
        const name = source.startsWith(prefix) ? source.substring(prefix.length) : '';
        if (!validName(item, name) || (!packed.has(name) && !available(source, item))) {
          markMissing(item);
          missing++;
          continue;
        }
        if (!packed.has(name)) {
          const folder = `${this.archiveDir}/${ARCHIVE_ASSETS}`;
          this.ensureDir(folder);
          await fileIo.copyFile(source, `${folder}/${name}`);
          packed.add(name);
          entries.push(name);
        }
        item.fileId = `${ARCHIVE_ASSETS}/${name}`;
        item.attachmentMissing = undefined;
      }
    }
    return missing;
  }

  async restore(nodes: ConversationNode[], entries: Set<string>, created: string[]): Promise<number> {
    const copied = new Map<string, string>();
    const sourceDir = `${this.archiveDir}/${ARCHIVE_ASSETS}`;
    const prefix = `${ARCHIVE_ASSETS}/`;
    let missing = 0;
    for (const node of nodes) {
      for (const item of node.items) {
        if (item.kind === 'file_ref') {
          item.dataUrl = undefined;
        }
        if (!isLocalAttachment(item)) {
          continue;
        }
        item.dataUrl = undefined;
        const ref = item.fileId ?? '';
        const name = ref.startsWith(prefix) ? ref.substring(prefix.length) : '';
        let target = copied.get(name);
        if (target === undefined) {
          const source = `${sourceDir}/${name}`;
          if (!validName(item, name) || !entries.has(name) || !this.isDirectory(sourceDir) ||
            !available(source, item)) {
            markMissing(item);
            missing++;
            continue;
          }
          this.ensureDir(this.localDir);
          target = item.kind === 'image' ? `${this.localDir}/${newId('img')}.jpg`
            : `${this.localDir}/${newId('pdf')}.pdf`;
          created.push(target);
          await fileIo.copyFile(source, target);
          copied.set(name, target);
        }
        item.fileId = target;
        item.attachmentMissing = undefined;
      }
    }
    return missing;
  }

  private isDirectory(path: string): boolean {
    try {
      const stat = fileIo.lstatSync(path);
      return stat.isDirectory() && !stat.isSymbolicLink();
    } catch (e) {
      return false;
    }
  }
}
