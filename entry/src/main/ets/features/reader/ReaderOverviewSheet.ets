import { common } from '@kit.AbilityKit';
import { image } from '@kit.ImageKit';
import { ImageDiskCache } from '../../data/cache/ImageDiskCache';
import { OfflineArchiveCache } from '../../data/cache/OfflineArchiveCache';
import { AppLog } from '../../data/log/AppLog';
import { LanraragiApiClient } from '../../data/network/LanraragiApiClient';
import {
  ArchiveTocEntry,
  isTankoubonId,
  MinionJobStatus,
  PageThumbnailJobResult,
  ReaderPage,
  TankChapter
} from '../../domain/model/LanraragiModels';
import { describeUserFacingError, localized } from '../../common/Localization';
import { SegmentedSelector } from '../../common/UiComponents';

const THUMB_DECODE_MAX_WIDTH: number = 280;
const THUMB_DECODE_MAX_HEIGHT: number = 400;
const THUMB_JOB_POLL_INTERVAL_MS: number = 1500;
const THUMB_JOB_POLL_LIMIT: number = 40;
const MAX_THUMB_CONCURRENCY: number = 4;

class OverviewThumbPool {
  private static active: number = 0;
  private static waiters: Array<() => void> = [];

  static async acquire(): Promise<void> {
    if (OverviewThumbPool.active < MAX_THUMB_CONCURRENCY) {
      OverviewThumbPool.active += 1;
      return;
    }
    await new Promise<void>((resolve: () => void) => {
      OverviewThumbPool.waiters.push(resolve);
    });
    OverviewThumbPool.active += 1;
  }

  static release(): void {
    OverviewThumbPool.active = Math.max(OverviewThumbPool.active - 1, 0);
    const next: (() => void) | undefined = OverviewThumbPool.waiters.shift();
    if (next !== undefined) {
      next();
    }
  }
}

class OverviewPageDataSource implements IDataSource {
  private pages: Array<ReaderPage> = [];
  private listeners: Array<DataChangeListener> = [];

  totalCount(): number {
    return this.pages.length;
  }

  getData(index: number): ReaderPage {
    return this.pages[index];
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

  replace(pages: Array<ReaderPage>): void {
    this.pages = pages;
    this.listeners.forEach((listener: DataChangeListener) => {
      listener.onDataReloaded();
    });
  }
}

@Component
struct PageThumbnailTile {
  archiveId: string = '';
  pageNumber: number = 1;
  remoteArchiveId: string = '';
  remotePageNumber: number = 1;
  serverUrl: string = '';
  apiKey: string = '';
  offline: boolean = false;
  @Prop isCurrent: boolean = false;
  @Prop hasToc: boolean = false;
  @Prop @Watch('onRefreshVersionChanged') refreshVersion: number = 0;
  onSelect: (pageNumber: number) => void = (pageNumber: number): void => {};
  @State private pixelMap: image.PixelMap | undefined = undefined;
  @State private isLoading: boolean = false;
  @State private pendingServerGeneration: boolean = false;
  private destroyed: boolean = false;

  aboutToAppear(): void {
    this.loadThumbnail();
  }

  aboutToDisappear(): void {
    this.destroyed = true;
    this.releasePixelMap();
  }

  private onRefreshVersionChanged(): void {
    if (this.destroyed || this.pixelMap !== undefined || this.isLoading) {
      return;
    }
    this.loadThumbnail();
  }

  private releasePixelMap(): void {
    if (this.pixelMap !== undefined) {
      this.pixelMap.release().catch(() => {});
      this.pixelMap = undefined;
    }
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      Stack({ alignContent: Alignment.Center }) {
        if (this.pixelMap !== undefined) {
          Image(this.pixelMap as image.PixelMap)
            .width('100%')
            .height('100%')
            .objectFit(ImageFit.Cover)
            .interpolation(ImageInterpolation.Medium)
        } else {
          Column({ space: 6 }) {
            if (this.isLoading || this.pendingServerGeneration) {
              LoadingProgress()
                .width(20)
                .height(20)
                .color('#FF4C8DFF')
            }
            Text(`${this.pageNumber}`)
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor('#99FFFFFF')
          }
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
        }
      }
      .width('100%')
      .height('100%')
      .backgroundColor('#FF1A2230')

      if (this.hasToc) {
        Stack({ alignContent: Alignment.TopEnd }) {
          Row()
            .width(8)
            .height(8)
            .borderRadius(4)
            .backgroundColor('#FFFFC44D')
            .margin({ top: 6, right: 6 })
        }
        .width('100%')
        .height('100%')
        .hitTestBehavior(HitTestMode.None)
      }

      Row() {
        Text(`${this.pageNumber}`)
          .fontSize(11)
          .fontWeight(FontWeight.Bold)
          .fontColor(Color.White)
          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
          .backgroundColor(this.isCurrent ? '#E64C8DFF' : '#B3000000')
          .borderRadius(99)
      }
      .width('100%')
      .justifyContent(FlexAlign.Center)
      .padding({ bottom: 6 })
      .hitTestBehavior(HitTestMode.None)
    }
    .width('100%')
    .aspectRatio(0.71)
    .borderRadius(12)
    .clip(true)
    .border({
      width: this.isCurrent ? 2 : 0.5,
      color: this.isCurrent ? '#FF4C8DFF' : '#26FFFFFF'
    })
    .onClick(() => {
      this.onSelect(this.pageNumber);
    })
  }

  private async loadThumbnail(): Promise<void> {
    if (this.destroyed || this.isLoading || this.archiveId.length === 0 || this.pageNumber <= 0) {
      return;
    }
    this.isLoading = true;
    await OverviewThumbPool.acquire();
    try {
      if (this.destroyed) {
        return;
      }
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      const cache: ImageDiskCache = new ImageDiskCache(context, this.serverUrl);
      const offlineCache: OfflineArchiveCache =
        new OfflineArchiveCache(context, this.serverUrl);

      // 1. Prefer already-cached local thumbnails or already-loaded pages first
      //    so preloaded/offline pages appear instantaneously without network I/O.
      let buffer: ArrayBuffer | undefined =
        cache.readPageThumbnail(this.archiveId, this.pageNumber);
      let fromServerThumb: boolean = false;
      if (buffer === undefined) {
        buffer = offlineCache.readPage(this.archiveId, this.pageNumber);
      }
      if (buffer === undefined) {
        buffer = cache.readPage(this.archiveId, this.pageNumber);
      }

      // 2. Otherwise request the server's page thumbnail endpoint.
      //    For tankoubons, resolve to the underlying sub-archive ID and its
      //    1-based local page number because /api/archives/:id rejects TANK_*.
      const fetchArchiveId: string =
        this.remoteArchiveId.length > 0 ? this.remoteArchiveId : this.archiveId;
      const fetchPageNumber: number =
        this.remoteArchiveId.length > 0 ? this.remotePageNumber : this.pageNumber;
      if (buffer === undefined && !this.offline && this.serverUrl.length > 0 &&
        !isTankoubonId(fetchArchiveId)) {
        try {
          const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
          buffer = await client.fetchPageThumbnailFast(fetchArchiveId, fetchPageNumber);
          if (buffer !== undefined) {
            fromServerThumb = true;
            this.pendingServerGeneration = false;
          } else {
            // HTTP 202: server queued thumbnail generation; retry on next poll tick.
            this.pendingServerGeneration = true;
            return;
          }
        } catch (fetchError) {
          AppLog.warn('reader', `thumb p${this.pageNumber} fetch failed: ${AppLog.describe(fetchError)}`);
          return;
        }
      }

      if (buffer === undefined || this.destroyed) {
        return;
      }

      const source: image.ImageSource = image.createImageSource(buffer);
      try {
        const info: image.ImageInfo = await source.getImageInfo();
        if (this.destroyed) {
          return;
        }
        let targetWidth: number = info.size.width;
        let targetHeight: number = info.size.height;
        if (targetWidth > 0 && targetHeight > 0) {
          const ratio: number = Math.min(
            THUMB_DECODE_MAX_WIDTH / targetWidth,
            THUMB_DECODE_MAX_HEIGHT / targetHeight,
            1
          );
          targetWidth = Math.max(Math.round(targetWidth * ratio), 1);
          targetHeight = Math.max(Math.round(targetHeight * ratio), 1);
        }
        const decoded: image.PixelMap = targetWidth > 0 && targetHeight > 0 ?
          await source.createPixelMap({
            desiredSize: { width: targetWidth, height: targetHeight }
          }) :
          await source.createPixelMap();
        if (this.destroyed) {
          decoded.release().catch(() => {});
          return;
        }
        if (fromServerThumb) {
          cache.writePageThumbnail(this.archiveId, this.pageNumber, buffer);
        }
        this.releasePixelMap();
        this.pixelMap = decoded;
        this.pendingServerGeneration = false;
      } catch (decodeError) {
        AppLog.warn('reader',
          `thumb p${this.pageNumber} decode failed (bytes=${buffer.byteLength}): ${AppLog.describe(decodeError)}`);
      } finally {
        await source.release();
      }
    } catch (error) {
      AppLog.warn('reader', `thumb p${this.pageNumber} error: ${AppLog.describe(error)}`);
    } finally {
      OverviewThumbPool.release();
      this.isLoading = false;
    }
  }
}

@Component
export struct ReaderOverviewSheet {
  archiveId: string = '';
  serverUrl: string = '';
  apiKey: string = '';
  offline: boolean = false;
  pages: Array<ReaderPage> = [];
  tankChapters: Array<TankChapter> = [];
  @Prop currentPageNumber: number = 1;
  @Prop initialTabIndex: number = 0;
  @Link tocEntries: Array<ArchiveTocEntry>;
  onJumpToPage: (oneBasedPage: number) => void = (oneBasedPage: number): void => {};
  onClose: () => void = (): void => {};

  @State private activeTab: number = 0;
  @State private isGeneratingThumbs: boolean = false;
  @State private thumbRefreshVersion: number = 0;
  @State private sheetWidthVp: number = 360;
  @State private tocInputTitle: string = '';
  @State private isSavingToc: boolean = false;
  @State private deletingTocPage: number = 0;
  private pageDataSource: OverviewPageDataSource = new OverviewPageDataSource();
  private thumbScroller: Scroller = new Scroller();
  private pollTimer: number = -1;
  private pollCount: number = 0;
  private pendingJobIds: Array<number> = [];
  private destroyed: boolean = false;

  aboutToAppear(): void {
    this.activeTab = this.initialTabIndex === 1 ? 1 : 0;
    this.pageDataSource.replace(this.pages);
    this.prefillCurrentPageTocTitle();
    if (!this.offline && this.serverUrl.length > 0 && this.archiveId.length > 0) {
      this.triggerThumbnailExtraction();
    }
  }

  aboutToDisappear(): void {
    this.destroyed = true;
    this.stopThumbnailPolling();
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#7A000000')
        .onClick(() => {
          this.onClose();
        })

      Column({ space: 14 }) {
        // Sheet drag handle.
        Row()
          .width(36)
          .height(4)
          .borderRadius(2)
          .backgroundColor('#4DFFFFFF')
          .alignSelf(ItemAlign.Center)

        Row({ space: 10 }) {
          SegmentedSelector({
            options: [
              localized('页面缩略图'),
              this.tocEntries.length > 0 ?
                `${localized('章节目录')} (${this.tocEntries.length})` :
                localized('章节目录')
            ],
            selectedIndex: this.activeTab,
            darkSurface: true,
            onSelect: (index: number): void => {
              this.activeTab = index;
              if (index === 1) {
                this.prefillCurrentPageTocTitle();
              }
            }
          })
            .layoutWeight(1)

          Button({ type: ButtonType.Circle }) {
            Text('×')
              .fontSize(18)
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.White)
          }
          .width(36)
          .height(36)
          .backgroundColor('#24FFFFFF')
          .accessibilityText(localized('取消'))
          .onClick(() => {
            this.onClose();
          })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        if (this.activeTab === 0) {
          this.thumbnailGridTab()
        } else {
          this.tocListTab()
        }
      }
      .width('100%')
      .height('74%')
      .constraintSize({ maxWidth: 680 })
      .padding({ left: 16, right: 16, top: 10, bottom: 20 })
      .backgroundColor('#F0141A24')
      .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
      .borderRadius({ topLeft: 28, topRight: 28 })
      .border({ width: 0.5, color: '#2EFFFFFF' })
      .shadow({ radius: 32, color: '#B3000000', offsetX: 0, offsetY: -6 })
      .onAreaChange((oldValue: Area, newValue: Area) => {
        if (typeof newValue.width === 'number' && newValue.width > 0) {
          this.sheetWidthVp = newValue.width;
        }
      })
      .transition(TransitionEffect.OPACITY.animation({ duration: 200, curve: Curve.EaseOut }))
    }
    .width('100%')
    .height('100%')
    .position({ x: 0, y: 0 })
    .zIndex(25)
  }

  @Builder
  private thumbnailGridTab() {
    Column({ space: 10 }) {
      if (this.isGeneratingThumbs) {
        Row({ space: 8 }) {
          LoadingProgress()
            .width(15)
            .height(15)
            .color('#FF4C8DFF')
          Text(localized('服务端正在生成页面缩略图…'))
            .fontSize(12)
            .fontColor('#CCFFFFFF')
            .layoutWeight(1)
          Button(localized('刷新缩略图'))
            .height(26)
            .padding({ left: 10, right: 10 })
            .borderRadius(13)
            .fontSize(11)
            .fontColor('#FF8AB4FF')
            .backgroundColor('#2B4C8DFF')
            .onClick(() => {
              this.thumbRefreshVersion += 1;
            })
        }
        .width('100%')
        .padding({ left: 12, right: 10, top: 7, bottom: 7 })
        .backgroundColor('#24FFFFFF')
        .borderRadius(12)
      }

      Grid(this.thumbScroller) {
        LazyForEach(this.pageDataSource, (page: ReaderPage) => {
          GridItem() {
            PageThumbnailTile({
              archiveId: this.archiveId,
              pageNumber: page.pageNumber,
              remoteArchiveId: this.remoteArchiveIdForPage(page.pageNumber),
              remotePageNumber: this.remotePageNumberForPage(page.pageNumber),
              serverUrl: this.serverUrl,
              apiKey: this.apiKey,
              offline: this.offline,
              isCurrent: page.pageNumber === this.currentPageNumber,
              hasToc: this.hasTocForPage(page.pageNumber),
              refreshVersion: this.thumbRefreshVersion,
              onSelect: (pageNumber: number): void => {
                this.onJumpToPage(pageNumber);
                this.onClose();
              }
            })
          }
        }, (page: ReaderPage) => `overview-thumb-${page.pageNumber}`)
      }
      .columnsTemplate(this.thumbnailColumnsTemplate())
      .columnsGap(10)
      .rowsGap(10)
      .cachedCount(12)
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .onAppear(() => {
        const targetIndex: number = Math.max(this.currentPageNumber - 1, 0);
        if (targetIndex > 0) {
          this.thumbScroller.scrollToIndex(targetIndex, false, ScrollAlign.CENTER);
        }
      })
    }
    .width('100%')
    .layoutWeight(1)
  }

  @Builder
  private tocListTab() {
    Column({ space: 12 }) {
      if (this.tocEntries.length === 0) {
        Column({ space: 8 }) {
          Image($r('app.media.icon_toc'))
            .width(34)
            .height(34)
            .renderMode(ImageRenderMode.Template)
            .fillColor('#66FFFFFF')
          Text(localized('当前档案暂无章节目录'))
            .fontSize(14)
            .fontColor('#B8FFFFFF')
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else {
        List({ space: 8 }) {
          ForEach(this.tocEntries, (entry: ArchiveTocEntry) => {
            ListItem() {
              Row({ space: 10 }) {
                Text(`P.${entry.page}`)
                  .fontSize(12)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(entry.page === this.currentPageNumber ?
                    Color.White : '#FF8AB4FF')
                  .padding({ left: 9, right: 9, top: 4, bottom: 4 })
                  .backgroundColor(entry.page === this.currentPageNumber ?
                    '#FF4C8DFF' : '#2B4C8DFF')
                  .borderRadius(9)
                  .constraintSize({ minWidth: 52 })
                  .textAlign(TextAlign.Center)

                Text(entry.name)
                  .fontSize(14.5)
                  .fontWeight(entry.page === this.currentPageNumber ?
                    FontWeight.Bold : FontWeight.Medium)
                  .fontColor(Color.White)
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)

                if (!this.offline && this.serverUrl.length > 0) {
                  Button({ type: ButtonType.Circle }) {
                    Image($r('app.media.icon_trash'))
                      .width(15)
                      .height(15)
                      .renderMode(ImageRenderMode.Template)
                      .fillColor('#FFFF6B78')
                  }
                  .width(32)
                  .height(32)
                  .backgroundColor('#24FF4557')
                  .enabled(this.deletingTocPage === 0 && !this.isSavingToc)
                  .accessibilityText(localized('删除目录'))
                  .onClick(() => {
                    this.deleteTocEntry(entry.page);
                  })
                }
              }
              .width('100%')
              .padding({ left: 12, right: 10, top: 10, bottom: 10 })
              .backgroundColor(entry.page === this.currentPageNumber ?
                '#294C8DFF' : '#18FFFFFF')
              .borderRadius(14)
              .border({
                width: 0.5,
                color: entry.page === this.currentPageNumber ? '#554C8DFF' : '#1FFFFFFF'
              })
              .onClick(() => {
                this.onJumpToPage(entry.page);
                this.onClose();
              })
            }
          }, (entry: ArchiveTocEntry) => `reader-toc-${entry.page}-${entry.name}`)
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
      }

      if (!this.offline && this.serverUrl.length > 0) {
        Column({ space: 8 }) {
          Divider()
            .color('#1FFFFFFF')

          Row({ space: 8 }) {
            Text(`P.${this.currentPageNumber}`)
              .fontSize(12)
              .fontWeight(FontWeight.Bold)
              .fontColor('#FF8AB4FF')
              .padding({ left: 9, right: 9, top: 6, bottom: 6 })
              .backgroundColor('#2B4C8DFF')
              .borderRadius(10)

            TextInput({
              placeholder: localized('输入章节标题（如：第 1 话）'),
              text: this.tocInputTitle
            })
              .height(40)
              .fontSize(14)
              .fontColor(Color.White)
              .placeholderColor('#73FFFFFF')
              .backgroundColor('#1FFFFFFF')
              .borderRadius(12)
              .padding({ left: 12, right: 12 })
              .layoutWeight(1)
              .onChange((value: string) => {
                this.tocInputTitle = value;
              })

            Button(this.isSavingToc ? localized('处理中…') :
              (this.hasTocForPage(this.currentPageNumber) ?
                localized('保存') : localized('新建')))
              .height(40)
              .padding({ left: 14, right: 14 })
              .borderRadius(20)
              .fontSize(13.5)
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.White)
              .backgroundColor('#FF4C8DFF')
              .enabled(!this.isSavingToc && this.tocInputTitle.trim().length > 0)
              .onClick(() => {
                this.saveCurrentPageToc();
              })
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
      }
    }
    .width('100%')
    .layoutWeight(1)
  }

  private thumbnailColumnsTemplate(): string {
    if (this.sheetWidthVp >= 640) {
      return '1fr 1fr 1fr 1fr 1fr';
    }
    if (this.sheetWidthVp >= 480) {
      return '1fr 1fr 1fr 1fr';
    }
    return '1fr 1fr 1fr';
  }

  private hasTocForPage(pageNumber: number): boolean {
    for (let index: number = 0; index < this.tocEntries.length; index += 1) {
      if (this.tocEntries[index].page === pageNumber) {
        return true;
      }
    }
    return false;
  }

  private prefillCurrentPageTocTitle(): void {
    for (let index: number = 0; index < this.tocEntries.length; index += 1) {
      if (this.tocEntries[index].page === this.currentPageNumber) {
        this.tocInputTitle = this.tocEntries[index].name;
        return;
      }
    }
    this.tocInputTitle = '';
  }

  private remoteArchiveIdForPage(globalPageNumber: number): string {
    for (let i: number = 0; i < this.tankChapters.length; i += 1) {
      const chapter: TankChapter = this.tankChapters[i];
      if (globalPageNumber >= chapter.startPage && globalPageNumber <= chapter.endPage) {
        return chapter.archiveId;
      }
    }
    return this.archiveId;
  }

  private remotePageNumberForPage(globalPageNumber: number): number {
    for (let i: number = 0; i < this.tankChapters.length; i += 1) {
      const chapter: TankChapter = this.tankChapters[i];
      if (globalPageNumber >= chapter.startPage && globalPageNumber <= chapter.endPage) {
        return globalPageNumber - chapter.startPage + 1;
      }
    }
    return globalPageNumber;
  }

  private async triggerThumbnailExtraction(): Promise<void> {
    try {
      const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
      const targetIds: Array<string> = [];
      if (isTankoubonId(this.archiveId)) {
        const seen: Set<string> = new Set<string>();
        for (let i: number = 0; i < this.tankChapters.length; i += 1) {
          const arcId: string = this.tankChapters[i].archiveId;
          if (arcId.length > 0 && !isTankoubonId(arcId) && !seen.has(arcId)) {
            seen.add(arcId);
            targetIds.push(arcId);
          }
        }
      } else {
        targetIds.push(this.archiveId);
      }
      if (targetIds.length === 0) {
        return;
      }
      const jobIds: Array<number> = [];
      for (let i: number = 0; i < targetIds.length; i += 1) {
        if (this.destroyed) {
          return;
        }
        try {
          const result: PageThumbnailJobResult =
            await client.queueArchivePageThumbnails(targetIds[i], false);
          if (!result.allReady && result.jobId > 0) {
            jobIds.push(result.jobId);
          }
        } catch (itemError) {
          // Continue queueing remaining sub-archives if one fails.
        }
      }
      if (this.destroyed) {
        return;
      }
      if (jobIds.length === 0) {
        this.isGeneratingThumbs = false;
        return;
      }
      this.pendingJobIds = jobIds;
      this.isGeneratingThumbs = true;
      this.pollCount = 0;
      this.scheduleThumbnailJobPoll();
    } catch (error) {
      // Individual tiles still request thumbnails lazily even if batch queueing fails.
    }
  }

  private scheduleThumbnailJobPoll(): void {
    this.stopThumbnailPolling();
    if (this.destroyed || this.pollCount >= THUMB_JOB_POLL_LIMIT ||
      this.pendingJobIds.length === 0) {
      this.isGeneratingThumbs = false;
      return;
    }
    this.pollTimer = setTimeout(() => {
      this.pollTimer = -1;
      this.pollThumbnailJobs();
    }, THUMB_JOB_POLL_INTERVAL_MS);
  }

  private async pollThumbnailJobs(): Promise<void> {
    if (this.destroyed) {
      return;
    }
    this.pollCount += 1;
    try {
      const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
      const stillRunning: Array<number> = [];
      let anyFinished: boolean = false;
      for (let i: number = 0; i < this.pendingJobIds.length; i += 1) {
        const jobId: number = this.pendingJobIds[i];
        const status: MinionJobStatus = await client.fetchMinionJobStatus(jobId);
        if (this.destroyed) {
          return;
        }
        if (status.isFinished) {
          anyFinished = true;
        } else if (!status.isFailed) {
          stillRunning.push(jobId);
        }
      }
      this.pendingJobIds = stillRunning;
      if (anyFinished || this.pollCount % 2 === 0) {
        this.thumbRefreshVersion += 1;
      }
      if (stillRunning.length === 0) {
        this.isGeneratingThumbs = false;
        return;
      }
      this.scheduleThumbnailJobPoll();
    } catch (error) {
      this.isGeneratingThumbs = false;
    }
  }

  private stopThumbnailPolling(): void {
    if (this.pollTimer >= 0) {
      clearTimeout(this.pollTimer);
      this.pollTimer = -1;
    }
  }

  private async saveCurrentPageToc(): Promise<void> {
    const title: string = this.tocInputTitle.trim();
    if (this.isSavingToc || title.length === 0 || this.serverUrl.length === 0) {
      return;
    }
    this.isSavingToc = true;
    try {
      const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
      await client.addArchiveTocEntry(this.archiveId, this.currentPageNumber, title);
      const next: Array<ArchiveTocEntry> = this.tocEntries.filter((entry: ArchiveTocEntry) => {
        return entry.page !== this.currentPageNumber;
      });
      next.push(new ArchiveTocEntry(this.currentPageNumber, title));
      next.sort((left: ArchiveTocEntry, right: ArchiveTocEntry) => left.page - right.page);
      this.tocEntries = next;
      this.tocInputTitle = '';
      this.showToast(localized('目录已保存'));
    } catch (error) {
      this.showToast(describeUserFacingError(error, localized('操作失败，请重试')));
    } finally {
      this.isSavingToc = false;
    }
  }

  private async deleteTocEntry(pageNumber: number): Promise<void> {
    if (this.deletingTocPage > 0 || this.serverUrl.length === 0) {
      return;
    }
    this.deletingTocPage = pageNumber;
    try {
      const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
      await client.removeArchiveTocEntry(this.archiveId, pageNumber);
      this.tocEntries = this.tocEntries.filter((entry: ArchiveTocEntry) => {
        return entry.page !== pageNumber;
      });
      if (pageNumber === this.currentPageNumber) {
        this.tocInputTitle = '';
      }
      this.showToast(localized('目录已删除'));
    } catch (error) {
      this.showToast(describeUserFacingError(error, localized('操作失败，请重试')));
    } finally {
      this.deletingTocPage = 0;
    }
  }

  private showToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message });
    } catch (error) {
      // Toast availability must not interrupt reading.
    }
  }
}
