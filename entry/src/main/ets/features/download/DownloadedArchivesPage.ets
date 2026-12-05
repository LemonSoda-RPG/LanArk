import { common } from '@kit.AbilityKit';
import { image } from '@kit.ImageKit';
import { ImageDiskCache } from '../../data/cache/ImageDiskCache';
import { DecodedImageResult, ImageDownsampler } from '../../data/image/ImageDownsampler';
import { OfflineArchiveCache, OfflineArchiveRecord } from '../../data/cache/OfflineArchiveCache';
import { LanraragiApiClient } from '../../data/network/LanraragiApiClient';
import { ServerConfigRepository } from '../../data/config/ServerConfigRepository';
import {
  LibrarySettings,
  LibrarySettingsRepository
} from '../../data/config/LibrarySettingsRepository';
import { DownloadManager } from '../../data/download/DownloadManager';
import { OfflineProgressRepository } from '../../data/download/OfflineProgressRepository';
import { ArchiveItem, archiveTypeLabel, ReaderRouteParams, ServerConfig } from '../../domain/model/LanraragiModels';
import { localized } from '../../common/Localization';
import { EmptyStateView, PageTopBar } from '../../common/UiComponents';

interface OfflineDeleteDialogResult {
  index: number;
}

@Component
struct DownloadedCoverView {
  archiveId: string = '';
  fileExtension: string = '';
  serverUrl: string = '';
  apiKey: string = '';
  // Same cover treatment as the library grid (library setting).
  cropCover: boolean = true;
  @State private cover: image.PixelMap | undefined = undefined;
  @State private isLoading: boolean = false;
  @StorageProp('lanarkLastUpdatedCoverId') @Watch('onGlobalCoverUpdated')
  private lastUpdatedCoverId: string = '';
  // Set when the component is destroyed; a decode still awaiting at that point
  // would otherwise assign `cover` after the only release ran.
  private destroyed: boolean = false;

  aboutToAppear(): void {
    this.loadCover();
  }

  private onGlobalCoverUpdated(): void {
    if (this.destroyed || this.archiveId.length === 0 ||
      !this.lastUpdatedCoverId.startsWith(`${this.archiveId}:`)) {
      return;
    }
    this.releaseCover();
    this.loadCover();
  }

  aboutToDisappear(): void {
    this.destroyed = true;
    this.releaseCover();
  }

  private releaseCover(): void {
    if (this.cover !== undefined) {
      this.cover.release().catch(() => {});
      this.cover = undefined;
    }
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.cover !== undefined) {
        Image(this.cover as image.PixelMap)
          .width('100%')
          .height('100%')
          .objectFit(this.cropCover ? ImageFit.Cover : ImageFit.Contain)
          .interpolation(ImageInterpolation.Medium)
      } else {
        Text(archiveTypeLabel(this.fileExtension))
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(11)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.extension_text'))
          .hitTestBehavior(HitTestMode.None)
        if (this.isLoading) {
          LoadingProgress()
            .width(22)
            .height(22)
            .margin({ top: 48 })
        }
      }
    }
    .width(72)
    .height(100)
    .backgroundColor($r('app.color.surface_muted'))
    .borderRadius(12)
    .clip(true)
  }

  private async loadCover(): Promise<void> {
    if (this.isLoading || this.archiveId.length === 0) {
      return;
    }
    this.isLoading = true;
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      const cache: ImageDiskCache = new ImageDiskCache(context, this.serverUrl);
      let buffer: ArrayBuffer | undefined = cache.readCover(this.archiveId);
      let shouldCache: boolean = false;
      if (buffer === undefined && this.serverUrl.length > 0) {
        const client: LanraragiApiClient =
          new LanraragiApiClient(this.serverUrl, this.apiKey);
        buffer = await client.fetchArchiveThumbnail(this.archiveId);
        shouldCache = buffer !== undefined;
      }
      if (buffer === undefined) {
        return;
      }
      const source: image.ImageSource = image.createImageSource(buffer);
      try {
        let decoded: image.PixelMap | undefined = undefined;
        if (shouldCache) {
          const info: image.ImageInfo = await source.getImageInfo();
          if (this.destroyed) {
            return;
          }
          const result: DecodedImageResult | undefined =
            await ImageDownsampler.decodeCover(source, info, (): boolean => this.destroyed);
          if (result === undefined) {
            return;
          }
          decoded = result.pixelMap;
        } else {
          decoded = await source.createPixelMap();
        }
        if (this.destroyed) {
          // aboutToBeDeleted already ran, so releasing here is the last chance.
          decoded.release().catch(() => {});
          return;
        }
        // Written before the state takes ownership: publishing the PixelMap
        // first would let aboutToBeDeleted release it while the encoder is still
        // reading it, and writeFileIfMissing keeps whatever bytes that produced.
        if (shouldCache) {
          await cache.writeCover(this.archiveId, decoded);
        }
        if (this.destroyed) {
          // Destroyed during the encode; the cache is already written, so the
          // decode result is the only thing to drop.
          decoded.release().catch(() => {});
          return;
        }
        this.cover = decoded;
      } finally {
        await source.release();
      }
    } catch (error) {
      // Keep the extension placeholder if the cover is unavailable offline.
    } finally {
      this.isLoading = false;
    }
  }
}

class OfflineRecordDataSource implements IDataSource {
  private records: Array<OfflineArchiveRecord> = [];
  private listeners: Array<DataChangeListener> = [];

  totalCount(): number {
    return this.records.length;
  }

  getData(index: number): OfflineArchiveRecord {
    return this.records[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const index: number = this.listeners.indexOf(listener);
    if (index >= 0) {
      this.listeners.splice(index, 1);
    }
  }

  replace(records: Array<OfflineArchiveRecord>): void {
    this.records = records;
    this.listeners.forEach((listener: DataChangeListener) => {
      listener.onDataReloaded();
    });
  }
}

@Component
export struct DownloadedArchivesPage {
  @Consume('pathStack') private pathStack: NavPathStack = new NavPathStack();
  @State private records: Array<OfflineArchiveRecord> = [];
  private recordDataSource: OfflineRecordDataSource = new OfflineRecordDataSource();
  @State private serverUrl: string = '';
  @State private apiKey: string = '';
  @State private deletingArchiveId: string = '';
  // Mirrors the library's cover setting so both screens look the same.
  @State private coverCrop: boolean = true;

  aboutToAppear(): void {
    this.refresh();
    this.loadCoverSetting();
  }

  private async loadCoverSetting(): Promise<void> {
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      const settings: LibrarySettings =
        await new LibrarySettingsRepository(context).load();
      this.coverCrop = settings.coverCrop;
    } catch (error) {
      // The default (crop) matches what the library showed before this setting.
    }
  }

  build() {
    NavDestination() {
      Column({ space: 10 }) {
        PageTopBar({
          title: localized('已下载'),
          subtitle: this.records.length > 0 ?
            `${this.records.length} ${localized('项', 'items')}` : '',
          backAccessibilityText: localized('返回档案库'),
          onBack: (): void => {
            this.pathStack.pop();
          },
          actionLabel: localized('下载管理'),
          onAction: (): void => {
            this.pathStack.pushPath({ name: 'DownloadManager', param: new Object() });
          }
        })
          .padding({ left: 16, right: 16, top: 4 })

        if (this.records.length === 0) {
          EmptyStateView({
            icon: $r('app.media.icon_download'),
            title: localized('没有已下载档案'),
            description: localized('在档案信息中点击下载，即可在无网络时阅读。'),
            actionLabel: localized('下载管理'),
            onAction: (): void => {
              this.pathStack.pushPath({ name: 'DownloadManager', param: new Object() });
            }
          })
        } else {
          List({ space: 12 }) {
            // Only visible rows are built. Each row decodes a cover, so ForEach
            // used to decode every offline archive before the first frame.
            LazyForEach(this.recordDataSource, (record: OfflineArchiveRecord) => {
              ListItem() {
                this.archiveRow(record)
              }
              .onClick(() => {
                this.pathStack.pushPath({
                  name: 'ArchiveReader',
                  param: new ReaderRouteParams(
                    record.archive,
                    false,
                    true,
                    this.serverUrl
                  )
                });
              })
            }, (record: OfflineArchiveRecord) => `offline-${record.archive.id}-${record.archive.progress}`)
          }
          .cachedCount(6)
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring)
          .padding({ left: 16, right: 16, top: 2, bottom: 24 })
        }
      }
      .width('100%')
      .height('100%')
      .constraintSize({ maxWidth: 880 })
      .backgroundColor($r('app.color.page_background'))
    }
    .hideTitleBar(true)
    .onShown(() => {
      this.refresh();
    })
    .backgroundColor($r('app.color.page_background'))
  }

  @Builder
  private archiveRow(record: OfflineArchiveRecord) {
    Row({ space: 14 }) {
      DownloadedCoverView({
        archiveId: record.archive.id,
        fileExtension: record.archive.fileExtension,
        serverUrl: this.serverUrl,
        apiKey: this.apiKey,
        cropCover: this.coverCrop
      })

      Column({ space: 7 }) {
        Text(record.archive.title)
          .fontSize(15.5)
          .lineHeight(21)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .hitTestBehavior(HitTestMode.None)

        Row({ space: 6 }) {
          Text(localized('已离线'))
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.success'))
            .padding({ left: 8, right: 8, top: 2.5, bottom: 2.5 })
            .backgroundColor($r('app.color.success_soft'))
            .borderRadius(99)
            .hitTestBehavior(HitTestMode.None)

          Text(`${record.pages.length} ${localized('页', 'pages')} · ${record.archive.progressText}`)
            .fontSize(12)
            .fontColor($r('app.color.text_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
            .hitTestBehavior(HitTestMode.None)
        }
        .width('100%')

        if (record.archive.progress > 0 && record.archive.pageCount > 0) {
          Stack({ alignContent: Alignment.Start }) {
            Row()
              .width('100%')
              .height(4)
              .backgroundColor($r('app.color.surface_muted'))
              .borderRadius(2)
            Row()
              .width(`${Math.min(record.archive.progressRatio * 100, 100)}%`)
              .height(4)
              .backgroundColor(record.archive.readingState === 2 ?
                $r('app.color.success') : $r('app.color.accent'))
              .borderRadius(2)
          }
          .width('100%')
          .height(4)
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Button({ type: ButtonType.Circle }) {
        Image($r('app.media.icon_trash'))
          .width(18)
          .height(18)
          .renderMode(ImageRenderMode.Template)
          .fillColor($r('app.color.error'))
      }
      .width(38)
      .height(38)
      .backgroundColor($r('app.color.error_soft'))
      .enabled(this.deletingArchiveId.length === 0)
      .accessibilityText(localized('删除本地下载'))
      .onClick(() => {
        this.confirmDelete(record);
      })
    }
    .width('100%')
    .padding(12)
    .backgroundColor($r('app.color.surface'))
    .borderRadius(16)
    .border({ width: 0.5, color: $r('app.color.card_border') })
    .shadow({ radius: 14, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 4 })
  }

  private async confirmDelete(record: OfflineArchiveRecord): Promise<void> {
    if (this.deletingArchiveId.length > 0) {
      return;
    }
    try {
      const result: OfflineDeleteDialogResult = await
        (this.getUIContext().getPromptAction().showDialog({
          title: localized('确认删除本地下载？'),
          message: localized('只会删除手机上的离线副本，不会删除服务器档案。'),
          buttons: [
            { text: localized('取消'), color: $r('app.color.text_secondary') },
            { text: localized('删除'), color: $r('app.color.error') }
          ]
        }) as Promise<OfflineDeleteDialogResult>);
      if (result.index === 1) {
        await this.deleteLocalArchive(record);
      }
    } catch (error) {
      // Closing the dialog must not affect the offline library.
    }
  }

  private async deleteLocalArchive(record: OfflineArchiveRecord): Promise<void> {
    this.deletingArchiveId = record.archive.id;
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      // This path is deliberately local-only: no API client and no server call.
      // The worker has to be stopped before its files go away: a download that
      // is still fetching a page would otherwise resume afterwards and write
      // into the directory just removed.
      await DownloadManager.cancelAndWait(record.archive.id);
      new OfflineArchiveCache(context, this.serverUrl).clearArchive(record.archive.id);
      await new OfflineProgressRepository(context).clear(record.archive.id);
      this.records = this.records.filter((item: OfflineArchiveRecord) => {
        return item.archive.id !== record.archive.id;
      });
      this.recordDataSource.replace(this.records);
      try {
        this.getUIContext().getPromptAction().showToast({
          message: localized('本地下载已删除')
        });
      } catch (error) {
        // The local deletion already completed if the toast is unavailable.
      }
    } finally {
      this.deletingArchiveId = '';
    }
  }

  private async refresh(): Promise<void> {
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      const config: ServerConfig = await new ServerConfigRepository(context).load();
      this.serverUrl = config.serverUrl;
      this.apiKey = config.apiKey;
      const records: Array<OfflineArchiveRecord> =
        new OfflineArchiveCache(context, config.serverUrl).listRecords();
      const progressRepository: OfflineProgressRepository =
        new OfflineProgressRepository(context);
      // The lookups are independent, so they run together instead of one after
      // another; each one opens the preferences store.
      const progressValues: Array<number> = await Promise.all(
        records.map((record: OfflineArchiveRecord) => {
          return progressRepository.load(record.archive.id);
        })
      );
      for (let index = 0; index < records.length; index += 1) {
        if (progressValues[index] > 0) {
          records[index].archive.setProgress(progressValues[index]);
        }
      }
      this.records = records;
      this.recordDataSource.replace(records);
    } catch (error) {
      this.records = [];
      this.recordDataSource.replace([]);
    }
  }
}
