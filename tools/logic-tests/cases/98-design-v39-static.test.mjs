/**
 * v3.9 图片发送链路静态门禁（沙箱编码 / dataUrl 注入 / 三厂商投影 / 脱敏日志）
 *
 * 三大断层：
 * 1) 相册 `file://media/...` 不能直接当 file_id 发送 → ChatPage 先 `ImageEncoder.importToSandbox`
 *    （fileIo 读盘 + ImageKit ≤1920 等比缩放 + JPEG q85 + 写 filesDir/attachments），RDB 只存沙箱路径；
 * 2) 发包前 `StreamTurnExecutor.prepareRequestPath` 深拷贝节点并注入 `dataUrl`（临时字段不落库），
 *    图片读取失败抛中文错误中止发包，工具多轮按 fileId 复用缓存；日志脱敏不打印 Base64；
 * 3) 三厂商投影：DeepSeek input_image(image_url/file_id)、OpenAI image_url part、Anthropic base64 source，
 *    且绝不出现 `file://`；`RequestLog.redactRequestForLog` 在 ProtocolLayerFactory 统一脱敏。
 */
import { test, assert, summarize } from './_harness.mjs';
import { readdirSync, readFileSync, statSync, existsSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { verifyCodeMathColors } from './_theme.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '..', '..', '..');
const CHAT_ETS = path.join(REPO, 'chat', 'src', 'main', 'ets');
const RES = path.join(REPO, 'chat', 'src', 'main', 'resources');
const SKIP_DIRS = new Set(['oh_modules', 'build', 'node_modules']);

function walk(dir, exts) {
  const out = [];
  for (const name of readdirSync(dir)) {
    const full = path.join(dir, name);
    const st = statSync(full);
    if (st.isDirectory()) {
      if (SKIP_DIRS.has(name)) continue;
      out.push(...walk(full, exts));
    } else if (exts.test(name)) {
      out.push(full);
    }
  }
  return out;
}
const read = (p) => readFileSync(p, 'utf8');
const exists = (p) => existsSync(p);
const count = (text, re) => (text.match(re) || []).length;

// ---------------------------------------------------------------------------
// 1) 沙箱导入与编码
// ---------------------------------------------------------------------------
test('ImageEncoder：fileIo 读盘 + ImageKit 最长边≤1920 等比缩放 + JPEG q85 + Base64 dataURL', () => {
  const p = path.join(CHAT_ETS, 'util', 'ImageEncoder.ets');
  assert.ok(exists(p), '缺少 util/ImageEncoder.ets');
  const text = read(p);
  for (const marker of ['fileIo', 'image.createImageSource', 'createPixelMap', 'packToData',
    'Base64Helper', 'MAX_EDGE: number = 1920', 'JPEG_QUALITY: number = 85',
    'static async importToSandbox(', 'static async toDataUrl(', 'static stripScheme(']) {
    assert.ok(text.includes(marker), `ImageEncoder 缺少 ${marker}`);
  }
  assert.ok(text.includes('data:image/jpeg;base64,'), '缺少 JPEG dataURL 前缀');
  assert.ok(text.includes('filesDir') && text.includes('attachments'), '未写入沙箱 attachments 目录');
  assert.ok(text.includes('quality: JPEG_QUALITY'), 'packToData 未使用 JPEG_QUALITY');
  console.log('  证据：fileIo/ImageSource/createPixelMap/packToData/Base64Helper + 1920/85 + importToSandbox/toDataUrl/stripScheme');
});

test('ChatPage：pickImages 逐张 ImageEncoder.importToSandbox → addAttachment(sandboxPath,image)，file://media 不入 AttachmentRef', () => {
  const p = path.join(CHAT_ETS, 'pages', 'ChatPage.ets');
  const text = read(p);
  assert.ok(text.includes("import { ImageEncoder } from '../util/ImageEncoder';"), '未 import ImageEncoder');
  const start = text.indexOf('private async pickImages');
  assert.ok(start >= 0, '缺少 pickImages');
  const end = text.indexOf('private async pickFiles', start);
  const block = text.slice(start, end > start ? end : start + 4000);
  assert.ok(block.includes('ImageEncoder.importToSandbox('), 'pickImages 未调用 importToSandbox');
  assert.ok(block.includes("this.addAttachment(sandboxPath, 'image')"), '未把沙箱路径加入附件');
  assert.ok(!block.includes("addAttachment(uri, 'image')"), '仍把相册 file://media URI 直接加入附件');
  assert.ok(block.includes('图片读取失败'), '单张失败缺少中文提示');
  assert.ok(block.includes('this.toast('), '失败未 toast 提示且不中断其它');
  // mimeType 统一 image/jpeg
  const addStart = text.indexOf('private addAttachment');
  const addBlock = text.slice(addStart, addStart + 1200);
  assert.ok(addBlock.includes("'image/jpeg'"), '图片 mimeType 未固定 image/jpeg');
  console.log('  证据：pickImages → importToSandbox → addAttachment(sandboxPath,image) + 失败 toast，mimeType image/jpeg');
});

test('数据契约：CanonicalItem.dataUrl 为临时字段，NodeFactory 只把附件路径存 fileId（不存 Base64）', () => {
  const types = read(path.join(REPO, 'packages', 'core_model', 'src', 'main', 'ets', 'interfaces', 'ModelTypes.ets'));
  assert.ok(/dataUrl\?: string;/.test(types), 'CanonicalItem 缺少 dataUrl?');
  assert.ok(types.includes('不落库'), 'dataUrl 未标注「不落库」语义');
  const factory = read(path.join(CHAT_ETS, 'model', 'runtime', 'NodeFactory.ets'));
  assert.ok(factory.includes('fileId: ref.uri') || /fileId:\s*ref\.uri/.test(factory), 'NodeFactory 未把附件路径存 fileId');
  assert.ok(!/base64/i.test(factory), 'NodeFactory 不应存 Base64');
  console.log('  证据：CanonicalItem.dataUrl?（不落库）；NodeFactory 存 fileId=附件路径，无 Base64');
});

// ---------------------------------------------------------------------------
// 2) 运行时注入与中止
// ---------------------------------------------------------------------------
test('StreamTurnExecutor：nodeFromJson(nodeToJson()) 克隆 + ImageEncoder.toDataUrl + 失败中止文案 + 脱敏结构日志', () => {
  const p = path.join(CHAT_ETS, 'model', 'runtime', 'StreamTurnExecutor.ets');
  assert.ok(exists(p), '缺少 StreamTurnExecutor.ets');
  const text = read(p);
  assert.ok(text.includes('nodeFromJson(nodeToJson('), '缺少 nodeFromJson(nodeToJson()) 请求专用深拷贝');
  assert.ok(text.includes('ImageEncoder.toDataUrl('), '缺少 ImageEncoder.toDataUrl 注入');
  assert.ok(text.includes('图片读取失败'), '缺少「图片读取失败」中止文案');
  assert.ok(text.includes('imageCache') || text.includes('imageCache.'), '缺少同轮图片缓存（工具循环复用）');
  // 脱敏日志：只打 role/kind/文本长度/dataUrl 长度
  assert.ok(text.includes('logRequestStructure'), '缺少 logRequestStructure');
  for (const marker of ['text.len=', 'dataUrl.len=', 'role=', 'items=']) {
    assert.ok(text.includes(marker), `脱敏日志缺少 ${marker}`);
  }
  assert.ok(!text.includes('dataUrl) === undefined ?'), '日志疑似打印 dataUrl 原文');
  assert.ok(!/hilog\.[a-z]+\([^;]*item\.dataUrl(?!\.length)/.test(text), '日志可能打印 dataUrl 原文（非 length）');
  console.log('  证据：深拷贝克隆 + toDataUrl 注入 + 图片读取失败中止 + imageCache 复用 + 只打 text.len/dataUrl.len 的脱敏日志');
});

// ---------------------------------------------------------------------------
// 3) 三厂商投影 + 统一脱敏日志
// ---------------------------------------------------------------------------
test('Adapters：DeepSeek 大小写不敏感视觉判定 + file-api- + image_url；OpenAI image_url；Anthropic base64/media_type', () => {
  const ds = read(path.join(REPO, 'packages', 'core_protocol', 'src', 'main', 'ets', 'adapters', 'DeepSeekResponsesAdapter.ets'));
  assert.ok(ds.includes("modelId.toLowerCase().indexOf('flash')"), 'DeepSeek 视觉判定未大小写不敏感');
  assert.ok(ds.includes("'file-api-'"), 'DeepSeek 缺少 file-api- 判定');
  assert.ok(ds.includes("'input_image'") && ds.includes("'image_url'"), 'DeepSeek 缺少 input_image/image_url 投影');
  assert.ok(ds.includes('isDispatchableImageUrl'), 'DeepSeek 缺少图片 URL 可下发判定（含 file:// 拒绝）');

  const oa = read(path.join(REPO, 'packages', 'core_protocol', 'src', 'main', 'ets', 'adapters', 'OpenAICompatAdapter.ets'));
  assert.ok(oa.includes("'image_url'"), 'OpenAI 缺 image_url part');
  assert.ok(oa.includes('imageUrlPart('), 'OpenAI 缺少 imageUrlPart');
  assert.ok(oa.includes("'data:image/'"), 'OpenAI 未识别 data:image 前缀');

  const an = read(path.join(REPO, 'packages', 'core_protocol', 'src', 'main', 'ets', 'adapters', 'AnthropicAdapter.ets'));
  assert.ok(an.includes("'base64'") && an.includes("'media_type'"), 'Anthropic 缺 base64/media_type source');
  assert.ok(an.includes('mediaTypeOf('), 'Anthropic 缺少 mediaType 解析');
  assert.ok(an.includes("dataUrl.indexOf('data:image/') !== 0"), 'Anthropic 未拒绝非 data:image 的地址');
  console.log('  证据：DeepSeek toLowerCase/file-api-/image_url；OpenAI image_url part；Anthropic base64 source + media_type');
});

test('RequestLog：纯逻辑脱敏（redacted,len=N / 4000 截断）且被 ProtocolLayerFactory.send 调用', () => {
  const logPath = path.join(REPO, 'packages', 'core_protocol', 'src', 'main', 'ets', 'util', 'RequestLog.ets');
  assert.ok(exists(logPath), '缺少 util/RequestLog.ets');
  const log = read(logPath);
  assert.ok(log.includes('export function redactRequestForLog('), '缺少 redactRequestForLog');
  assert.ok(log.includes('(redacted,len='), '缺少 (redacted,len=N) 替换');
  assert.ok(log.includes('(truncated,total=') || log.includes('truncated,total'), '缺少 4000 截断标记');
  assert.ok(log.includes('IMAGE_URL_MIN_LENGTH') && log.includes('LONG_TOKEN_MIN_LENGTH'), '缺少脱敏阈值常量');
  const factory = read(path.join(REPO, 'packages', 'core_protocol', 'src', 'main', 'ets', 'ProtocolLayerFactory.ets'));
  assert.ok(factory.includes('redactRequestForLog('), 'ProtocolLayerFactory 未调用 redactRequestForLog');
  assert.ok(factory.includes('send body=') || factory.includes('send body'), '缺少发包脱敏日志输出');
  console.log('  证据：RequestLog 纯逻辑 + (redacted,len=N)/truncated + ProtocolLayerFactory.send 调用');
});

// ---------------------------------------------------------------------------
// 4) 颜色基线（v3.9 不应改色）与纪律
// ---------------------------------------------------------------------------
test('颜色仍 64 键且 12 个 code/math 精确值不变；violet/pink/effort 保留', () => {
  const load = (mode) => JSON.parse(read(path.join(RES, mode, 'element', 'color.json')));
  const base = load('base');
  const dark = load('dark');
  const bk = base.color.map((c) => c.name);
  const dk = dark.color.map((c) => c.name);
  assert.equal(bk.length, 64, `base 颜色键 ${bk.length} ≠ 64（v3.9 不应改色）`);
  assert.equal(dk.length, 64, `dark 颜色键 ${dk.length} ≠ 64`);
  assert.deepEqual([...bk].sort(), [...dk].sort(), '深浅色键集合不一致');
  verifyCodeMathColors(assert, base, dark);
  console.log('  证据：64 键一致，12 个 code/math 精确值不变（v3.9 无新增色键）');
});

test('纪律：全仓 UI 无新增硬编码色值（LanEditorServer 模板豁免）、教学文案 0、@Builder 按值传参 0', () => {
  const keywords = ['小提示', '聊两句就', '会先在心里推理', '要不要联网', '问题想多深', '当前构建未启用', '端侧小脚本'];
  const files = walk(CHAT_ETS, /\.(ets|ts)$/);
  const offenders = [];
  for (const file of files) {
    const text = read(file);
    if (/#[0-9A-Fa-f]{6,8}\b/.test(text) && !/bridge[/\\]LanEditorServer\.ets$/.test(file)) {
      offenders.push(`${path.relative(CHAT_ETS, file)} 含硬编码色值`);
    }
    const hits = keywords.filter((k) => text.includes(k));
    if (hits.length > 0) offenders.push(`${path.relative(CHAT_ETS, file)} 含教学文案 ${hits.join(',')}`);
  }
  assert.deepEqual(offenders, [], offenders.join('\n'));
  for (const file of files) {
    assert.ok(!/@Builder\s+vendorCard\s*\(/.test(read(file)), `${path.relative(CHAT_ETS, file)} 出现按值传参 @Builder vendorCard`);
  }
  console.log(`  证据：${files.length} 个 UI 文件仅 LanEditorServer HTML 模板含色值（豁免）；教学文案 0；@Builder 按值传参 0`);
});

summarize();
