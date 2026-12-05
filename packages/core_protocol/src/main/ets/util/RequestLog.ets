/**
 * 请求体日志脱敏（纯逻辑，零平台依赖，可被 QA Node 直接跑）。
 *
 * 背景（v3.9）：图片以 Data URL（`data:image/jpeg;base64,...`）临时注入请求体，
 * Base64 动辄数百 KB。**绝不能把 Base64 原文、API Key、长 token 打进日志**。
 *
 * 规则：
 * 1. `data:image/...` 且整段（到下一个双引号为止）≥ 120 字符 → 替换成 `(redacted,len=N)`；
 * 2. 任意连续 `[A-Za-z0-9+/=]` 长串 ≥ 300 字符（Base64 / 长 token / 长 id）→ `(redacted,len=N)`；
 * 3. 结果最长 4000 字符，超出截断并追加 `…(truncated,total=N)`。
 * 保留 JSON 结构（键名、逗号、括号不参与替换），便于人眼核对请求形状。
 *
 * 实现刻意不用正则字面量：ArkTS 对 RegExp 支持有限，手写扫描更稳且可单测。
 */

/** 图片 Data URL 的脱敏阈值（字符数）。 */
const IMAGE_URL_MIN_LENGTH: number = 120;
/** 连续 Base64/长 token 的脱敏阈值（字符数）。 */
const LONG_TOKEN_MIN_LENGTH: number = 300;
/** 日志正文最大长度。 */
const MAX_LOG_LENGTH: number = 4000;

function isTokenChar(ch: string): boolean {
  if (ch.length === 0) {
    return false;
  }
  const code: number = ch.charCodeAt(0);
  // 0-9
  if (code >= 48 && code <= 57) {
    return true;
  }
  // A-Z
  if (code >= 65 && code <= 90) {
    return true;
  }
  // a-z
  if (code >= 97 && code <= 122) {
    return true;
  }
  return ch === '+' || ch === '/' || ch === '=';
}

/** 把 `data:image/...` 到下一个双引号的整段（超阈值时）替换成 `(redacted,len=N)`。 */
function redactImageDataUrls(text: string): string {
  let out: string = '';
  let index: number = 0;
  while (index < text.length) {
    const marker: number = text.indexOf('data:image/', index);
    if (marker < 0) {
      out += text.substring(index);
      break;
    }
    out += text.substring(index, marker);
    const quote: number = text.indexOf('"', marker);
    const end: number = quote < 0 ? text.length : quote;
    const segment: string = text.substring(marker, end);
    if (segment.length >= IMAGE_URL_MIN_LENGTH) {
      out += `(redacted,len=${segment.length})`;
    } else {
      out += segment;
    }
    index = end;
  }
  return out;
}

/** 把连续 ≥300 字符的 Base64/长 token 替换成 `(redacted,len=N)`。 */
function redactLongTokenRuns(text: string): string {
  let out: string = '';
  let index: number = 0;
  while (index < text.length) {
    if (!isTokenChar(text.charAt(index))) {
      out += text.charAt(index);
      index++;
      continue;
    }
    let end: number = index;
    while (end < text.length && isTokenChar(text.charAt(end))) {
      end++;
    }
    const runLength: number = end - index;
    if (runLength >= LONG_TOKEN_MIN_LENGTH) {
      out += `(redacted,len=${runLength})`;
    } else {
      out += text.substring(index, end);
    }
    index = end;
  }
  return out;
}

/**
 * 替换请求体中的部分二进制字段和长串，普通文本仍会保留。
 * @deprecated 发送日志只记录元数据。
 * @param bodyJson Adapter 产出的请求 JSON 文本
 */
export function redactRequestForLog(bodyJson: string): string {
  if (bodyJson === undefined || bodyJson === null) {
    return '';
  }
  const totalLength: number = bodyJson.length;
  let out: string = redactImageDataUrls(bodyJson);
  out = out.replace(/"data":"[A-Za-z0-9+/=]+"/g, '"data":"(redacted)"');
  out = redactLongTokenRuns(out);
  if (out.length > MAX_LOG_LENGTH) {
    out = out.substring(0, MAX_LOG_LENGTH) + `…(truncated,total=${totalLength})`;
  }
  return out;
}
