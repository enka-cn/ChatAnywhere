/**
 * 图片请求投影（v3.9：DeepSeek / OpenAI 兼容 / Anthropic + 脱敏日志）
 *
 * Node 直跑 prepare 产物（adapters/*.ts 与 util/RequestLog.ts 均为纯逻辑）。
 * 覆盖三大断层：
 * 1) 沙箱路径 `file://media/...` 绝不能进请求体（DeepSeek 会当非法 item/空输入）；
 * 2) dataUrl 只在运行期临时注入，适配器按厂商投影为 input_image/image_url/base64 source；
 * 3) 请求日志脱敏：Base64 原文/长 token 替换为 `(redacted,len=N)`，保留 JSON 结构。
 */
import { test, assert, skip, summarize } from './_harness.mjs';
import { tryImport, missingReason } from './_paths.mjs';

const DEEPSEEK_P = 'packages/core_protocol/src/main/ets/adapters/DeepSeekResponsesAdapter.ts';
const OPENAI_P = 'packages/core_protocol/src/main/ets/adapters/OpenAICompatAdapter.ts';
const ANTHROPIC_P = 'packages/core_protocol/src/main/ets/adapters/AnthropicAdapter.ts';
const LOG_P = 'packages/core_protocol/src/main/ets/util/RequestLog.ts';

const [deepMod, openaiMod, anthMod, logMod] = await Promise.all([
  tryImport(DEEPSEEK_P), tryImport(OPENAI_P), tryImport(ANTHROPIC_P), tryImport(LOG_P)
]);

function profile(over = {}) {
  return {
    providerId: 'deepseek',
    modelId: 'deepseek-flash',
    protocol: 'deepseek_responses',
    baseUrl: 'https://api.deepseek.com',
    assetKeyAlias: 'deepseek_key',
    contextWindow: 1000000,
    cacheMissToHitRatio: 50,
    cacheIdleTtlSec: 3600,
    supportsServerWebTools: true,
    supportsThinking: true,
    supportsJsonSchema: true,
    label: '深度求索·极速',
    ...over
  };
}
const node = (role, items) => ({ nodeId: 'n1', parentId: null, sessionId: 's1', role, items, tokenEstimate: 10, createdAt: 1 });
const textItem = { id: 't1', kind: 'text', text: '这张图片里是什么？' };
const imageItem = (over = {}) => ({ id: 'img1', kind: 'image', mimeType: 'image/jpeg', ...over });
const options = { thinkingLevel: 'quick', webMode: 'off' };
const DATA_URL = 'data:image/jpeg;base64,AAAA';
const parse = (spec) => JSON.parse(spec.bodyJson);

// ============================== DeepSeek ==============================
if (!deepMod) {
  skip('DeepSeek 图片投影（全部用例）', missingReason(DEEPSEEK_P));
} else {
  const deep = new deepMod.DeepSeekResponsesAdapter();
  const dsBody = (items, p = profile()) => parse(deep.buildRequest(p, [node('user', items)], options));
  const contentOf = (body) => (body.input || []).find((it) => it.type === 'message').content;

  test('[DeepSeek] dataUrl → input_image/image_url，且请求体不含 file://', () => {
    const body = dsBody([textItem, imageItem({ dataUrl: DATA_URL })]);
    const content = contentOf(body);
    const img = content.find((it) => it.type === 'input_image');
    assert.ok(img, '缺少 input_image：' + JSON.stringify(content));
    assert.equal(img.image_url, DATA_URL);
    assert.equal(img.file_id, undefined, '有 dataUrl 时不应再带 file_id');
    assert.ok(!JSON.stringify(body).includes('file://'), '请求体出现 file://');
    assert.ok(content.some((it) => it.type === 'input_text' && it.text === textItem.text), '同条 user text 丢失');
  });

  test('[DeepSeek] file-api-123 → file_id（Files API 语义）', () => {
    const content = contentOf(dsBody([textItem, imageItem({ fileId: 'file-api-123' })]));
    const img = content.find((it) => it.type === 'input_image');
    assert.ok(img, '缺少 input_image');
    assert.equal(img.file_id, 'file-api-123');
    assert.equal(img.image_url, undefined, 'file-api- 不应走 image_url');
  });

  test('[DeepSeek] file://media 且无 dataUrl → 不出现 file://，降级文字占位且 text 保留', () => {
    const body = dsBody([textItem, imageItem({ fileId: 'file://media/Photo/123' })]);
    const raw = JSON.stringify(body);
    assert.ok(!raw.includes('file://'), '请求体仍出现 file://');
    const content = contentOf(body);
    assert.ok(!content.some((it) => it.type === 'input_image'), '非法 file:// 仍被投影为图片');
    const texts = content.filter((it) => it.type === 'input_text').map((it) => it.text);
    assert.equal(texts.length, 2, JSON.stringify(texts));
    assert.equal(texts[0], textItem.text, '原文 text 未保留');
    assert.ok(texts[1].includes('图片'), '缺少图片降级占位：' + texts[1]);
  });

  test('[DeepSeek] 视觉能力判断大小写不敏感：DeepSeek-V4.1-Flash → image_url 存在', () => {
    for (const modelId of ['DeepSeek-V4.1-Flash', 'deepseek-v4.1-flash', 'DEEPSEEK-FLASH']) {
      const content = contentOf(dsBody([textItem, imageItem({ dataUrl: DATA_URL })], profile({ modelId })));
      assert.ok(content.some((it) => it.type === 'input_image'),
        `${modelId} 未被识别为视觉模型（误判为无视觉能力）`);
    }
    // 非 flash 模型仍降级文字（保守，避免对非视觉模型发图）
    const nonFlash = contentOf(dsBody([textItem, imageItem({ dataUrl: DATA_URL })], profile({ modelId: 'deepseek-v4-pro' })));
    assert.ok(!nonFlash.some((it) => it.type === 'input_image'), '非视觉模型不应收到 input_image');
  });
}

// ============================== OpenAI 兼容 ==============================
if (!openaiMod) {
  skip('OpenAI 兼容图片投影（全部用例）', missingReason(OPENAI_P));
} else {
  const openai = new openaiMod.OpenAICompatAdapter();
  const p = profile({ providerId: 'openai_compat', modelId: 'gpt-4o', protocol: 'openai_chat', baseUrl: 'https://api.openai.com/v1' });
  const body = parse(openai.buildRequest(p, [node('user', [textItem, imageItem({ dataUrl: DATA_URL })])], options));

  test('[OpenAI] user content parts：text + image_url.url=data:image/...，无 file://', () => {
    const msg = (body.messages || []).find((m) => m.role === 'user');
    assert.ok(msg && Array.isArray(msg.content), 'messages 结构异常：' + JSON.stringify(body.messages));
    const textPart = msg.content.find((part) => part.type === 'text');
    assert.ok(textPart && textPart.text === textItem.text, '缺少 text part');
    const imagePart = msg.content.find((part) => part.type === 'image_url');
    assert.ok(imagePart, '缺少 image_url part');
    assert.equal(imagePart.image_url.url, DATA_URL);
    assert.ok(!JSON.stringify(body).includes('file://'), '请求体出现 file://');
  });

  test('[OpenAI] 仅 file:// 无 dataUrl → 文字占位且正文 text 仍保留', () => {
    const b = parse(openai.buildRequest(p, [node('user', [textItem, imageItem({ fileId: 'file://media/Photo/9' })])], options));
    const raw = JSON.stringify(b);
    assert.ok(!raw.includes('file://'), '请求体出现 file://');
    const msg = (b.messages || []).find((m) => m.role === 'user');
    // OpenAI 适配器对单条纯文字会折叠成 string content，多 part 时才是数组
    const texts = Array.isArray(msg.content)
      ? msg.content.filter((part) => part.type === 'text').map((part) => part.text)
      : [msg.content];
    assert.ok(texts.some((t) => t === textItem.text || String(t).includes(textItem.text)), '正文 text 未保留');
    assert.ok(texts.some((t) => String(t).includes('图片')), '缺少图片占位提示');
    if (Array.isArray(msg.content)) {
      assert.ok(!msg.content.some((part) => part.type === 'image_url'), '非法 file:// 仍生成 image_url');
    }
  });
}

// ============================== Anthropic ==============================
if (!anthMod) {
  skip('Anthropic 图片投影（全部用例）', missingReason(ANTHROPIC_P));
} else {
  const anthropic = new anthMod.AnthropicAdapter();
  const p = profile({ providerId: 'anthropic', modelId: 'claude-x', protocol: 'anthropic_messages', baseUrl: 'https://api.anthropic.com' });
  const body = parse(anthropic.buildRequest(p, [node('user', [textItem, imageItem({ dataUrl: DATA_URL })])], options));

  test('[Anthropic] image block source.type=base64、data=纯 base64、media_type=image/jpeg', () => {
    const msg = (body.messages || []).find((m) => m.role === 'user');
    assert.ok(msg && Array.isArray(msg.content), 'messages 结构异常：' + JSON.stringify(body.messages));
    assert.ok(msg.content.some((part) => part.type === 'text' && part.text === textItem.text), '缺少 text block');
    const img = msg.content.find((part) => part.type === 'image');
    assert.ok(img, '缺少 image block');
    assert.equal(img.source.type, 'base64');
    assert.equal(img.source.media_type, 'image/jpeg');
    assert.equal(img.source.data, 'AAAA', 'base64 data 应去掉 data:image/ 前缀');
    assert.ok(!img.source.data.includes('data:image'), 'base64 data 仍带前缀');
    assert.ok(!JSON.stringify(body).includes('file://'), '请求体出现 file://');
  });

  test('[Anthropic] file:// 无 dataUrl → 不生成 image block，文字占位且正文保留', () => {
    const b = parse(anthropic.buildRequest(p, [node('user', [textItem, imageItem({ fileId: 'file://media/Photo/9' })])], options));
    const raw = JSON.stringify(b);
    assert.ok(!raw.includes('file://'), '请求体出现 file://');
    const msg = (b.messages || []).find((m) => m.role === 'user');
    assert.ok(!msg.content.some((part) => part.type === 'image'), '非法 file:// 仍生成 image block');
    assert.ok(msg.content.some((part) => part.type === 'text' && part.text === textItem.text), '正文 text 未保留');
  });

  test('[Anthropic] PDF 以 document 块发送，正文和文件内容均保留', () => {
    const bytes = Buffer.from('%PDF-1.7\n唯一编号 1122');
    const item = { id: 'pdf', kind: 'file_ref', mimeType: 'application/pdf', fileId: '/sandbox/private.pdf',
      dataUrl: `data:application/pdf;base64,${bytes.toString('base64')}` };
    const body = parse(anthropic.buildRequest(p, [node('user', [textItem, item])], options));
    const document = body.messages[0].content.find(part => part.type === 'document');
    assert.equal(document.source.type, 'base64');
    assert.equal(document.source.media_type, 'application/pdf');
    assert.deepEqual(Buffer.from(document.source.data, 'base64'), bytes);
    assert.ok(!JSON.stringify(body).includes(item.fileId));
  });
}

// ============================== 日志脱敏 ==============================
if (!logMod || !logMod.redactRequestForLog) {
  skip('请求日志脱敏（全部用例）', missingReason(LOG_P));
} else {
  const { redactRequestForLog } = logMod;

  test('脱敏：短 Base64 文档也不会进入请求日志', () => {
    const base64 = Buffer.from('%PDF-1.7').toString('base64');
    const logged = redactRequestForLog(JSON.stringify({ type: 'document', source: { type: 'base64', data: base64 } }));
    assert.ok(!logged.includes(base64));
    assert.ok(logged.includes('document'));
  });

  test('脱敏：data:image 大 Base64 → (redacted,len=N)，保留 input_image 结构与正文', () => {
    const body = JSON.stringify({
      input: [{
        role: 'user', content: [
          { type: 'input_text', text: '这张图片里是什么？' },
          { type: 'input_image', image_url: 'data:image/jpeg;base64,' + 'A'.repeat(2000) }
        ]
      }]
    });
    const out = redactRequestForLog(body);
    assert.ok(out.includes('input_image'), '脱敏后丢失 input_image 结构');
    assert.ok(out.includes('(redacted,len='), '缺少 (redacted,len=N) 标记');
    assert.ok(!out.includes('data:image'), '脱敏后仍含 data:image');
    assert.ok(!/[A-Za-z0-9+/=]{300,}/.test(out), '脱敏后仍有 300+ 连续 base64 长串');
    assert.ok(out.length < 4000 && out.length < body.length, '脱敏未显著缩短');
    assert.ok(out.includes('这张图片里是什么？'), '正文 text 未保留');
  });

  test('脱敏：长 token（≥300 连续字母数字）替换；短 token 保留', () => {
    const longToken = 'a'.repeat(500);
    const body = `{"model":"m","api_key":"${longToken}","short":"abc123"}`;
    const out = redactRequestForLog(body);
    assert.ok(!out.includes(longToken), '长 token 未脱敏');
    assert.ok(out.includes('(redacted,len=500)'), '长 token 替换长度不对');
    assert.ok(out.includes('abc123'), '短 token 被误伤');
  });

  test('脱敏：超 4000 字符截断并追加 truncated 标记；空串/普通 JSON 不抛错', () => {
    const long = '字'.repeat(5000);
    const body = JSON.stringify({ text: long });
    const out = redactRequestForLog(body);
    assert.ok(out.length <= 4200, `截断后长度异常：${out.length}`);
    assert.ok(out.includes('(truncated,total='), '缺少截断标记');
    assert.equal(redactRequestForLog(''), '');
    assert.equal(redactRequestForLog('{"a":1}'), '{"a":1}');
  });
}

summarize();
