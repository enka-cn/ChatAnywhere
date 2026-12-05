import { readFileSync } from 'node:fs';
import { DatabaseSync } from 'node:sqlite';
import { stripTypeScriptTypes } from 'node:module';
import { assert, test, testAsync, summarize } from './_harness.mjs';
import { tryImport } from './_paths.mjs';

const { ConversationOperations } = await tryImport(
  'chat/src/main/ets/model/runtime/ConversationOperations.ts'
);
const { selectBranchCheckpoint, resolveActiveLeafId } = await tryImport(
  'packages/core_model/src/main/ets/util/TrajectoryLogic.ts'
);
const { sortByCreated } = await tryImport('packages/core_model/src/main/ets/util/TrajectoryLogic.ts');
const { CacheAwareCompactor } = await tryImport(
  'packages/core_context/src/main/ets/CacheAwareCompactor.ts'
);

function deferred() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { promise, resolve };
}

await testAsync('切换会话先取消生成并等待原会话保存完成，同步挡住重复发送', async () => {
  const operations = new ConversationOperations();
  const network = deferred();
  const persisted = deferred();
  const writes = [];
  let session = 'A';

  const turn = operations.runTurn(async () => {
    await network.promise;
    await persisted.promise;
    writes.push(session);
  });
  const next = operations.navigate(() => network.resolve(), async () => { session = 'B'; });
  await operations.runTurn(async () => { assert.fail('忙碌期间不应开启第二次生成'); });
  assert.equal(session, 'A');
  persisted.resolve();
  await Promise.all([turn, next]);
  assert.deepEqual(writes, ['A']);
  assert.equal(session, 'B');
  assert.equal(operations.isBusy(), false);
});

await testAsync('失败的会话跳转不阻塞后续新建或生成', async () => {
  const operations = new ConversationOperations();
  await assert.rejects(operations.navigate(() => {}, async () => { throw new Error('读取失败'); }));
  assert.equal(await operations.navigate(() => {}, async () => 'new-session'), 'new-session');
  assert.equal(operations.isBusy(), false);
});

const node = (nodeId, parentId, createdAt = 1, ext = {}) => ({
  nodeId, parentId, createdAt, sessionId: 's', role: 'user', items: [], tokenEstimate: 8, ...ext
});

test('摘要只作用于包含整理前缀的分支，并保留更早的摘要', () => {
  const root = node('root', null);
  const left = node('left', 'root');
  const right = node('right', 'root');
  const next = node('next', 'left');
  const prior = { kind: 'checkpoint_summary', text: '之前的编号 1122', coveredNodeIds: ['root'] };
  const merged = { kind: 'checkpoint_summary', text: '之前的编号 1122，新增编号 3344',
    coveredNodeIds: ['root', 'left'] };
  const older = node('older', null, 2, { items: [prior] });
  const newer = node('newer', 'root', 3, { items: [merged] });
  const all = [root, left, right, next, older, newer];
  assert.equal(selectBranchCheckpoint([root, left, next], all), merged);
  assert.equal(selectBranchCheckpoint([root, right], all), prior);
  assert.equal(selectBranchCheckpoint([root], all), undefined);
  assert.equal(resolveActiveLeafId(all, 'older'), 'right');
});

test('旧格式的连续摘要在覆盖范围明确时随归档前缀恢复', () => {
  const root = node('root', null, 1, { archived: true });
  const second = node('second', 'root', 2, { archived: true });
  const next = node('next', 'second', 3);
  const firstSummary = node('s1', null, 4, { items: [{ kind: 'checkpoint_summary', text: '首轮摘要' }] });
  const secondSummary = node('s2', 'root', 5, { items: [{ kind: 'checkpoint_summary', text: '次轮摘要' }] });
  const checkpoint = selectBranchCheckpoint([root, second, next], [root, second, next, firstSummary, secondSummary]);
  assert.deepEqual(checkpoint.coveredNodeIds, ['root', 'second']);
  assert.equal(checkpoint.text, '首轮摘要\n次轮摘要');
});

await testAsync('二次摘要失败时保留已有记忆和新增待整理历史', async () => {
  const compactor = new CacheAwareCompactor();
  const nodes = [node('first', null), node('second', 'first')];
  await assert.rejects(compactor.compactToCheckpoint('s', nodes, {
    summarize: async () => { throw new Error('断网'); }
  }, '之前的编号 1122'), /已保留原摘要/);
});

const source = readFileSync(new URL(
  '../../../packages/core_model/src/main/ets/impl/RdbRepository.ets', import.meta.url
), 'utf8');
const sqlConstant = (name) => source.split(`const ${name}: string = \``)[1].split('`')[0];
const txSessionInsert = source.match(/await tx\.execute\(`(INSERT INTO sessions \(session_id, title, created_at,[\s\S]*?VALUES \([^)]*\))`/)[1];
const insertNode = sqlConstant('SQL_UPSERT_NODE').split('ON CONFLICT')[0];
const args = (id, sessionId, parentId = null) => [
  id, sessionId, parentId, 'user', JSON.stringify(node(id, parentId, 1, { sessionId })), '',
  '', '', 8, 1, null, 0, null, null, null, null
];

test('归档与分支选择的数据库列独立于历史 JSON，读取节点和导出使用这些列', () => {
  const db = new DatabaseSync(':memory:');
  try {
    db.exec(sqlConstant('SQL_CREATE_NODES'));
    db.prepare(insertNode).run(...args('root', 's'));
    const activate = source.match(/'(UPDATE nodes SET active_child_id = [^']+)'/)[1];
    const archive = source.match(/UPDATE nodes SET archived = 1 WHERE node_id IN \([^)]*\)/)[0]
      .replace('${marks}', '?');
    db.prepare(activate).run('older-answer', 'root', 's');
    db.prepare(archive).run('root');
    const saved = db.prepare(`SELECT ${source.match(/COL_NODE_WITH_STATE: string = '([^']+)'/)[1]} FROM nodes`).get();
    assert.equal(saved.archived, 1);
    assert.equal(saved.active_child_id, 'older-answer');
    assert.equal(JSON.parse(saved.node_json).activeChildId, undefined);
    assert.match(source, /node\.archived = this\.readNumber\(rs, 'archived'/);
    assert.match(source, /node\.activeChildId = activeChild\.length/);
  } finally {
    db.close();
  }
});

test('备份中途发生节点 ID 冲突时回滚会话和此前已插入的节点', () => {
  const db = new DatabaseSync(':memory:');
  try {
    db.exec(sqlConstant('SQL_CREATE_SESSIONS'));
    db.exec(sqlConstant('SQL_CREATE_NODES'));
    db.prepare(insertNode).run(...args('existing', 'original'));
    db.exec('BEGIN');
    assert.throws(() => {
      db.prepare(txSessionInsert).run('imported', '导入备份', 1, 1, '', '', 0, 2, 16, 'imported-root');
      db.prepare(insertNode).run(...args('imported-root', 'imported'));
      db.prepare(insertNode).run(...args('existing', 'imported', 'imported-root'));
    }, /UNIQUE/);
    db.exec('ROLLBACK');
    assert.equal(db.prepare('SELECT COUNT(*) AS n FROM sessions').get().n, 0);
    assert.equal(db.prepare('SELECT COUNT(*) AS n FROM nodes').get().n, 1);
    assert.equal(db.prepare('SELECT session_id FROM nodes').get().session_id, 'original');
    assert.match(source, /await tx\.execute\(SQL_INSERT_ARCHIVE_NODE, this\.nodeValues/);
  } finally {
    db.close();
  }
});

test('超过 50 段会话后的旧消息仍能用正文检索，分页能加载对应会话', () => {
  const db = new DatabaseSync(':memory:');
  try {
    db.exec(sqlConstant('SQL_CREATE_SESSIONS'));
    db.exec(sqlConstant('SQL_CREATE_NODES'));
    for (let i = 0; i < 55; i += 1) {
      db.prepare(txSessionInsert).run(`s${i}`, `标题 ${i}`, i, i, '', '', 0, 0, 0, null);
    }
    db.prepare(insertNode).run(...args('message', 's1'));
    db.prepare('UPDATE nodes SET content_text = ? WHERE node_id = ?').run('可辨识的旧消息编号 1122', 'message');
    const offset = source.match(/ORDER BY pinned DESC, updated_at DESC, session_id DESC LIMIT \? OFFSET \?/)[0];
    assert.ok(db.prepare(`SELECT session_id FROM sessions ${offset}`).all(50, 50)
      .some(row => row.session_id === 's1'));
    const search = source.match(/SELECT node_id, session_id, created_at, content_text,[\s\S]*?WHERE content_text LIKE \?/)[0];
    const hit = db.prepare(search).get('%旧消息编号 1122%');
    assert.equal(hit.session_id, 's1');
    assert.equal(hit.session_title, '标题 1');
  } finally {
    db.close();
  }
});

// 对依赖鸿蒙平台的类，运行源码中的方法并注入数据库或界面替身。
function loadMethod(relativePath, name, bindings = {}) {
  const lines = readFileSync(new URL(`../../../${relativePath}`, import.meta.url), 'utf8').split(/\r?\n/);
  const start = lines.findIndex(line => new RegExp(`^  (?:(?:private|async) )*${name}\\(`).test(line));
  assert.ok(start >= 0, name);
  const end = lines.findIndex((line, index) => index > start && line === '  }');
  const body = stripTypeScriptTypes(`class Subject {\n${lines.slice(start, end + 1).join('\n')}\n}`);
  return Function(...Object.keys(bindings), `${body}\nreturn Subject.prototype.${name};`)(...Object.values(bindings));
}

const model = 'packages/core_model/src/main/ets/';
const runtime = 'chat/src/main/ets/model/runtime/';
const repository = `${model}impl/RdbRepository.ets`;
const quietLog = { error() {}, warn() {} };
const readBindings = { DOMAIN: 0, TAG: '', hilog: quietLog, SQL_LOAD_SESSION_NODES: 'read-nodes' };

await testAsync('查询未开始或游标中断时，历史不写入完整缓存，下次刷新重新读取', async () => {
  for (const readFailure of ['begin', 'cursor', 'short']) {
    const rows = [node('root', null), node('reply', 'root', 2)];
    let reads = 0;
    const repo = {
      requireStore: () => ({
        querySql: async () => {
          const fail = ++reads === 1;
          if (fail && readFailure === 'begin') throw Error('无法开始读取');
          return {
            rowCount: rows.length,
            index: -1,
            goToNextRow() {
              if (fail && this.index === 0) {
                if (readFailure === 'cursor') throw Error('读取中断');
                return false;
              }
              return ++this.index < rows.length;
            },
            close() {}
          };
        }
      }),
      readNode: cursor => rows[cursor.index],
      readSessionNodes: loadMethod(repository, 'readSessionNodes'),
      loadSessionNodes: loadMethod(repository, 'loadSessionNodes', readBindings)
    };
    const store = { repo, loaded: new Set(), index: new Map(), nodeSession: new Map() };
    const load = loadMethod(`${model}TrajectoryStore.ets`, 'sessionNodes', { sortByCreated }).bind(store);
    await assert.rejects(load('s'), /读取会话消息失败/);
    assert.equal(store.loaded.has('s'), false);
    assert.deepEqual((await load('s')).map(row => row.nodeId), ['root', 'reply']);
    assert.equal(reads, 2);
  }
});

await testAsync('导出遍历超过 10,000 段，并在节点计数不符时中止提交', async () => {
  const db = new DatabaseSync(':memory:');
  db.exec(sqlConstant('SQL_CREATE_SESSIONS'));
  db.exec('BEGIN');
  const insert = db.prepare(txSessionInsert);
  for (let i = 0; i < 10001; i++) {
    insert.run(`session-${i}`, `对话 ${i}`, i, i, '', '', 0, 0, 0, null);
  }
  db.exec('COMMIT');
  const states = [];
  const read = loadMethod(repository, 'readArchiveSessions', {
    ...readBindings, ARCHIVE_PAGE_SIZE: 200,
    COL_SESSION: 'session_id, title, node_count'
  });
  const repo = {
    requireStore: () => ({
      createTransaction: async () => ({
        querySql: async (sql, parameters) => {
          const rows = sql === 'read-nodes' ? [] : db.prepare(sql).all(...parameters);
          return {
            rowCount: rows.length, index: -1,
            goToNextRow() { return ++this.index < rows.length; },
            row() { return rows[this.index]; },
            close() {}
          };
        },
        commit: async () => states.push('commit'),
        rollback: async () => states.push('rollback')
      })
    }),
    readSessionNodes: loadMethod(repository, 'readSessionNodes'),
    sessionFromRow: cursor => {
      const row = cursor.row();
      return { sessionId: row.session_id, title: row.title, nodeCount: row.node_count };
    },
    readString: () => ''
  };
  try {
    const ids = new Set();
    await read.call(repo, undefined, async meta => ids.add(meta.sessionId));
    assert.equal(ids.size, 10001);
    assert.deepEqual(states, ['commit']);
    db.exec("UPDATE sessions SET node_count = 2 WHERE session_id = 'session-0'");
    await assert.rejects(read.call(repo, 'session-0', async () => assert.fail('不可写出残缺会话')),
      /对话 0.*消息数量/);
    assert.deepEqual(states, ['commit', 'rollback']);
  } finally {
    db.close();
  }
});

await testAsync('活动分支指针写入失败时，聊天追加回滚且可安全重试', async () => {
  const db = new DatabaseSync(':memory:');
  db.exec(sqlConstant('SQL_CREATE_SESSIONS'));
  db.exec(sqlConstant('SQL_CREATE_NODES'));
  const bindings = {
    DOMAIN: 0, TAG: '', hilog: quietLog, SQL_INSERT_ARCHIVE_NODE: insertNode,
    SQL_INSERT_SESSION_IF_ABSENT: sqlConstant('SQL_INSERT_SESSION_IF_ABSENT'),
    SQL_REFRESH_SESSION_AGGR: sqlConstant('SQL_REFRESH_SESSION_AGGR'),
    nodeSearchText: () => '',
    newValuesBucket: () => ({}),
    relationalStore: {
      RdbPredicates: class {
        constructor(table) { this.table = table; this.values = {}; }
        equalTo(column, value) { this.values[column] = value; return this; }
      }
    }
  };
  const repo = {
    requireStore: () => ({
      createTransaction: async () => {
        db.exec('BEGIN');
        return {
          execute: async (sql, values) => db.prepare(sql).run(...values),
          update: async (values, conditions) => {
            const { table, values: keys } = conditions;
            const [column] = Object.keys(values);
            const where = Object.keys(keys).map(key => `${key} = ?`).join(' AND ');
            return db.prepare(`UPDATE ${table} SET ${column} = ? WHERE ${where}`)
              .run(values[column], ...Object.values(keys)).changes;
          },
          commit: async () => db.exec('COMMIT'),
          rollback: async () => db.exec('ROLLBACK')
        };
      }
    }),
    nodeValues: value => args(value.nodeId, value.sessionId, value.parentId),
    syncNodeFts: async () => {}
  };
  const save = loadMethod(repository, 'saveNode', bindings).bind(repo);
  try {
    await save(node('root', null), true);
    await save(node('old', 'root'), true);
    db.exec(`CREATE TRIGGER refuse_branch BEFORE UPDATE OF active_child_id ON nodes
      BEGIN SELECT RAISE(ABORT, 'injected pointer failure'); END`);
    await assert.rejects(save(node('new', 'root'), true), /injected pointer failure/);
    assert.equal(db.prepare("SELECT COUNT(*) AS n FROM nodes WHERE node_id = 'new'").get().n, 0);
    assert.equal(db.prepare("SELECT active_child_id FROM nodes WHERE node_id = 'root'").get().active_child_id, 'old');
    db.exec('DROP TRIGGER refuse_branch');
    await save(node('new', 'root'), true);
    assert.equal(db.prepare("SELECT active_child_id FROM nodes WHERE node_id = 'root'").get().active_child_id, 'new');
  } finally {
    db.close();
  }
});

await testAsync('删除无关历史时，活跃回合不停止也无需等到完成', async () => {
  const operations = new ConversationOperations();
  const inFlight = deferred();
  const turn = operations.runTurn(async () => { await inFlight.promise; });
  let deleted = false;
  await operations.navigate(() => assert.fail('不应取消活跃回合'), async () => { deleted = true; }, false);
  assert.equal(deleted, true);
  assert.equal(operations.isBusy(), true);
  inFlight.resolve();
  await turn;
});

await testAsync('缺失旧图片的纯文字追问可继续，当前缺件仍要重选', async () => {
  const prepare = loadModuleExport(`${runtime}RequestAttachments.ets`, 'prepareRequestPath', {
    nodeToJson: JSON.stringify, nodeFromJson: JSON.parse,
    ImageEncoder: { toDataUrl: async () => { throw Error('原图缺失'); } }
  });
  let missing;
  let skipped = false;
  const onUnreadable = (nodeId, itemId) => { missing = [nodeId, itemId]; };
  const onMissingHistory = () => { skipped = true; };
  const old = node('old', null, 1, {
    items: [{ id: 'photo', kind: 'image', fileId: '/fixture/attachments/img_1.jpg' }]
  });
  const fresh = node('fresh', 'old', 2, { items: [{ kind: 'text', text: '现在继续' }] });
  const path = await prepare([old, fresh], '/fixture/attachments/', new Map(), onUnreadable, onMissingHistory);
  assert.equal(path[0].items[0].text, '[历史图片原件缺失]');
  assert.equal(path[1].items[0].text, '现在继续');
  assert.equal(old.items[0].kind, 'image');
  assert.equal(skipped, true);
  await assert.rejects(prepare([old], '/fixture/attachments/', new Map(), onUnreadable, onMissingHistory), /原图缺失/);
  assert.deepEqual(missing, ['old', 'photo']);
});

function loadModuleExport(relativePath, name, bindings) {
  const module = readFileSync(new URL(`../../../${relativePath}`, import.meta.url), 'utf8')
    .replace(/^import .*;\r?\n/gm, '').replace(/^export /gm, '');
  return Function(...Object.keys(bindings), `${stripTypeScriptTypes(module)}\nreturn ${name};`)(...Object.values(bindings));
}

await testAsync('新版附件清单恢复原件并改写引用，旧版缺件留下明确信息', async () => {
  const files = new Map([
    ['/source/attachments/img_sample.jpg', Buffer.from([255, 216, 255, 217])],
    ['/source/attachments/pdf_sample.pdf', Buffer.from('%PDF-1.4\n附件回归编号 1122')]
  ]);
  const directories = new Set();
  const fileIo = {
    lstatSync(path) {
      if (!files.has(path) && !directories.has(path)) throw Error('missing');
      return { isFile: () => files.has(path), isDirectory: () => directories.has(path),
        isSymbolicLink: () => false, size: files.get(path)?.length ?? 0 };
    },
    copyFile: async (source, target) => files.set(target, Buffer.from(files.get(source)))
  };
  let index = 0;
  const Attachments = loadModuleExport(`${model}impl/ArchiveAttachments.ets`, 'ArchiveAttachments',
    { fileIo, newId: prefix => `${prefix}_new_${++index}` });
  const source = [node('with-files', null, 1, { items: [
    { id: 'i', kind: 'image', fileId: '/source/attachments/img_sample.jpg' },
    { id: 'p', kind: 'file_ref', mimeType: 'application/pdf', fileId: '/source/attachments/pdf_sample.pdf' }
  ] })];
  const archiveNodes = structuredClone(source);
  const packed = [];
  const ensure = path => directories.add(path);
  const backup = new Attachments('/source/attachments', '/archive/session', ensure);
  assert.equal(await backup.pack(archiveNodes, packed), 0);
  assert.deepEqual(packed, ['img_sample.jpg', 'pdf_sample.pdf']);
  assert.deepEqual(archiveNodes[0].items.map(item => item.fileId),
    ['attachments/img_sample.jpg', 'attachments/pdf_sample.pdf']);
  const restored = [];
  const restore = new Attachments('/destination/attachments', '/archive/session', ensure);
  assert.equal(await restore.restore(archiveNodes, new Set(packed), restored), 0);
  assert.deepEqual(archiveNodes[0].items.map(item => item.fileId), restored);
  assert.equal(files.get(restored[1]).toString(), '%PDF-1.4\n附件回归编号 1122');
  assert.deepEqual(files.get(restored[0]), files.get(source[0].items[0].fileId));
  assert.equal(await restore.restore(source, new Set(), []), 2);
  assert.equal(source[0].items[0].attachmentMissing, true);
  assert.equal(source[0].items[0].fileId, undefined);
});

test('缓存有效期从前一条模型回答计算，首条和有效期内不触发过期', () => {
  const evaluate = loadMethod(`${runtime}ContextCompactor.ets`, 'evaluateCompaction');
  const profile = { modelId: 'm', providerId: 'p', contextWindow: 100000,
    cacheMissToHitRatio: 40, cacheIdleTtlSec: 300 };
  const runtimeCompactor = { host: {
    appServices: () => ({ requireContextLayer: () => ({ compactor: new CacheAwareCompactor() }) }),
    compactionPolicy: () => 'auto'
  } };
  const now = Date.now();
  const fresh = node('fresh', 'previous', now);
  const previous = node('previous', null, now - 60_000, { role: 'assistant', modelId: 'm', providerId: 'p' });
  assert.equal(evaluate.call(runtimeCompactor, profile, [fresh]).trigger, 'none');
  assert.equal(evaluate.call(runtimeCompactor, profile, [previous, fresh]).trigger, 'none');
  previous.createdAt = now - 3_600_000;
  assert.equal(evaluate.call(runtimeCompactor, profile, [previous, fresh]).trigger, 'idle_cache_expired');
});

await testAsync('100 条和 500 条回答的分支信息各只读取一次轨迹', async () => {
  const branchOptions = loadMethod(`${runtime}SessionController.ets`, 'branchOptions', { collectNodeText: () => '回答' });
  for (const count of [100, 500]) {
    const ids = Array.from({ length: count }, (_, index) => `answer-${index}`);
    const nodes = ids.flatMap((id, index) => [
      node(`user-${index}`, null), node(id, `user-${index}`, 1, { role: 'assistant' })
    ]);
    nodes.push(node('another', 'user-0', 2, { role: 'assistant' }));
    let reads = 0;
    const trajectory = { sessionNodes: async () => { reads++; return nodes; } };
    const host = { appServices: () => ({ requireModel: () => ({ trajectory }) }) };
    const groups = await branchOptions.call({ host }, 's', ids);
    assert.equal(reads, 1);
    assert.deepEqual(groups.get(ids[0]).map(option => option.childId), [ids[0], 'another']);
    assert.equal(groups.size, 1);
  }
});

test('取消编辑恢复编辑之前的文字和附件', () => {
  const page = 'chat/src/main/ets/pages/ChatPage.ets';
  const attachments = [{ id: 'draft-photo', kind: 'image' }];
  const composer = { inputText: '草稿', pendingAttachments: attachments, editingNodeId: '' };
  loadMethod(page, 'startEdit', { nodeText: () => '旧问题' }).call(composer, node('old', null));
  assert.equal(composer.inputText, '旧问题');
  assert.deepEqual(composer.pendingAttachments, []);
  loadMethod(page, 'cancelEdit').call(composer);
  assert.equal(composer.inputText, '草稿');
  assert.deepEqual(composer.pendingAttachments, attachments);
});

const protocol = 'packages/core_protocol/src/main/ets/';
const factory = `${protocol}ProtocolLayerFactory.ets`;
const { SseParser } = await tryImport(`${protocol}SseParser.ts`);
const { OpenAICompatAdapter } = await tryImport(`${protocol}adapters/OpenAICompatAdapter.ts`);
const { AnthropicAdapter } = await tryImport(`${protocol}adapters/AnthropicAdapter.ts`);
const { DeepSeekResponsesAdapter } = await tryImport(`${protocol}adapters/DeepSeekResponsesAdapter.ts`);

async function sendFixture(Adapter, frames, canceled = false, selected = {}) {
  const calls = { events: [], errors: [], done: 0, logs: [], url: '' };
  const adapter = new Adapter();
  const profile = { providerId: 'B', protocol: adapter.protocol, modelId: 'fixture-flash',
    baseUrl: 'https://service-b.invalid', assetKeyAlias: 'fixture', contextWindow: 10000, ...selected };
  const options = { systemPrompt: '系统提示样本 2904', thinkingLevel: 'off', webMode: 'off',
    clientTools: [{ name: 'fixture', description: '技能描述样本 2956', parameters: '{}' }] };
  const message = node('n', null, 1, { items: [
    { id: 't', kind: 'text', text: '用户消息样本 2918' },
    { id: 'i', kind: 'image', dataUrl: 'data:image/png;base64,U2FtcGxl', mimeType: 'image/png' }
  ] });
  const tool = node('tool-call', 'n', 2, { role: 'assistant', items: [
    { id: 'tool-1', kind: 'tool_call', toolName: 'fixture', argumentsJson: '{"v":"参数样本 2956"}' }
  ] });
  const subject = {
    createAdapter: () => adapter,
    deps: { secrets: { get: async () => '密钥样本 9921' } },
    applyAuthHeaders: loadMethod(factory, 'applyAuthHeaders'),
    logSend: loadMethod(factory, 'logSend', { DOMAIN: 0, TAG: '', hilog: { info: (...args) => calls.logs.push(args) } }),
    dispatchFrames: loadMethod(factory, 'dispatchFrames'),
    streamClient: {
      start(spec, sink) {
        calls.url = spec.url;
        calls.body = spec.bodyJson;
        for (const frame of frames) sink.onText(`data: ${typeof frame === 'string' ? frame : JSON.stringify(frame)}\n\n`);
        if (canceled) sink.onCancel();
        else sink.onEnd();
        return { finished: Promise.resolve(), cancel() {} };
      }
    }
  };
  const callbacks = {
    onEvent: event => calls.events.push(event),
    onError: (message, code, retriable) => calls.errors.push({ code, retriable }),
    onDone: () => calls.done++
  };
  const run = { isCanceled: () => false, setCanceler() {} };
  await loadMethod(factory, 'executeSend', { SseParser }).call(subject, profile, [message, tool], options, callbacks, run);
  return calls;
}

await testAsync('三类协议按结束事件完成，发送日志只含元数据', async () => {
  const inputs = [
    [OpenAICompatAdapter, '[DONE]'],
    [AnthropicAdapter, { type: 'message_stop' }],
    [DeepSeekResponsesAdapter, { type: 'response.completed', response: { status: 'completed' } }]
  ];
  for (const [Adapter, terminal] of inputs) {
    const result = await sendFixture(Adapter, [terminal]);
    assert.equal(result.done, 1);
    assert.deepEqual(result.errors, []);
    assert.match(result.url, /^https:\/\/service-b\.invalid\//);
    assert.ok(result.body.includes('用户消息样本 2918'));
    assert.ok(result.body.includes('系统提示样本 2904'));
    assert.ok(result.body.includes('参数样本 2956'));
    assert.ok(result.body.includes('U2FtcGxl'));
    assert.equal(result.logs.length, 1);
    assert.equal(result.logs[0].at(-1), 'ok');
    assert.doesNotMatch(JSON.stringify(result.logs), /样本|U2FtcGxl|service-b|fixture/);
  }
});

await testAsync('空流和半段文字可重试，兼容结束原因、主动停止与流内错误正确收尾', async () => {
  const text = { choices: [{ index: 0, delta: { content: '半句' } }] };
  for (const frames of [[], [text]]) {
    const result = await sendFixture(OpenAICompatAdapter, frames);
    assert.equal(result.done, 0);
    assert.deepEqual(result.errors, [{ code: 'stream_interrupted', retriable: true }]);
    assert.equal(result.events.some(event => event.type === 'text_delta'), frames.length > 0);
  }
  const reason = await sendFixture(OpenAICompatAdapter, [text, { choices: [{ finish_reason: 'stop' }] }]);
  assert.equal(reason.done, 1);
  const tool = await sendFixture(OpenAICompatAdapter, [
    { choices: [{ delta: { tool_calls: [{ index: 0, id: 'tool', function: { name: 'fixture', arguments: '{}' } }] } }] },
    { choices: [{ finish_reason: 'tool_calls' }] }
  ]);
  assert.equal(tool.done, 1);
  assert.ok(tool.events.some(event => event.type === 'tool_call_delta'));
  const canceled = await sendFixture(OpenAICompatAdapter, [text], true);
  assert.equal(canceled.done, 1);
  assert.equal(canceled.logs[0].at(-1), 'canceled');
  const failed = await sendFixture(OpenAICompatAdapter, [{ error: { code: '远端错误样本', message: '详细样本' } }]);
  assert.equal(failed.done, 0);
  assert.equal(failed.errors[0].code, '远端错误样本');
  assert.equal(failed.logs[0].at(-1), 'server_error');
});

const runtimeTypes = readFileSync(new URL(`../../../${runtime}RuntimeTypes.ets`, import.meta.url), 'utf8');
const errorSource = runtimeTypes.slice(runtimeTypes.indexOf('export function setRuntimeError')).replace('export ', '');
const setRuntimeError = Function(stripTypeScriptTypes(errorSource) + '\nreturn setRuntimeError;')();

await testAsync('生成运行时保存中断与停止的文字，空响应不追加助手节点', async () => {
  const executor = `${runtime}StreamTurnExecutor.ets`;
  const nodeFactory = readFileSync(new URL(`../../../${runtime}NodeFactory.ets`, import.meta.url), 'utf8');
  const buildAssistant = nodeFactory.match(/export function buildAssistantNode[\s\S]+?\n}/)[0].replace('export ', '');
  const buildAssistantNode = Function('newNodeId', 'newItemId', 'estimateNodeTokens',
    stripTypeScriptTypes(buildAssistant) + '\nreturn buildAssistantNode;')(() => 'saved', () => 'item', () => 1);
  const run = loadMethod(executor, 'runAssistantTurn', {
    setRuntimeError, buildAssistantNode, MAX_TOOL_ROUNDS: 4,
    prepareRequestPath: async path => path, estimateText: () => 1, RoundAccumulator: class {}
  });
  const user = node('user', null);
  for (const [text, stopped, errorCode, expected] of [
    ['', false, '', 'empty_response'],
    ['半句', false, 'stream_interrupted', 'stream_interrupted'],
    ['已生成内容', true, '', '']
  ]) {
    const snapshot = { errorId: 0, errorCode: '' };
    const saved = [];
    const subject = {
      host: { snapshot: () => snapshot, requestPathTo: async () => [user], notifyNow() {},
        appServices: () => ({ requireContext: () => ({ filesDir: '/fixture' }) }), metrics: () => ({}),
        appendNode: async one => saved.push(one), refreshNodes: async () => {} },
      prompts: { refreshActiveSkills: async () => {}, assembleSystemPrompt: () => ({ systemPrompt: '' }) },
      compactor: { maybeAutoCompact: async () => {} }, trimByMaxTurns: path => path, cleaner: { run: async () => [] },
      trace: { copy: () => [], collect: () => [] },
      streamOnce: async () => ({ text, stopped, errorCode, errorMessage: errorCode ? '连接提前结束' : '',
        retriable: !!errorCode, reasoning: '', toolCalls: [], webCalls: [] }),
      persistStopped: loadMethod(executor, 'persistStopped'),
      appendAssistantNode: loadMethod(executor, 'appendAssistantNode', { buildAssistantNode })
    };
    await run.call(subject, 's', { providerId: 'openai_compat', modelId: 'test' }, 'user');
    assert.deepEqual(saved.map(one => one.items[0].text), text ? [text] : []);
    assert.equal(snapshot.errorCode, expected);
    if (expected) assert.equal(snapshot.errorRetriable, true);
  }
});

await testAsync('全局与角色按服务商恢复同名模型，服务商消失时要求重选', async () => {
  const app = 'chat/src/main/ets/app/AppServices.ets';
  const { ModelCatalog } = await tryImport(`${protocol}ModelCatalog.ts`);
  const a = { providerId: 'anthropic', modelId: 'shared', enabled: true };
  const b = { providerId: 'openai_compat', modelId: 'shared', enabled: true };
  const records = [a, b];
  const catalog = new ModelCatalog({
    settings: { getString: async (key, fallback) => key === 'provider.custom.baseUrl' ? 'https://service-b.invalid' : fallback },
    models: {
      loadModels: async () => records,
      setModelEnabled: async (providerId, modelId, enabled) => {
        records.find(record => record.providerId === providerId && record.modelId === modelId).enabled = enabled;
      }
    }
  });
  const repo = new Map([['model', 'shared'], ['provider', b.providerId]]);
  const keys = { ACTIVE_MODEL: 'model', ACTIVE_PROVIDER: 'provider', ACTIVE_PROFILE: 'pair' };
  const service = {
    requireProtocol: () => ({ catalog }),
    requireModel: () => ({ repo: {
      getString: async (key, fallback) => repo.get(key) ?? fallback,
      putString: async (key, value) => repo.set(key, value)
    } }),
    resolveModelSelection: loadMethod(app, 'resolveModelSelection'),
    saveActiveProfile: loadMethod(app, 'saveActiveProfile', { SettingsKeys: keys }),
    resolveActiveProfile: loadMethod(app, 'readActiveProfile', { SettingsKeys: keys })
  };
  await catalog.init();
  assert.equal((await service.resolveActiveProfile()).providerId, b.providerId);
  assert.equal(JSON.parse(repo.get('pair')).providerId, b.providerId);
  records.reverse();
  await catalog.init();
  const snapshot = { errorId: 0 };
  const controller = {
    host: { snapshot: () => snapshot, appServices: () => service, sessionId: () => 's' },
    personaValue: b, checkHasApiKey: async () => true, hasAnyApiKey: async () => true
  };
  const refresh = loadMethod(`${runtime}SettingsController.ets`, 'refreshModel', { setRuntimeError });
  assert.equal((await refresh.call(controller)).providerId, b.providerId);
  controller.personaValue = { modelId: '', providerId: '' };
  const selected = await refresh.call(controller);
  assert.equal(selected.providerId, b.providerId);
  const sent = await sendFixture(OpenAICompatAdapter, ['[DONE]'], false, selected);
  assert.equal(new URL(sent.url).origin, 'https://service-b.invalid');
  repo.delete('pair');
  repo.delete('provider');
  await assert.rejects(service.resolveActiveProfile(), /同名模型/);
  await service.saveActiveProfile(b.providerId, b.modelId);
  await catalog.unregister(b.providerId, b.modelId);
  assert.equal(await refresh.call(controller, true), null);
  assert.equal(snapshot.errorCode, 'model_unavailable');
});

await testAsync('原生备份报告缺失和节点差异，重试仅写入上次未恢复的会话', async () => {
  const exporter = `${model}impl/SessionExporter.ets`;
  const { nodeFromJson, splitJsonLines, sessionMetaFromRaw } = await tryImport(`${model}util/NodeCodec.ts`);
  const stage = '/import';
  const manifest = stage + '/manifest.json';
  const pathFor = id => `${stage}/sessions/${id}/nodes.jsonl`;
  const metas = [['a', 2], ['b', 1], ['empty', 0]].map(([id, nodeCount]) => ({
    sessionId: id, title: id, createdAt: 1, updatedAt: 1, nodeCount
  }));
  const record = (id, nodeId, parentId) => JSON.stringify(node(nodeId, parentId, 1, { sessionId: id }));
  const files = new Map([[manifest, JSON.stringify({ format: 'chatanywhere-session-archive', version: 2, sessions: metas })],
    [pathFor('a'), record('a', 'root', null)], [pathFor('empty'), '']]);
  const inserted = [];
  const fileIo = { readTextSync: path => files.get(path) };
  const subject = {
    context: { cacheDir: '' }, nextSeq: () => 1, ensureDir() {}, removeDirQuietly() {},
    collectFiles: (_, name) => [...files.keys()].filter(path => path.endsWith('/' + name)),
    exists: path => path === 'fixture.zip' || files.has(path),
    repo: { getSession: async id => inserted.find(meta => meta.sessionId === id) ?? null },
    archive: { insertArchiveSession: async meta => inserted.push(meta) },
    attachments: () => ({ restore: async () => 0 })
  };
  const bindings = {
    ARCHIVE_FORMAT: 'chatanywhere-session-archive', ARCHIVE_VERSION: 2, MANIFEST_FILE: 'manifest.json',
    SESSIONS_DIR: 'sessions', NODES_FILE: 'nodes.jsonl', safeSegment: id => id, fileIo,
    nodeFromJson, splitJsonLines, sessionMetaFromRaw, MAX_NODES_PER_SESSION: 50000,
    zlib: { decompressFile: async () => {} }, hilog: { info() {}, error() {} }, DOMAIN: 0, TAG: ''
  };
  for (const name of ['importZip', 'loadManifest', 'importNativeSessions', 'importOneFile',
    'guessSessionIdFromPath', 'deriveMeta', 'sumTokens', 'repairParents']) {
    subject[name] = loadMethod(exporter, name, bindings);
  }
  subject.remapNodes = () => null;
  const result = await subject.importZip('fixture.zip');
  assert.deepEqual(result.sessions.map(meta => meta.sessionId), ['empty']);
  assert.deepEqual(result.issues.map(issue => [issue.sessionId, issue.kind]), [['a', 'partial'], ['b', 'missing']]);
  assert.match(result.issues[0].message, /1\/2/);
  files.set(pathFor('a'), [record('a', 'root', null), record('a', 'reply', 'root')].join('\n'));
  files.set(pathFor('b'), record('b', 'root', null));
  const retried = await subject.importZip('fixture.zip', result.issues.map(issue => issue.sessionId));
  assert.deepEqual(retried.issues, []);
  assert.deepEqual(inserted.map(meta => meta.sessionId), ['empty', 'a', 'b']);
  files.clear();
  files.set(pathFor('legacy'), record('legacy', 'legacy-node', null));
  subject.deriveMeta = loadMethod(exporter, 'deriveMeta', { nodePreview: () => '旧历史' });
  const legacy = await subject.importZip('fixture.zip');
  assert.deepEqual(legacy.sessions.map(meta => meta.sessionId), ['legacy']);
  assert.equal(legacy.issues.length, 0);
  assert.match(legacy.warnings[0], /缺少 manifest/);
});

await testAsync('摘要命中返回全文且无分支写入，深层历史仅写入实际改变的分支', async () => {
  const session = `${runtime}SessionController.ets`;
  const { groupByParent, memoryCheckpoint, pickDefaultChild } = await tryImport(`${model}util/TrajectoryLogic.ts`);
  const chain = Array.from({ length: 500 }, (_, i) => node(`n${i}`, i === 0 ? null : `n${i - 1}`, i + 1));
  const other = node('other', 'n0', 1);
  const summary = node('summary', null, 1, { items: [{ kind: 'checkpoint_summary', text: '摘要关键词' }] });
  const nodes = [...chain, other, summary];
  const written = [];
  const trajectory = {
    sessionNodes: async () => nodes,
    resolveRootActiveId: async () => 'n0',
    rememberActiveChild: (_, parent, child) => { nodes.find(n => n.nodeId === parent).activeChildId = child; },
    repo: { setActivePath: async (_, changes) => written.push(...changes) },
    activatePath: loadMethod(`${model}TrajectoryStore.ets`, 'activatePath', { groupByParent, memoryCheckpoint, pickDefaultChild })
  };
  const ctl = {
    host: { appServices: () => ({ requireModel: () => ({ trajectory }) }) }, sessionIdValue: 's',
    pathTo: loadMethod(session, 'pathTo'), refreshNodes: async () => {}
  };
  const activate = loadMethod(session, 'activatePathTo').bind(ctl);
  assert.equal(await activate('summary'), '摘要关键词');
  assert.equal(await activate('n499'), null);
  assert.deepEqual(written, []);
  await activate('other');
  assert.deepEqual(written, [{ parentId: 'n0', childId: 'other' }]);
  assert.equal(resolveActiveLeafId(nodes, 'n0'), 'other');
});

await testAsync('新会话清除上一段恢复动作，相同错误获得新 ID', async () => {
  const session = `${runtime}SessionController.ets`;
  const snap = { sessionId: 'A', errorId: 0, noticeMessage: 'A 的提醒' };
  setRuntimeError(snap, '附件不可读', 'attachment_read', false, 'node-a', 'item-a');
  const closedId = snap.errorId;
  const repo = { createSession: async () => ({ sessionId: 'B', title: 'B' }), putString: async () => {} };
  const host = { appServices: () => ({ requireModel: () => ({ repo }) }), snapshot: () => snap,
    metrics: () => ({}), resetTurnTrace() {}, applyPersonaDefaults: async () => {} };
  await loadMethod(session, 'createNewSessionInternal', {
    setRuntimeError, DEFAULT_TITLE: '新对话', SettingsKeys: { LAST_SESSION_ID: 'last' }
  }).call({ host }, null);
  assert.equal(snap.sessionId, 'B');
  assert.deepEqual([snap.errorMessage, snap.errorCode, snap.attachmentNodeId, snap.attachmentItemId, snap.noticeMessage],
    ['', '', '', '', '']);
  setRuntimeError(snap, '附件不可读', 'attachment_read', false, 'node-b', 'item-b');
  assert.notEqual(snap.errorId, closedId);
  const isCurrent = loadMethod('chat/src/main/ets/pages/ChatPage.ets', 'isCurrentError');
  const page = { runtime: { currentSessionId: () => 'B' }, snapshot: snap };
  assert.equal(isCurrent.call(page, 'A', closedId), false);
  assert.equal(isCurrent.call(page, 'B', snap.errorId), true);
});

summarize();
