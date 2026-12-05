/**
 * 设置 · 跨端与数据（v3 卡片）。
 *
 * 电脑局域网编辑（开关 + 地址复制 + 离开视图释放端口）、对话历史导出/导入、
 * 重建索引、通知权限、分享内容整理。操作结果只占一行。
 */
import { pasteboard } from '@kit.BasicServicesKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ExportResult, ImportResult, ImportSessionIssue, SessionMeta, SettingsKeys, newId } from '@app/core_model';
import { AppServices } from '../app/AppServices';
import { HapticUtil } from '../app/HapticUtil';
import { Icons, Layout, Theme } from '../app/Theme';
import { LanEditorServer, LanServerInfo } from '../bridge/LanEditorServer';
import { LiveViewBridge } from '../bridge/LiveViewBridge';
import { SettingsShareView } from './SettingsShareView';

const DOMAIN: number = 0x1A2B;
const TAG: string = 'ChatAnyWhere/SettingsData';

@Component
export struct SettingsDataView {
  @State private statusText: string = '';
  @State private statusError: boolean = false;

  @State private lanBusy: boolean = false;
  @State private lanUrl: string = '';
  @State private lanHint: string = '';
  @State private lanCode: string = '';
  @StorageLink('lanEditorStatus') private lanStatus: string = '';

  @State private notifyOn: boolean = false;

  @State private exportBusy: boolean = false;
  @State private exportText: string = '';
  @State private exportPath: string = '';
  @State private exportMissing: number = 0;

  @State private importBusy: boolean = false;
  @State private importDetail: string = '';
  @State private importIssues: ImportSessionIssue[] = [];

  @State private indexBusy: boolean = false;
  @State private indexText: string = '';
  @State private hasShared: boolean = false;
  /** 触感震动总开关（持久化在 SettingsKeys.HAPTIC_ENABLED）。 */
  @State private hapticOn: boolean = true;

  private lanStartedHere: boolean = false;

  aboutToAppear(): void {
    this.load();
    this.loadHaptic();
  }

  aboutToDisappear(): void {
    this.releaseLan();
  }

  /** 初值来自持久化；读取失败回退 HapticUtil 内存值。 */
  private async loadHaptic(): Promise<void> {
    try {
      const stored: string = await AppServices.get().requireModel().repo.getString(SettingsKeys.HAPTIC_ENABLED, 'true');
      this.hapticOn = stored !== 'false';
    } catch (e) {
      this.hapticOn = HapticUtil.isEnabled();
    }
  }

  /** 切换总开关：立即生效（内存开关同步更新）；写盘失败回滚 UI 并提示。 */
  private async toggleHaptic(isOn: boolean): Promise<void> {
    this.hapticOn = isOn;
    try {
      await HapticUtil.setEnabled(isOn);
      const stored: string = await AppServices.get().requireModel().repo.getString(SettingsKeys.HAPTIC_ENABLED, 'true');
      const saved: boolean = stored !== 'false';
      if (saved !== isOn) {
        this.hapticOn = !isOn;
        await HapticUtil.setEnabled(!isOn);
        this.setStatus('触感开关保存失败', true);
      }
    } catch (e) {
      this.hapticOn = !isOn;
      await HapticUtil.setEnabled(!isOn);
      this.setStatus(`触感开关保存失败：${(e as Error).message}`, true);
    }
  }

  private load(): void {
    this.notifyOn = LiveViewBridge.get().isSupported();
    const lan: LanEditorServer = LanEditorServer.get();
    const info: LanServerInfo | null = lan.currentInfo();
    if (info !== null) {
      this.lanUrl = info.url;
      this.lanHint = info.ip === '127.0.0.1' ? '未获取到局域网地址' : info.note;
      this.lanCode = info.pairingCode;
    }
    this.hasShared = true;
  }

  private setStatus(text: string, isError: boolean): void {
    this.statusText = text;
    this.statusError = isError;
  }

  private releaseLan(): void {
    if (!this.lanStartedHere) {
      return;
    }
    this.lanStartedHere = false;
    this.lanUrl = '';
    this.lanHint = '';
    this.lanCode = '';
    LanEditorServer.get().stop().catch((err: Error) => {
      hilog.warn(DOMAIN, TAG, 'release lan port failed: %{public}s', err.message);
    });
  }

  private async toggleLan(enabled: boolean): Promise<void> {
    if (this.lanBusy) {
      return;
    }
    this.lanBusy = true;
    try {
      if (enabled) {
        this.lanStartedHere = true;
        const info: LanServerInfo = await LanEditorServer.get().start(8123);
        this.lanUrl = info.url;
        this.lanCode = info.pairingCode;
        this.lanHint = info.ip === '127.0.0.1' ? '未获取到局域网地址' : info.note;
      } else {
        await LanEditorServer.get().stop();
        this.lanStartedHere = false;
        this.lanUrl = '';
        this.lanHint = '';
        this.lanCode = '';
      }
      this.setStatus('', false);
    } catch (e) {
      this.lanUrl = '';
      this.lanHint = '';
      this.lanCode = '';
      this.lanStartedHere = false;
      this.setStatus(`${(e as Error).message}`, true);
    }
    this.lanBusy = false;
  }

  private async askNotify(): Promise<void> {
    await LiveViewBridge.get().requestNotificationPermission();
    this.notifyOn = LiveViewBridge.get().isSupported();
    this.setStatus(this.notifyOn ? '通知已开启' : '未获得通知权限', !this.notifyOn);
  }

  private async exportAll(): Promise<void> {
    if (this.exportBusy) {
      return;
    }
    this.exportBusy = true;
    this.exportPath = '';
    this.exportMissing = 0;
    try {
      const result: ExportResult = await AppServices.get().requireModel().exporter.exportAll();
      this.exportPath = result.filePath;
      this.exportText = `${result.sessionCount} 段 · ${this.formatBytes(result.bytes)}`;
      this.exportMissing = result.missingAttachments;
      await this.saveBackup(result.filePath);
    } catch (e) {
      this.exportText = '';
      this.setStatus(`导出失败：${(e as Error).message}`, true);
    }
    this.exportBusy = false;
  }

  private formatBytes(bytes: number): string {
    if (bytes < 1024) {
      return `${bytes} B`;
    }
    if (bytes < 1024 * 1024) {
      return `${(bytes / 1024).toFixed(1)} KB`;
    }
    return `${(bytes / 1024 / 1024).toFixed(1)} MB`;
  }

  private async copyText(text: string, tip: string): Promise<void> {
    if (text.length === 0) {
      return;
    }
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      await pasteboard.getSystemPasteboard().setData(data);
      this.setStatus(tip, false);
    } catch (e) {
      this.setStatus(`复制失败：${(e as Error).message}`, true);
    }
  }

  private async saveBackup(path: string): Promise<void> {
    const documentPicker = new picker.DocumentViewPicker(AppServices.get().requireContext());
    const options = new picker.DocumentSaveOptions();
    options.newFileNames = [path.substring(path.lastIndexOf('/') + 1)];
    const uris = await documentPicker.save(options);
    if (uris.length === 0) {
      this.setStatus('已打包，可重新选择保存位置', false);
      return;
    }
    const destination = fileIo.openSync(uris[0], fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
    try {
      await fileIo.copyFile(path, destination.fd);
      this.setStatus('备份已保存到文件', false);
    } finally {
      fileIo.closeSync(destination);
    }
  }

  private async importZip(retry: boolean = false): Promise<void> {
    if (this.importBusy) {
      return;
    }
    const ids = retry ? this.importIssues.map((issue: ImportSessionIssue): string => issue.sessionId) : undefined;
    this.importBusy = true;
    let path: string = '';
    try {
      const context = AppServices.get().requireContext();
      const documentPicker = new picker.DocumentViewPicker(context);
      const options = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 1;
      options.fileSuffixFilters = ['ZIP 备份|.zip'];
      const uris = await documentPicker.select(options);
      if (uris.length === 0) {
        return;
      }
      path = `${context.cacheDir}/${newId('backup')}.zip`;
      const source = fileIo.openSync(uris[0], fileIo.OpenMode.READ_ONLY);
      try {
        await fileIo.copyFile(source.fd, path);
      } finally {
        fileIo.closeSync(source);
      }
      const result: ImportResult = await AppServices.get().requireModel().exporter.importZip(path, ids);
      this.importIssues = result.issues;
      if (result.issues.length > 0) {
        const partial = result.issues.filter((issue: ImportSessionIssue): boolean => issue.kind === 'partial').length;
        const missing = result.issues.filter((issue: ImportSessionIssue): boolean => issue.kind === 'missing').length;
        const failed = result.issues.length - partial - missing;
        this.setStatus(`恢复 ${result.sessions.length} 段 · 残缺 ${partial} · 缺失 ${missing} · 失败 ${failed}`, true);
      } else {
        this.setStatus(`导入 ${result.sessions.length} 段，跳过 ${result.skipped} 项`, result.sessions.length === 0);
      }
      this.importDetail = result.warnings.join('\n');
    } catch (e) {
      this.setStatus(`导入失败：${(e as Error).message}`, true);
    } finally {
      this.importBusy = false;
      if (path.length > 0) {
        await fileIo.unlink(path).catch(() => {});
      }
    }
  }

  private async rebuildIndex(): Promise<void> {
    if (this.indexBusy) {
      return;
    }
    this.indexBusy = true;
    this.indexText = '进行中';
    try {
      const repo = AppServices.get().requireModel().repo;
      const sessions: SessionMeta[] = await repo.listSessions(500);
      for (const one of sessions) {
        await repo.reindexSession(one.sessionId);
      }
      this.indexText = `${sessions.length} 段`;
      this.setStatus('索引已重建', false);
    } catch (e) {
      this.indexText = '';
      this.setStatus(`重建失败：${(e as Error).message}`, true);
    }
    this.indexBusy = false;
  }

  @Builder
  statusLine() {
    if (this.statusText.length > 0) {
      Text(this.statusText).fontSize(Layout.fontSmall).fontColor(this.statusError ? Theme.danger : Theme.success).width('100%').maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
    }
  }

  @Builder
  hapticCard() {
    Row({ space: Layout.s3 }) {
      SymbolGlyph(Icons.sparkles).fontSize(Layout.iconM).fontColor([Theme.iconSecondary])
      Column({ space: 2 }) {
        Text('触感震动反馈').fontSize(Layout.fontUi).fontColor(Theme.textPrimary)
        Text('思考强度切换等交互的轻触反馈').fontSize(Layout.fontCaption).fontColor(Theme.textSecondary)
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: this.hapticOn }).selectedColor(Theme.brand)
        .onChange((isOn: boolean) => {
          this.toggleHaptic(isOn);
        })
    }.width('100%').padding(Layout.s3).backgroundColor(Theme.bgSurface).borderRadius(Layout.radiusL).border({ width: 1, color: Theme.border })
  }

  @Builder
  lanCard() {
    Column({ space: Layout.s2 }) {
      Row({ space: Layout.s3 }) {
        SymbolGlyph(Icons.laptop).fontSize(Layout.iconM).fontColor([Theme.iconSecondary])
        Column({ space: 2 }) {
          Text('电脑局域网编辑').fontSize(Layout.fontUi).fontColor(Theme.textPrimary)
          if (this.lanStatus === '电脑已配对') {
            Text('电脑已配对').fontSize(Layout.fontCaption).fontColor(Theme.brand)
          } else if (this.lanStatus === '已开启' && this.lanUrl.length > 0) {
            Text(this.lanUrl).fontSize(Layout.fontCaption).fontColor(Theme.brand).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          } else if (this.lanStatus.length > 0) {
            Text(this.lanStatus).fontSize(Layout.fontCaption).fontColor(Theme.textTertiary)
          }
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)

        if (this.lanStatus === '已开启' && this.lanUrl.length > 0) {
          SymbolGlyph(Icons.copy).fontSize(Layout.iconM).fontColor([Theme.iconSecondary]).padding({ right: Layout.s2 })
            .onClick(() => {
              this.copyText(this.lanUrl, '地址已复制');
            })
        }
        Toggle({ type: ToggleType.Switch, isOn: this.lanStatus === '已开启' || this.lanStatus === '电脑已配对' })
          .selectedColor(Theme.brand).enabled(!this.lanBusy)
          .onChange((isOn: boolean) => {
            this.toggleLan(isOn);
          })
      }.width('100%')
      if (this.lanStatus === '已开启' && this.lanCode.length > 0) {
        Text(`配对码 ${this.lanCode} · 10 分钟内有效`).fontSize(Layout.fontSmall).fontColor(Theme.textPrimary)
        if (this.lanHint === '未获取到局域网地址') {
          Text(this.lanHint).fontSize(Layout.fontCaption).fontColor(Theme.textSecondary)
        }
        Text('请在信任的 Wi-Fi 上使用，并仅将配对码输给自己的电脑。')
          .fontSize(Layout.fontCaption).fontColor(Theme.textSecondary)
      }
    }.width('100%').padding(Layout.s3).backgroundColor(Theme.bgSurface).borderRadius(Layout.radiusL).border({ width: 1, color: Theme.border })
  }

  @Builder
  notifyCard() {
    Row({ space: Layout.s3 }) {
      SymbolGlyph(Icons.infoCircle).fontSize(Layout.iconM).fontColor([Theme.iconSecondary])
      Text('通知权限').fontSize(Layout.fontUi).fontColor(Theme.textPrimary).layoutWeight(1)
      if (this.notifyOn) {
        Text('已开启').fontSize(Layout.fontUi).fontColor(Theme.brand)
      } else {
        Text('允许').fontSize(Layout.fontUi).fontColor(Theme.brand)
          .onClick(() => {
            this.askNotify();
          })
      }
    }.width('100%').padding(Layout.s3).backgroundColor(Theme.bgSurface).borderRadius(Layout.radiusL).border({ width: 1, color: Theme.border })
  }

  @Builder
  exportCard() {
    Row({ space: Layout.s3 }) {
      SymbolGlyph(Icons.download).fontSize(Layout.iconM).fontColor([Theme.iconSecondary])
      Column({ space: 2 }) {
        Text('导出对话历史').fontSize(Layout.fontUi).fontColor(Theme.textPrimary)
        Text(this.exportText.length > 0 ? this.exportText : '全部对话打包 ZIP').fontSize(Layout.fontCaption).fontColor(Theme.textTertiary).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.exportMissing > 0) {
          Text(`${this.exportMissing} 处附件缺少原件`).fontSize(Layout.fontCaption).fontColor(Theme.warning)
        }
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)

      if (!this.exportBusy && this.exportPath.length > 0) {
        Text('另存').fontSize(Layout.fontSmall).fontColor(Theme.brand)
          .onClick(() => {
            this.saveBackup(this.exportPath).catch((e: Error) => this.setStatus(`保存失败：${e.message}`, true));
          })
      }
      if (this.exportBusy) {
        Text('打包中').fontSize(Layout.fontSmall).fontColor(Theme.textTertiary)
      } else {
        Text('导出 ZIP').fontSize(Layout.fontSmall).fontColor(Theme.textPrimary).padding({ left: Layout.s3, right: Layout.s3, top: 6, bottom: 6 }).borderRadius(Layout.radiusM).backgroundColor(Theme.bgPage)
          .onClick(() => {
            this.exportAll();
          })
      }
    }.width('100%').padding(Layout.s3).backgroundColor(Theme.bgSurface).borderRadius(Layout.radiusL).border({ width: 1, color: Theme.border })
  }

  @Builder
  importCard() {
    Column({ space: Layout.s2 }) {
      Row({ space: Layout.s3 }) {
        SymbolGlyph(Icons.upload).fontSize(Layout.iconM).fontColor([Theme.iconSecondary])
        Text('导入对话历史').fontSize(Layout.fontUi).fontColor(Theme.textPrimary).layoutWeight(1)
        Button(this.importBusy ? '导入中' : '选择 ZIP')
          .enabled(!this.importBusy)
          .onClick(() => this.importZip())
      }.width('100%')
      if (this.importIssues.length > 0) {
        Button('选择备份并重试失败会话')
          .enabled(!this.importBusy)
          .onClick(() => this.importZip(true))
        ForEach(this.importIssues, (issue: ImportSessionIssue) => {
          Text(`「${issue.title}」 ${issue.message}`)
            .fontSize(Layout.fontCaption).fontColor(Theme.textSecondary).width('100%')
        }, (issue: ImportSessionIssue): string => issue.sessionId)
      }
      if (this.importDetail.length > 0) {
        Text(this.importDetail).fontSize(Layout.fontCaption).fontColor(Theme.textSecondary).width('100%')
      }
    }.width('100%').padding(Layout.s3).backgroundColor(Theme.bgSurface).borderRadius(Layout.radiusL).border({ width: 1, color: Theme.border })
  }

  @Builder
  indexCard() {
    Row({ space: Layout.s3 }) {
      SymbolGlyph(Icons.database).fontSize(Layout.iconM).fontColor([Theme.iconSecondary])
      Text('重建检索索引').fontSize(Layout.fontUi).fontColor(Theme.textPrimary).layoutWeight(1)
      Text(this.indexBusy ? '进行中' : (this.indexText.length > 0 ? this.indexText : '重建')).fontSize(Layout.fontSmall).fontColor(Theme.textSecondary).padding({ left: Layout.s3, right: Layout.s3, top: 6, bottom: 6 }).borderRadius(Layout.radiusM).backgroundColor(Theme.bgPage)
        .onClick(() => {
          this.rebuildIndex();
        })
    }.width('100%').padding(Layout.s3).backgroundColor(Theme.bgSurface).borderRadius(Layout.radiusL).border({ width: 1, color: Theme.border })
  }

  build() {
    Scroll() {
      Column({ space: Layout.s3 }) {
        this.statusLine()
        this.hapticCard()
        this.lanCard()
        this.notifyCard()
        this.exportCard()
        this.importCard()
        this.indexCard()
        if (this.hasShared) {
          SettingsShareView({
            onCleared: () => {
              this.hasShared = false;
            }
          })
        }
      }.width('100%').padding({ left: Layout.pagePadding, right: Layout.pagePadding, top: Layout.s3, bottom: Layout.s8 }).alignItems(HorizontalAlign.Start)
    }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Off)
  }
}
