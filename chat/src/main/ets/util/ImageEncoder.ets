/**
 * 图片读盘与压缩编码（v3.9）。
 *
 * 背景：鸿蒙相册返回的是本地 `file://media/Photo/...` URI，绝不能直接当服务端
 * `file_id` 发送（DeepSeek 只认 Files API 的 `file-api-...`）。发送前必须：
 *   1) 把相册图片读入应用沙箱（避免临时授权失效）；
 *   2) 按最长边 ≤1920px 等比缩放并压成 JPEG（quality 85），防请求体超限；
 *   3) Base64 编码为 `data:image/jpeg;base64,...`，由各厂商 Adapter 投影。
 *
 * RDB 只保存沙箱路径（`CanonicalItem.fileId`）；Data URL 是发送前的临时字段
 * （`CanonicalItem.dataUrl`），不落库。
 */
import { fileIo } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';

/** 最长边上限（px）。 */
const MAX_EDGE: number = 1920;
/** JPEG 压缩质量。 */
const JPEG_QUALITY: number = 85;
/** 数据 URL 前缀（统一压成 JPEG）。 */
const DATA_URL_PREFIX: string = 'data:image/jpeg;base64,';

export class ImageEncoder {
  /**
   * 把相册/文件 URI 读入应用沙箱并压缩为 JPEG，返回沙箱路径。
   * 失败抛带中文 message 的 Error（调用方必须提示用户并中止，不得静默发送）。
   */
  static async importToSandbox(uri: string, context: common.UIAbilityContext): Promise<string> {
    const sourcePath: string = ImageEncoder.stripScheme(uri);
    const dir: string = `${context.filesDir}/attachments`;
    try {
      if (!fileIo.accessSync(dir)) {
        fileIo.mkdirSync(dir, true);
      }
    } catch (e) {
      // 目录已存在或创建失败：后续 open 会给出更准确的错误
    }
    const target: string = `${dir}/img_${Date.now()}_${Math.floor(Math.random() * 10000)}.jpg`;

    let sourceFd: number = -1;
    let targetFd: number = -1;
    try {
      sourceFd = fileIo.openSync(sourcePath, fileIo.OpenMode.READ_ONLY).fd;
      const imageSource: image.ImageSource = image.createImageSource(sourceFd);
      const info: image.ImageInfo = await imageSource.getImageInfo();
      const width: number = info.size.width;
      const height: number = info.size.height;
      if (width <= 0 || height <= 0) {
        throw new Error('图片尺寸读取失败');
      }
      let desiredW: number = width;
      let desiredH: number = height;
      const longest: number = width >= height ? width : height;
      if (longest > MAX_EDGE) {
        const ratio: number = MAX_EDGE / longest;
        desiredW = Math.max(1, Math.round(width * ratio));
        desiredH = Math.max(1, Math.round(height * ratio));
      }
      const pixelMap: image.PixelMap = await imageSource.createPixelMap({
        desiredSize: { width: desiredW, height: desiredH },
        desiredPixelFormat: image.PixelMapFormat.RGBA_8888
      });
      const packer: image.ImagePacker = image.createImagePacker();
      try {
        const jpeg: ArrayBuffer = await packer.packToData(pixelMap, {
          format: 'image/jpeg',
          quality: JPEG_QUALITY
        });
        targetFd = fileIo.openSync(target,
          fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC).fd;
        fileIo.writeSync(targetFd, jpeg);
      } finally {
        await packer.release();
        await pixelMap.release();
      }
      await imageSource.release();
      return target;
    } catch (e) {
      throw new Error(`图片读取或压缩失败：${(e as Error).message}`);
    } finally {
      if (sourceFd >= 0) {
        try {
          fileIo.closeSync(sourceFd);
        } catch (e) {
          // 忽略关闭失败
        }
      }
      if (targetFd >= 0) {
        try {
          fileIo.closeSync(targetFd);
        } catch (e) {
          // 忽略关闭失败
        }
      }
    }
  }

  /**
   * 沙箱图片路径 → `data:image/jpeg;base64,...`。
   * 失败抛带中文 message 的 Error（运行时据此中止发包并提示用户）。
   */
  static async toDataUrl(sandboxPath: string): Promise<string> {
    const path: string = ImageEncoder.stripScheme(sandboxPath);
    let fd: number = -1;
    try {
      fd = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY).fd;
      const stat: fileIo.Stat = fileIo.statSync(path);
      const size: number = stat.size;
      if (size <= 0) {
        throw new Error('图片文件为空');
      }
      const buffer: ArrayBuffer = new ArrayBuffer(size);
      fileIo.readSync(fd, buffer);
      const bytes: Uint8Array = new Uint8Array(buffer);
      const base64: string = new util.Base64Helper().encodeToStringSync(bytes);
      return `${DATA_URL_PREFIX}${base64}`;
    } catch (e) {
      throw new Error(`图片编码失败：${(e as Error).message}`);
    } finally {
      if (fd >= 0) {
        try {
          fileIo.closeSync(fd);
        } catch (e) {
          // 忽略关闭失败
        }
      }
    }
  }

  /** 去掉 `file://` 前缀（fileIo 用路径；media uri 保留原始形态交给系统解析）。 */
  static stripScheme(uri: string): string {
    if (uri.startsWith('file://media/') || uri.startsWith('file://docs/')
      || uri.startsWith('file://photo/')) {
      return uri;
    }
    if (uri.startsWith('file://')) {
      return uri.substring('file://'.length);
    }
    return uri;
  }
}
