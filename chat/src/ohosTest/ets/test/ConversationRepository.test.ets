import { relationalStore } from '@kit.ArkData';
import { abilityDelegatorRegistry } from '@kit.TestKit';
import { fileIo } from '@kit.CoreFileKit';
import { afterEach, beforeEach, describe, expect, it } from '@ohos/hypium';
import { ConversationNode, RdbRepository, SessionExporter, SessionMeta, newId } from '@app/core_model';

function message(id: string, sessionId: string, parentId: string | null, createdAt: number): ConversationNode {
  return {
    nodeId: id, sessionId: sessionId, parentId: parentId, role: 'user', createdAt: createdAt, tokenEstimate: 8,
    items: [{ id: `item_${id}`, kind: 'text', text: id, createdAt: createdAt }]
  };
}

export default function conversationRepositoryTest(): void {
  describe('ConversationRepository', () => {
    const context = abilityDelegatorRegistry.getAbilityDelegator().getAppContext();
    let name: string = '';
    let repo: RdbRepository;

    beforeEach(async () => {
      name = `${newId('conversation_test')}.db`;
      repo = new RdbRepository(context, name);
      await repo.init();
    });

    afterEach(async () => {
      await repo.close();
      await relationalStore.deleteRdbStore(context, name);
    });

    it('restoresSelectedBranchAndArchiveAfterReopen', 0, async () => {
      const session = await repo.createSession('分支恢复', 'model', 'provider');
      const id = session.sessionId;
      await repo.saveNode(message('parent', id, null, 1));
      await repo.saveNode(message('older', id, 'parent', 2));
      await repo.saveNode(message('newer', id, 'parent', 3));
      await repo.setActiveChild(id, 'parent', 'older');
      await repo.archiveNodes(['parent']);
      await repo.close();
      repo = new RdbRepository(context, name);
      await repo.init();
      expect(await repo.getActiveLeafId(id)).assertEqual('older');
      const parent = await repo.loadNode('parent');
      expect(parent?.activeChildId).assertEqual('older');
      expect(parent?.archived).assertTrue();
    });

    it('rollsBackArchiveAndPreservesExistingMessagesOnCollision', 0, async () => {
      const original = await repo.createSession('原会话', 'model', 'provider');
      await repo.saveNode(message('existing', original.sessionId, null, 1));
      const meta: SessionMeta = {
        sessionId: 'imported', title: '导入备份', createdAt: 1, updatedAt: 1, nodeCount: 2, totalTokens: 16
      };
      let failed: boolean = false;
      try {
        await repo.insertArchiveSession(meta, [
          message('imported_root', meta.sessionId, null, 1),
          message('existing', meta.sessionId, 'imported_root', 2)
        ], 'imported_root');
      } catch (e) {
        failed = true;
      }
      expect(failed).assertTrue();
      expect((await repo.getSession(meta.sessionId)) === null).assertTrue();
      expect((await repo.loadNode('imported_root')) === null).assertTrue();
      expect((await repo.loadNode('existing'))?.sessionId).assertEqual(original.sessionId);
    });

    it('rollsBackMessageWhenBranchPointerUpdateFails', 0, async () => {
      const session = await repo.createSession('分支事务', '', '');
      const id = session.sessionId;
      await repo.saveNode(message('root', id, null, 1), true);
      await repo.saveNode(message('old-answer', id, 'root', 2), true);
      const raw = await relationalStore.getRdbStore(context, {
        name: name, securityLevel: relationalStore.SecurityLevel.S1
      });
      await raw.executeSql(`CREATE TRIGGER refuse_branch BEFORE UPDATE OF active_child_id ON nodes
        BEGIN SELECT RAISE(ABORT, 'injected write failure'); END`);
      let failed = false;
      try {
        await repo.saveNode(message('new-answer', id, 'root', 3), true);
      } catch (e) {
        failed = true;
      } finally {
        await raw.executeSql('DROP TRIGGER refuse_branch');
      }
      expect(failed).assertTrue();
      await repo.close();
      repo = new RdbRepository(context, name);
      await repo.init();
      expect(await repo.getActiveLeafId(id)).assertEqual('old-answer');
      expect((await repo.loadNode('new-answer')) === null).assertTrue();
      await repo.saveNode(message('new-answer', id, 'root', 3), true);
      expect(await repo.getActiveLeafId(id)).assertEqual('new-answer');
    });

    it('exportsAndRestoresAttachmentBytesToNewLocalPaths', 0, async () => {
      const dir = `${context.filesDir}/attachments`;
      if (!fileIo.accessSync(dir)) {
        fileIo.mkdirSync(dir, true);
      }
      const pdf = `${dir}/${newId('pdf')}.pdf`;
      const photo = `${dir}/${newId('img')}.jpg`;
      const files: string[] = [pdf, photo];
      try {
        const pdfFile = fileIo.openSync(pdf, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY);
        try {
          fileIo.writeSync(pdfFile.fd, '%PDF-1.4\nCHAT-TEST-1122');
        } finally {
          fileIo.closeSync(pdfFile);
        }
        const imageBytes = new Uint8Array([255, 216, 255, 217]);
        const imageFile = fileIo.openSync(photo, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY);
        try {
          fileIo.writeSync(imageFile.fd, imageBytes.buffer);
        } finally {
          fileIo.closeSync(imageFile);
        }
        const original = await repo.createSession('含附件', '', '');
        await repo.createSession('空会话', '', '');
        const node = message('with-attachments', original.sessionId, null, 1);
        node.items.push({ id: 'pdf', kind: 'file_ref', mimeType: 'application/pdf', fileId: pdf, createdAt: 1 });
        node.items.push({ id: 'image', kind: 'image', fileId: photo, createdAt: 1 });
        await repo.saveNode(node, true);
        const exporter = new SessionExporter(context, repo, repo);
        const backup = await exporter.exportAll();
        files.push(backup.filePath);
        expect(backup.sessionCount).assertEqual(2);
        expect(backup.missingAttachments).assertEqual(0);
        const originalNodes = await repo.loadSessionNodes(original.sessionId);
        expect(originalNodes[0].items[1].fileId).assertEqual(pdf);
        const imported = await exporter.importZip(backup.filePath);
        expect(imported.sessions.length).assertEqual(2);
        const migrated = imported.sessions.find((meta: SessionMeta): boolean => meta.nodeCount === 1);
        const restored = await repo.loadSessionNodes(migrated?.sessionId ?? '');
        const restoredPdf = restored[0].items[1].fileId ?? '';
        const restoredPhoto = restored[0].items[2].fileId ?? '';
        expect(restoredPdf !== pdf && restoredPhoto !== photo).assertTrue();
        files.push(restoredPdf, restoredPhoto);
        expect(fileIo.readTextSync(restoredPdf)).assertEqual('%PDF-1.4\nCHAT-TEST-1122');
        expect(fileIo.statSync(restoredPhoto).size).assertEqual(imageBytes.length);
      } finally {
        for (const file of files) {
          if (file.length > 0 && fileIo.accessSync(file)) {
            fileIo.unlinkSync(file);
          }
        }
      }
    });
  });
}
