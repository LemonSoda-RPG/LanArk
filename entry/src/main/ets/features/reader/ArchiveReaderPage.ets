import { common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { image } from '@kit.ImageKit';
import { ImageDiskCache } from '../../data/cache/ImageDiskCache';
import { OfflineArchiveCache, OfflineArchiveRecord } from '../../data/cache/OfflineArchiveCache';
import { OfflineProgressRepository } from '../../data/download/OfflineProgressRepository';
import {
  ReaderSettings,
  ReaderSettingsRepository
} from '../../data/config/ReaderSettingsRepository';
import { ServerConfigRepository } from '../../data/config/ServerConfigRepository';
import {
  ImageProgressCallback,
  LanraragiApiClient
} from '../../data/network/LanraragiApiClient';
import {
  ArchiveIndexPayload,
  ArchiveInfoRouteParams,
  ArchiveItem,
  ArchivePagesResult,
  ArchiveTocEntry,
  CategoryItem,
  isTankoubonId,
  ReaderPage,
  ReaderRouteParams,
  ServerConfig,
  TankChapter
} from '../../domain/model/LanraragiModels';
import { describeUserFacingError, localized } from '../../common/Localization';
import { OptionChipsSelector, SegmentedSelector } from '../../common/UiComponents';
import { BookmarkPickerSheet } from '../category/BookmarkPickerSheet';
import { ReaderOverviewSheet } from './ReaderOverviewSheet';
import { GuidedPanelView } from './GuidedPanelView';
import { ImageDimensions } from '../../data/image/DownsamplePlanner';
import { DecodedImageResult, ImageDownsampler } from '../../data/image/ImageDownsampler';
import { MangaPanelCache } from '../../data/image/MangaPanelDetector';
import { AppLog } from '../../data/log/AppLog';

// Zoom threshold that triggers promoting a display-fit decoded page to full
// high-detail resolution from local disk cache without re-downloading.
const READER_HIGH_RES_PROMOTE_SCALE: number = 1.35;

// Every paged image is wrapped in a zoomable Scroll, and Scroll only supports
// pinch zoom while scrollable is ScrollDirection.FREE. ArkUI arbitrates nested
// scrollable gestures child-first, so that Scroll claims the horizontal pan and
// the Swiper never sees it. The reader therefore recognizes the horizontal
// swipe itself, in parallel with the page content, and turns the page through
// the Swiper controller.
const READER_SWIPE_TRIGGER_DISTANCE: number = 12;
const READER_SWIPE_TURN_MIN_DISTANCE: number = 36;
const READER_SWIPE_TURN_VIEWPORT_RATIO: number = 0.12;
const READER_ZOOM_ACTIVE_SCALE: number = 1.01;
// The controls overlay lets touches through to the page below it so that tapping
// the margins still works, so a scrub on the progress bar would otherwise also
// register as a page-turn swipe. This reserves the bar at the bottom of the page.
const READER_CONTROLS_BAR_HEIGHT: number = 158;
// A swipe slides to the next page over this duration (the Swiper's own
// transition timing); taps and slider moves stay instantaneous.
const READER_PAGE_TURN_DURATION_MS: number = 300;
// A cached page still has to be decoded, so it announces a loading state before
// the decode completes even though nothing is downloaded.
const READER_CACHED_PAGE_BYTES: number = 1;
// A page the reader is only preloading waits this long, times its distance from
// the current page, before it starts downloading. Every page of a document used
// to start at once, so the page the user was actually looking at competed for
// the connection with three to five pages behind it. The delay is invisible for
// a page that is off screen, and the current page never waits.
const READER_PRELOAD_STAGGER_MS: number = 150;
// Waiting for an on-demand extraction: how long between polls, and how many.
// Two minutes of patience covers a large archive on slow hardware without
// holding the reader on a spinner forever.
const READER_EXTRACT_RETRY_DELAY_MS: number = 2500;
const READER_EXTRACT_RETRY_LIMIT: number = 48;

/** How far a page has got towards being displayed. */
export enum ReaderPageLoadState {
  Loading = 0,
  Loaded = 1,
  Failed = 2
}

/**
 * Encoding of an image buffer, read from its magic bytes.
 *
 * This is what separates "the server sent WebP" from "the server sent an HTML
 * error page" in a log: both fail to decode, and without the container format a
 * bug report cannot be acted on.
 */
function describeImageFormat(buffer: ArrayBuffer): string {
  const head: Uint8Array = new Uint8Array(buffer.slice(0, 16));
  if (head.length >= 12 && head[0] === 0x52 && head[1] === 0x49 && head[2] === 0x46 &&
    head[3] === 0x46 && head[8] === 0x57 && head[9] === 0x45 && head[10] === 0x42) {
    return head[12] === 0x56 && head[13] === 0x50 && head[14] === 0x38 &&
      head[15] === 0x58 ? 'webp(lossless)' : 'webp';
  }
  if (head.length >= 3 && head[0] === 0xFF && head[1] === 0xD8 && head[2] === 0xFF) {
    return 'jpeg';
  }
  if (head.length >= 8 && head[0] === 0x89 && head[1] === 0x50 && head[2] === 0x4E &&
    head[3] === 0x47) {
    return 'png';
  }
  if (head.length >= 4 && head[0] === 0x47 && head[1] === 0x49 && head[2] === 0x46) {
    return 'gif';
  }
  if (head.length >= 2 && head[0] === 0x42 && head[1] === 0x4D) {
    return 'bmp';
  }
  // A document served in place of an image is a common failure, and naming it
  // saves a round trip.
  if (head.length >= 15 && head[0] === 0x3C) {
    return 'html-or-xml';
  }
  return `unknown(${Array.from(head.slice(0, 4)).map((b: number) => b.toString(16).padStart(2, '0')).join(' ')})`;
}

/** Compact byte count for the loading readout, e.g. `1.2 MB`. */
function formatBytes(bytes: number): string {  if (!Number.isFinite(bytes) || bytes <= 0) {
    return '0 B';
  }
  if (bytes < 1024) {
    return `${Math.round(bytes)} B`;
  }
  if (bytes < 1024 * 1024) {
    return `${(bytes / 1024).toFixed(1)} KB`;
  }
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

function emptyArchive(): ArchiveItem {
  const payload: ArchiveIndexPayload = {
    arcid: '',
    extension: '',
    isnew: false,
    tags: '',
    title: '',
    pagecount: 0,
    progress: 0
  };
  return new ArchiveItem(payload);
}

function emptyRouteParams(): ReaderRouteParams {
  return new ReaderRouteParams(emptyArchive(), true);
}

class ReaderPageDataSource implements IDataSource {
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

class ReaderSpread {
  readonly earlierPage: ReaderPage;
  readonly laterPage: ReaderPage | undefined;
  readonly startIndex: number;
  readonly endIndex: number;

  constructor(
    earlierPage: ReaderPage,
    laterPage: ReaderPage | undefined,
    startIndex: number,
    endIndex: number
  ) {
    this.earlierPage = earlierPage;
    this.laterPage = laterPage;
    this.startIndex = startIndex;
    this.endIndex = endIndex;
  }
}

class ReaderSpreadDataSource implements IDataSource {
  private spreads: Array<ReaderSpread> = [];
  private listeners: Array<DataChangeListener> = [];

  totalCount(): number {
    return this.spreads.length;
  }

  getData(index: number): ReaderSpread {
    return this.spreads[index];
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

  replace(spreads: Array<ReaderSpread>): void {
    this.spreads = spreads;
    this.listeners.forEach((listener: DataChangeListener) => {
      listener.onDataReloaded();
    });
  }
}

@Component
struct ReaderImageView {
  page: ReaderPage = new ReaderPage('', 1);
  archiveId: string = '';
  serverUrl: string = '';
  apiKey: string = '';
  continuous: boolean = false;
  @Prop doublePage: boolean = false;
  @Prop imageAlignment: Alignment = Alignment.Center;
  // This is a one-way input so an active waterfall page is relaid out when
  // the parent changes the reading width. Keeping it on the page component
  // avoids scaling the List viewport itself.
  @Prop contentWidthPercent: number = 100;
  @Prop interpolationIndex: number = 3;
  // Pages outside this window are neither waiting nor preloading, so they never
  // report: a waterfall list keeps hundreds of children alive and a rebuild per
  // finished page would be pure noise. The window moves as the reader turns
  // pages, so a page decoded while it was outside reports again when it enters.
  @Prop @Watch('onReportWindowChanged') reportWindowStart: number = 1;
  @Prop @Watch('onReportWindowChanged') reportWindowEnd: number = 1;
  // Set by the parent for the page being displayed. Decides whether this page
  // skips the download queue, so it is read before the report window settles.
  @Prop pageIsCurrent: boolean = false;
  resolvePagePath: ((pageNumber: number) => Promise<string>) | undefined = undefined;
  onZoomChanged: (scale: number) => void = (scale: number): void => {};
  onLoadStateChanged: (pageNumber: number, state: ReaderPageLoadState) => void =
    (pageNumber: number, state: ReaderPageLoadState): void => {};
  @State private pixelMap: image.PixelMap | undefined = undefined;
  @State private isLoading: boolean = false;
  @State private errorMessage: string = '';
  @State private imageAspectRatio: number = 0.707;
  @State private zoomScale: number = 1;
  @State private viewportWidth: number = 1;
  @State private viewportHeight: number = 1;
  @State private progressReceived: number = 0;
  @State private progressTotal: number = 0;
  // Set when the component is destroyed; a decode still awaiting at that point
  // would otherwise assign `pixelMap` after the only release ran.
  private destroyed: boolean = false;
  // Pending preload delay, or -1. Cleared with the component so a page that is
  // scrolled away never starts a download it no longer needs.
  private preloadTimer: number = -1;
  // Tracks whether pinching to zoom can promote this page to higher native
  // detail from the local disk cache.
  private canPromoteForZoom: boolean = false;
  private isPromotingHighRes: boolean = false;
  private highResPromoted: boolean = false;

  aboutToAppear(): void {
    this.scheduleLoad();
  }

  /**
   * Starts this page's download, unless it is only being preloaded.
   *
   * A preloaded page gives the current one a head start: it waits a moment that
   * grows with its distance from the current page, so the reader's own requests
   * are sent and answered first. Opening the page while it waits loads it
   * immediately, and the pending timer is cancelled with the component.
   */
  private scheduleLoad(): void {
    if (!this.isPreloadedPage()) {
      this.loadImage();
      return;
    }
    const distance: number = Math.max(this.page.pageNumber - this.reportWindowStart, 1);
    try {
      this.preloadTimer = setTimeout(() => {
        this.preloadTimer = -1;
        this.loadImage();
      }, READER_PRELOAD_STAGGER_MS * distance);
    } catch (error) {
      // Without a timer the page waits for its turn in the list instead.
    }
  }

  /** True for a page that is only fetched ahead of the current one. */
  private isPreloadedPage(): boolean {
    return this.reportWindowStart > 0 && this.page.pageNumber > this.reportWindowStart;
  }

  aboutToDisappear(): void {
    this.destroyed = true;
    if (this.preloadTimer >= 0) {
      clearTimeout(this.preloadTimer);
      this.preloadTimer = -1;
    }
    this.releasePageImage();
  }

  private releasePageImage(): void {
    if (this.pixelMap !== undefined) {
      this.pixelMap.release().catch(() => {});
      this.pixelMap = undefined;
    }
  }

  build() {
    if (this.continuous) {
      Stack() {
        this.imageContent()
      }
      .width(`${this.contentWidthPercent}%`)
      .aspectRatio(this.imageAspectRatio)
      .backgroundColor(Color.Black)
      } else {
        Scroll() {
          Stack() {
            this.imageContent()
          }
        .width('100%')
        .height('100%')
      }
      .width('100%')
      .height('100%')
      .scrollable(ScrollDirection.FREE)
      .minZoomScale(0.5)
      .maxZoomScale(5)
      .zoomScale(this.zoomScale)
      .enableBouncesZoom(true)
      .scrollBar(BarState.Off)
        .onDidZoom((scale: number) => {
          this.zoomScale = scale;
          this.onZoomChanged(scale);
          if (scale >= READER_HIGH_RES_PROMOTE_SCALE &&
            this.canPromoteForZoom && !this.highResPromoted && !this.isPromotingHighRes) {
            this.promoteToHighRes();
          }
        })
        .onAreaChange((oldValue: Area, newValue: Area) => {
          if (typeof newValue.width === 'number' && newValue.width > 0) {
            this.viewportWidth = newValue.width;
          }
          if (typeof newValue.height === 'number' && newValue.height > 0) {
            this.viewportHeight = newValue.height;
          }
        })
        .backgroundColor(Color.Black)
      }
  }

  @Builder
  private imageContent() {
    Stack({
      alignContent: this.doublePage ? this.imageAlignment : Alignment.Center
    }) {
      if (this.pixelMap !== undefined) {
        if (this.doublePage) {
          if (this.shouldFitDoublePageByWidth()) {
            Image(this.pixelMap as image.PixelMap)
              .width('100%')
              .aspectRatio(this.imageAspectRatio)
              .objectFit(ImageFit.Fill)
              .interpolation(this.imageInterpolation())
          } else {
            Image(this.pixelMap as image.PixelMap)
              .height('100%')
              .aspectRatio(this.imageAspectRatio)
              .objectFit(ImageFit.Fill)
              .interpolation(this.imageInterpolation())
          }
        } else {
          Image(this.pixelMap as image.PixelMap)
            .width('100%')
            .height('100%')
            .objectFit(ImageFit.Contain)
            .interpolation(this.imageInterpolation())
        }
      } else if (this.isLoading) {
        Column({ space: 12 }) {
          LoadingProgress()
            .width(38)
            .height(38)
            .color('#FF4C8DFF')
          Text(localized(`正在加载第 ${this.page.pageNumber} 页`,
            `Loading page ${this.page.pageNumber}`))
            .fontSize(13.5)
            .fontWeight(FontWeight.Medium)
            .fontColor('#EBFFFFFF')
          // A cached page reports a byte count too, so the decode phase of a
          // large page shows a readout instead of only a spinner.
          if (this.progressReceived > 0) {
            this.percentProgress()
          }
        }
        .padding({ left: 22, right: 22, top: 18, bottom: 18 })
        .backgroundColor('#B3111620')
        .borderRadius(20)
        .border({ width: 0.5, color: '#24FFFFFF' })
      } else {
        Column({ space: 14 }) {
          Text(this.errorMessage.length > 0 ? this.errorMessage : localized('页面加载失败'))
            .copyOption(CopyOptions.LocalDevice)
            .fontSize(14)
            .lineHeight(20)
            .fontColor('#EBFFFFFF')
            .textAlign(TextAlign.Center)
          Button(localized('重试'))
            .height(40)
            .padding({ left: 24, right: 24 })
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(Color.White)
            .backgroundColor('#FF4C8DFF')
            .borderRadius(20)
            .onClick(() => {
              this.loadImage();
            })
        }
        .padding({ left: 24, right: 24, top: 20, bottom: 20 })
        .constraintSize({ maxWidth: 280 })
        .backgroundColor('#B3111620')
        .borderRadius(20)
        .border({ width: 0.5, color: '#24FFFFFF' })
      }
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  private percentProgress() {
    Column({ space: 7 }) {
      Row() {
        Text(this.progressPercent() >= 100 ?
          localized('正在解码…') : localized('正在下载…'))
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(12)
          .fontColor('#B3FFFFFF')
          .layoutWeight(1)

        Text(`${this.progressPercent()}%`)
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(Color.White)
      }
      .width('100%')

      Progress({
        value: this.progressReceived,
        total: this.progressTotal,
        type: ProgressType.Linear
      })
        .width('100%')
        .height(4)
        .color('#FF3F7CFF')
        .backgroundColor('#40FFFFFF')

      Text(`${formatBytes(this.progressReceived)} / ${formatBytes(this.progressTotal)}`)
        .copyOption(CopyOptions.LocalDevice)
        .fontSize(11)
        .fontColor('#99FFFFFF')
        .width('100%')
        .textAlign(TextAlign.End)
    }
    .width(230)
  }

  private progressPercent(): number {
    if (this.progressTotal <= 0) {
      // Bytes are already here — the page came from the cache — so nothing is
      // left but the decode. `READER_CACHED_PAGE_BYTES` is what marks that.
      return this.progressReceived > 0 ? 100 : 0;
    }
    return Math.min(Math.round(this.progressReceived / this.progressTotal * 100), 100);
  }

  private shouldFitDoublePageByWidth(): boolean {
    if (this.viewportWidth <= 0 || this.viewportHeight <= 0) {
      return true;
    }
    return this.imageAspectRatio >= this.viewportWidth / this.viewportHeight;
  }

  private imageInterpolation(): ImageInterpolation {
    switch (this.interpolationIndex) {
      case 0:
        return ImageInterpolation.None;
      case 1:
        return ImageInterpolation.Low;
      case 2:
        return ImageInterpolation.Medium;
      default:
        return ImageInterpolation.High;
    }
  }

  private async loadImage(): Promise<void> {
    // Reached either right away for the current page, or after the preload
    // delay. Either way the wait is over now.
    if (this.preloadTimer >= 0) {
      clearTimeout(this.preloadTimer);
      this.preloadTimer = -1;
    }
    if (this.isLoading || this.destroyed) {
      return;
    }
    if (this.page.path.length === 0 && this.resolvePagePath === undefined) {
      return;
    }
    this.isLoading = true;
    this.errorMessage = '';
    this.progressReceived = 0;
    this.progressTotal = 0;
    this.reportLoadState(ReaderPageLoadState.Loading);
    let effectivePath: string = this.page.path;
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      const cache: ImageDiskCache = new ImageDiskCache(context, this.serverUrl);
      const offlineCache: OfflineArchiveCache =
        new OfflineArchiveCache(context, this.serverUrl);
      let buffer: ArrayBuffer | undefined = offlineCache.readPage(
        this.archiveId,
        this.page.pageNumber
      );
      if (buffer === undefined) {
        buffer = cache.readPage(this.archiveId, this.page.pageNumber);
      }
      let shouldCache: boolean = false;
      if (buffer === undefined) {
        if (effectivePath.length === 0 && this.resolvePagePath !== undefined) {
          effectivePath = await this.resolvePagePath(this.page.pageNumber);
          if (this.destroyed) {
            return;
          }
          if (effectivePath.length === 0) {
            throw new Error(localized('获取档案页面失败'));
          }
        }
        if (this.serverUrl.length === 0) {
          throw new Error(localized('离线页面不存在，请重新下载档案'));
        }
        const client: LanraragiApiClient =
          new LanraragiApiClient(this.serverUrl, this.apiKey);
        const resolvedPage: ReaderPage = effectivePath === this.page.path ?
          this.page : new ReaderPage(effectivePath, this.page.pageNumber);
        buffer = await client.fetchArchivePage(
          resolvedPage,
          this.archiveId,
          (receivedBytes: number, totalBytes: number): void => {
            // The request outlives this component: the progress callback can
            // fire after the page was scrolled away, and writing @State then
            // would wake a destroyed component for the rest of the download.
            if (this.destroyed) {
              return;
            }
            this.progressReceived = receivedBytes;
            this.progressTotal = totalBytes;
          },
          // `priority` means "this is the page being read": it skips the queue.
          // Taken from the parent rather than from the report window, which can
          // still hold its initial value during the first `aboutToAppear`.
          this.pageIsCurrent,
          // `abortable`: closing this document destroys the request instead of
          // leaving it to hold the download queue for the next one.
          true
        );
        shouldCache = buffer !== undefined;
      } else {
        // A cached page is still decoded, which is the whole wait for a large
        // one on a slow device. Its bytes count as complete, so the readout says
        // the remaining wait is the decode.
        this.progressReceived = READER_CACHED_PAGE_BYTES;
        this.progressTotal = 0;
      }
      if (buffer === undefined) {
        throw new Error(localized('服务器暂未生成该页面'));
      }
      const source: image.ImageSource = image.createImageSource(buffer);
      try {
        const imageInfo: image.ImageInfo = await source.getImageInfo();
        // Checked after the await: the page may have been scrolled away while
        // the header was being read.
        if (this.destroyed) {
          return;
        }
        if (imageInfo.size.width > 0 && imageInfo.size.height > 0) {
          this.imageAspectRatio = imageInfo.size.width / imageInfo.size.height;
        }
        // Written before the decode is attempted: a page that fails to load is
        // exactly when the format and dimensions matter.
        AppLog.detail('reader',
          `page ${this.page.pageNumber} "${effectivePath}" ${buffer.byteLength} bytes ` +
          `format=${describeImageFormat(buffer)} ${imageInfo.size.width}x${imageInfo.size.height}`);
        const viewportPx: ImageDimensions | undefined = this.resolveViewportPixels();
        const decodedResult: DecodedImageResult | undefined =
          await ImageDownsampler.decodeReaderPage(
            source,
            imageInfo,
            viewportPx !== undefined ? viewportPx.width : 0,
            viewportPx !== undefined ? viewportPx.height : 0,
            this.continuous,
            this.doublePage,
            false,
            (): boolean => this.destroyed
          );
        if (shouldCache) {
          cache.writePage(this.archiveId, this.page.pageNumber, buffer);
        }
        if (decodedResult === undefined || this.destroyed) {
          if (decodedResult !== undefined) {
            decodedResult.pixelMap.release().catch(() => {});
          }
          return;
        }
        AppLog.detail('reader',
          `page ${this.page.pageNumber} decoded ${decodedResult.plan.sourceWidth}x${decodedResult.plan.sourceHeight}` +
          ` -> ${decodedResult.plan.targetWidth}x${decodedResult.plan.targetHeight}` +
          ` (steps=${decodedResult.plan.steps.length}, promote=${decodedResult.plan.canPromoteForZoom})`);
        this.canPromoteForZoom = decodedResult.plan.canPromoteForZoom;
        this.highResPromoted = !decodedResult.plan.canPromoteForZoom;
        if (this.pixelMap !== undefined) {
          this.pixelMap.release().catch(() => {});
        }
        this.pixelMap = decodedResult.pixelMap;
        this.reportLoadState(ReaderPageLoadState.Loaded);
      } finally {
        await source.release();
      }
    } catch (error) {
      // The message and the load state are only meaningful while the tile is
      // still on screen; a destroyed one must not be written to.
      if (!this.destroyed) {
        this.errorMessage = this.describeError(error);
        AppLog.error('reader',
          `page ${this.page.pageNumber} "${this.page.path}" failed: ` +
          `${AppLog.describe(error)}`);
        this.reportLoadState(ReaderPageLoadState.Failed);
      }
    } finally {
      // Runs even when the early return above skipped the rest: `isLoading` is
      // this component's own flag, and leaving it set would block a retry if the
      // same instance is ever reused.
      this.isLoading = false;
    }
  }

  /**
   * Resolves the physical pixel dimensions of the reader viewport.
   *
   * Falls back to the default display's physical pixels when `onAreaChange` has
   * not reported the component's own box yet (typical during the first
   * `aboutToAppear` decode).
   */
  private resolveViewportPixels(): ImageDimensions | undefined {
    if (this.viewportWidth > 1 && this.viewportHeight > 1) {
      try {
        const uiContext: UIContext = this.getUIContext();
        const widthPx: number = uiContext.vp2px(this.viewportWidth);
        const heightPx: number = uiContext.vp2px(this.viewportHeight);
        if (widthPx > 0 && heightPx > 0) {
          return new ImageDimensions(widthPx, heightPx);
        }
      } catch (error) {
        // Fall through to display metrics.
      }
    }
    return ImageDownsampler.defaultDisplayPixels();
  }

  /**
   * Seamlessly upgrades a display-fit page to full-detail resolution when the
   * user pinches to zoom, reading directly from the local disk cache.
   */
  private async promoteToHighRes(): Promise<void> {
    if (this.destroyed || this.isPromotingHighRes || this.highResPromoted || !this.canPromoteForZoom) {
      return;
    }
    this.isPromotingHighRes = true;
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      const offlineCache: OfflineArchiveCache =
        new OfflineArchiveCache(context, this.serverUrl);
      let buffer: ArrayBuffer | undefined = offlineCache.readPage(
        this.archiveId,
        this.page.pageNumber
      );
      if (buffer === undefined) {
        const cache: ImageDiskCache = new ImageDiskCache(context, this.serverUrl);
        buffer = cache.readPage(this.archiveId, this.page.pageNumber);
      }
      if (buffer === undefined || this.destroyed) {
        return;
      }
      const source: image.ImageSource = image.createImageSource(buffer);
      try {
        const imageInfo: image.ImageInfo = await source.getImageInfo();
        if (this.destroyed) {
          return;
        }
        const promoted: DecodedImageResult | undefined =
          await ImageDownsampler.decodeReaderPage(
            source,
            imageInfo,
            0,
            0,
            this.continuous,
            this.doublePage,
            true,
            (): boolean => this.destroyed
          );
        if (promoted === undefined || this.destroyed) {
          if (promoted !== undefined) {
            promoted.pixelMap.release().catch(() => {});
          }
          return;
        }
        const previous: image.PixelMap | undefined = this.pixelMap;
        this.pixelMap = promoted.pixelMap;
        this.highResPromoted = true;
        this.canPromoteForZoom = false;
        if (previous !== undefined) {
          previous.release().catch(() => {});
        }
        AppLog.detail('reader',
          `page ${this.page.pageNumber} promoted for zoom -> ` +
          `${promoted.plan.targetWidth}x${promoted.plan.targetHeight} (steps=${promoted.plan.steps.length})`);
      } finally {
        await source.release();
      }
    } catch (error) {
      // Keep the display-tier PixelMap on screen if zoom promotion fails.
    } finally {
      this.isPromotingHighRes = false;
    }
  }

  /**
   * Forwards load state for the pages the reader is showing or is about to show.
   * A waterfall list keeps far-away children alive and silent.
   */
  private reportLoadState(state: ReaderPageLoadState): void {
    if (this.destroyed || !this.isReportedPage()) {
      return;
    }
    this.onLoadStateChanged(this.page.pageNumber, state);
  }

  private isReportedPage(): boolean {
    return this.page.pageNumber >= this.reportWindowStart &&
      this.page.pageNumber <= this.reportWindowEnd;
  }

  /**
   * Re-reports a page whose decode finished before it was in the window.
   *
   * The initial report happens once, when the decode completes; a page that was
   * preloaded off-window at that moment never reported at all, so the reader
   * counted it as missing even though it was ready. Waiting for the window to
   * arrive is what fixes the count, and it also covers a retry that succeeded
   * while the page was not being looked at.
   */
  private onReportWindowChanged(): void {
    if (this.destroyed || this.pixelMap === undefined) {
      return;
    }
    this.reportLoadState(ReaderPageLoadState.Loaded);
  }

  private describeError(error: Object): string {
    return describeUserFacingError(error, localized('页面加载失败'));
  }
}

interface CoverPageDialogResult {
  index: number;
}

@Component
export struct ArchiveReaderPage {
  @Consume('pathStack') private pathStack: NavPathStack = new NavPathStack();
  params: ReaderRouteParams = emptyRouteParams();
  onProgressChanged: (archiveId: string, pageNumber: number) => void =
    (archiveId: string, pageNumber: number): void => {};
  onReaderFullscreenChanged: (active: boolean) => void = (active: boolean): void => {};
  @State private pages: Array<ReaderPage> = [];
  @State private currentPageIndex: number = 0;
  @State private isLoading: boolean = false;
  /**
   * Set when the reader is destroyed, so work started for it can stop.
   *
   * Only `aboutToBeDeleted` sets this: `aboutToDisappear` also fires when archive
   * information is pushed on top, and the reader is still there afterwards.
   */
  private disposed: boolean = false;
  /** The pending extraction poll, so it can be cancelled on destroy. */
  private extractionTimer: number = -1;
  @State private errorMessage: string = '';
  @State private serverUrl: string = '';
  @State private apiKey: string = '';
  @State private controlsVisible: boolean = false;
  @State private readerSettingsVisible: boolean = false;
  @State private tankChapters: Array<TankChapter> = [];
  @State private tankChaptersVisible: boolean = false;
  private tankChapterLoadingTasks: Map<string, Promise<Array<ReaderPage>>> =
    new Map<string, Promise<Array<ReaderPage>>>();
  private loadedTankChapterIds: Set<string> = new Set<string>();
  @State private overviewVisible: boolean = false;
  @State private overviewInitialTab: number = 0;
  @State private bookmarkPickerVisible: boolean = false;
  @State private tocEntries: Array<ArchiveTocEntry> = [];
  @State private memberCategoryIds: Array<string> = [];
  @StorageProp('lanarkCategoriesChangedToken') @Watch('onGlobalCategoriesChanged')
  private categoriesChangedToken: string = '';
  @State private isUpdatingCover: boolean = false;
  @State private readDirectionIndex: number = 0;
  @State private readerModeIndex: number = 0;
  @State private doublePageOffset: number = 0;
  @State private preloadPageCount: number = 3;
  @State private interpolationIndex: number = 3;
  @State private panelExpandPercent: number = 0;
  // How many of the pages after the current one are ready to display.
  @State private preloadedAheadCount: number = 0;
  @State private preloadedAheadTotal: number = 0;
  // Loading state per page number; only pages near the current one are tracked.
  private pageLoadStates: Map<number, ReaderPageLoadState> =
    new Map<number, ReaderPageLoadState>();
  @State private offlineProgress: number = 0;
  @State private readerViewportWidth: number = 1;
  @State private readerViewportHeight: number = 1;
  @State private waterfallScale: number = 1;
  @State private pageZoomScale: number = 1;
  @State private guidedStartFromLastPanel: boolean = false;
  private waterfallScaleStart: number = 1;
  private horizontalSwipeOffset: number = 0;
  private horizontalSwipeSuppressed: boolean = false;
  private swiperController: SwiperController = new SwiperController();
  private verticalScroller: Scroller = new Scroller();
  private pageDataSource: ReaderPageDataSource = new ReaderPageDataSource();
  private spreadDataSource: ReaderSpreadDataSource = new ReaderSpreadDataSource();
  private readerFullscreenEnabled: boolean = false;
  private readerWindowRequestId: number = 0;

  aboutToAppear(): void {
    // A page request from the document opened before this one can still be in
    // flight — the reader was closed while its page was being fetched, and a page
    // the server cannot produce never answers at all. Such a request keeps the
    // download queue's single slot, so every page of this document would only
    // queue: the first page loads and the rest never start. Kill it here, before
    // this reader asks for anything.
    LanraragiApiClient.abortPageImageRequests();
    this.enterReaderFullscreen();
    this.loadPages();
  }

  aboutToDisappear(): void {
    // Before anything else: work started for this reader checks this flag after
    // every await, so setting it first keeps later writes off a dead component.
    this.disposed = true;
    this.flushRemoteProgressSync();
    // The page still being fetched is killed rather than left to finish. Left
    // alone it would hold the connection and the download queue's only slot until
    // the server answered, which for a page it cannot produce is never, and the
    // next document would open with every page stuck behind it.
    LanraragiApiClient.abortPageImageRequests();
    if (this.extractionTimer >= 0) {
      clearTimeout(this.extractionTimer);
      this.extractionTimer = -1;
    }
    this.restoreReaderWindow();
    MangaPanelCache.clearArchive(this.params.archive.id);
    // Explicit downloads live in OfflineArchiveCache and cover cache is untouched.
    this.clearReaderPageCache();
  }

  private clearReaderPageCache(): void {
    if (this.params.archive.id.length === 0) {
      return;
    }
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      const cache: ImageDiskCache = new ImageDiskCache(context, this.serverUrl);
      cache.clearArchivePagesAsync(this.params.archive.id).catch(() => {});
    } catch (error) {
      // A document that cannot be cleaned up just frees its space later.
    }
  }

  build() {
    NavDestination() {
      Stack({ alignContent: Alignment.Center }) {
        if (this.isLoading) {
          Column({ space: 14 }) {
            LoadingProgress()
              .width(48)
              .height(48)
              .color(Color.White)
            Text(localized('正在准备档案…'))
              .copyOption(CopyOptions.LocalDevice)
              .fontSize(16)
              .fontColor(Color.White)
          }
        } else if (this.errorMessage.length > 0) {
          Column({ space: 16 }) {
            Text(this.errorMessage)
              .copyOption(CopyOptions.LocalDevice)
              .fontSize(16)
              .fontColor(Color.White)
              .textAlign(TextAlign.Center)
            Button(localized('重试'))
              .onClick(() => {
                this.loadPages();
              })
          }
          .padding(28)
        } else if (this.pages.length > 0) {
          if (this.readerModeIndex === 3) {
            GuidedPanelView({
              pageNumber: this.pages[this.currentPageIndex].pageNumber,
              pagePath: this.pages[this.currentPageIndex].path,
              archiveId: this.params.archive.id,
              serverUrl: this.serverUrl,
              apiKey: this.apiKey,
              readDirectionIndex: this.readDirectionIndex,
              interpolationIndex: this.interpolationIndex,
              panelExpandPercent: this.panelExpandPercent,
              startFromLastPanel: this.guidedStartFromLastPanel,
              controlsVisible: this.controlsVisible,
              resolvePagePath: this.tankChapters.length > 0 ?
                (pageNumber: number): Promise<string> => this.resolveTankPagePath(pageNumber) :
                undefined,
              resolveUpcomingPages: (fromPageNumber: number): Array<ReaderPage> =>
                this.upcomingGuidedPages(fromPageNumber),
              onRequestPageTurn: (delta: number, landOnLastPanel: boolean): void => {
                const nextIndex: number = this.currentPageIndex + delta;
                if (nextIndex >= 0 && nextIndex < this.pages.length) {
                  this.guidedStartFromLastPanel = landOnLastPanel;
                  this.goToPage(nextIndex, false);
                }
              },
              onToggleControls: (): void => {
                this.controlsVisible = !this.controlsVisible;
              },
              onToggleDirection: (): void => {
                this.applyCurrentReaderDirection(this.readDirectionIndex === 1 ? 0 : 1);
              },
              onPageStateChanged: (pageNumber: number, stateCode: number): void => {
                const loadState: ReaderPageLoadState = stateCode === 1 ?
                  ReaderPageLoadState.Loaded :
                  (stateCode === 2 ? ReaderPageLoadState.Failed : ReaderPageLoadState.Loading);
                this.handlePageLoadState(pageNumber, loadState);
              }
            })
          } else if (this.readerModeIndex === 2) {
            List({
              space: 0,
              scroller: this.verticalScroller,
              initialIndex: this.currentPageIndex
            }) {
              LazyForEach(this.pageDataSource, (page: ReaderPage) => {
                ListItem() {
                  Row() {
                    ReaderImageView({
                      page: page,
                      archiveId: this.params.archive.id,
                      serverUrl: this.serverUrl,
                      apiKey: this.apiKey,
                      continuous: true,
                      contentWidthPercent: this.waterfallScale * 100,
                      interpolationIndex: this.interpolationIndex,
                      reportWindowStart: this.pageNumberAt(this.currentPageIndex),
                      reportWindowEnd: this.preloadWindowEndPageNumber(),
                      pageIsCurrent: page.pageNumber === this.pageNumberAt(this.currentPageIndex),
                      resolvePagePath: this.tankChapters.length > 0 ?
                        (pageNumber: number): Promise<string> => this.resolveTankPagePath(pageNumber) :
                        undefined,
                      onLoadStateChanged: (pageNumber: number, state: ReaderPageLoadState): void => {
                        this.handlePageLoadState(pageNumber, state);
                      }
                    })
                  }
                  .width('100%')
                  .justifyContent(FlexAlign.Center)
                }
              }, (page: ReaderPage) => `vertical-${page.pageNumber}`)
            }
            .width('100%')
            .height('100%')
            .cachedCount(this.preloadPageCount)
            .scrollBar(BarState.Off)
            .edgeEffect(EdgeEffect.Spring)
            .onScrollIndex((start: number, end: number, center: number) => {
              this.onVisiblePageChanged(center);
            })
            .onAreaChange((oldValue: Area, newValue: Area) => {
              if (typeof newValue.width === 'number' && newValue.width > 0) {
                this.readerViewportWidth = newValue.width;
              }
            })
            .onClick((event: ClickEvent) => {
              this.toggleControlsFromCenter(event.x);
            })
            .gesture(
              PinchGesture({ fingers: 2 })
                .onActionStart(() => {
                  this.waterfallScaleStart = this.waterfallScale;
                })
                .onActionUpdate((event: GestureEvent) => {
                  this.waterfallScale = this.clampScale(
                    this.waterfallScaleStart * event.scale,
                    0.5,
                    2.5
                  );
                })
            )
          } else if (this.readerModeIndex === 1) {
            Swiper(this.swiperController) {
              LazyForEach(this.spreadDataSource, (spread: ReaderSpread) => {
                this.doublePageSpread(spread)
              }, (spread: ReaderSpread) =>
                `spread-${spread.startIndex}-${spread.endIndex}-${this.doublePageOffset}`)
            }
            .index(this.currentSpreadIndex())
            .loop(false)
            .indicator(false)
            .duration(READER_PAGE_TURN_DURATION_MS)
            .direction(this.readDirectionIndex === 1 ? Direction.Rtl : Direction.Ltr)
            .cachedCount(this.preloadPageCount)
            .disableSwipe(true)
            .onChange((index: number) => {
              this.pageZoomScale = 1;
              this.onVisibleSpreadChanged(index);
            })
            .parallelGesture(
              PanGesture({
                fingers: 1,
                direction: PanDirection.Horizontal,
                distance: READER_SWIPE_TRIGGER_DISTANCE
              })
                .onActionStart((event: GestureEvent) => {
                  this.handleReaderSwipeStart(event);
                })
                .onActionUpdate((event: GestureEvent) => {
                  this.handleReaderSwipeUpdate(event);
                })
                .onActionEnd(() => {
                  this.handleReaderSwipeEnd();
                })
                .onActionCancel(() => {
                  this.handleReaderSwipeCancel();
                })
            )
            .width('100%')
            .height('100%')
            .onAreaChange((oldValue: Area, newValue: Area) => {
              if (typeof newValue.width === 'number' && newValue.width > 0) {
                this.readerViewportWidth = newValue.width;
              }
              if (typeof newValue.height === 'number' && newValue.height > 0) {
                this.readerViewportHeight = newValue.height;
              }
            })
            .onClick((event: ClickEvent) => {
              this.handleHorizontalTap(event.x, event.y);
            })
          } else {
            Swiper(this.swiperController) {
              LazyForEach(this.pageDataSource, (page: ReaderPage) => {
                ReaderImageView({
                  page: page,
                  archiveId: this.params.archive.id,
                  serverUrl: this.serverUrl,
                  apiKey: this.apiKey,
                  continuous: false,
                  interpolationIndex: this.interpolationIndex,
                  reportWindowStart: this.pageNumberAt(this.currentPageIndex),
                  reportWindowEnd: this.preloadWindowEndPageNumber(),
                  pageIsCurrent: page.pageNumber === this.pageNumberAt(this.currentPageIndex),
                  resolvePagePath: this.tankChapters.length > 0 ?
                    (pageNumber: number): Promise<string> => this.resolveTankPagePath(pageNumber) :
                    undefined,
                  onZoomChanged: (scale: number): void => {
                    this.pageZoomScale = scale;
                  },
                  onLoadStateChanged: (pageNumber: number, state: ReaderPageLoadState): void => {
                    this.handlePageLoadState(pageNumber, state);
                  }
                })
              }, (page: ReaderPage) => `horizontal-${page.pageNumber}`)
            }
            .index(this.currentPageIndex)
            .loop(false)
            .indicator(false)
            .duration(READER_PAGE_TURN_DURATION_MS)
            .direction(this.readDirectionIndex === 1 ? Direction.Rtl : Direction.Ltr)
            .cachedCount(this.preloadPageCount)
            .disableSwipe(true)
            .onChange((index: number) => {
              this.pageZoomScale = 1;
              this.onVisiblePageChanged(index);
            })
            .parallelGesture(
              PanGesture({
                fingers: 1,
                direction: PanDirection.Horizontal,
                distance: READER_SWIPE_TRIGGER_DISTANCE
              })
                .onActionStart((event: GestureEvent) => {
                  this.handleReaderSwipeStart(event);
                })
                .onActionUpdate((event: GestureEvent) => {
                  this.handleReaderSwipeUpdate(event);
                })
                .onActionEnd(() => {
                  this.handleReaderSwipeEnd();
                })
                .onActionCancel(() => {
                  this.handleReaderSwipeCancel();
                })
            )
            .width('100%')
            .height('100%')
            .onAreaChange((oldValue: Area, newValue: Area) => {
              if (typeof newValue.width === 'number' && newValue.width > 0) {
                this.readerViewportWidth = newValue.width;
              }
              if (typeof newValue.height === 'number' && newValue.height > 0) {
                this.readerViewportHeight = newValue.height;
              }
            })
            .onClick((event: ClickEvent) => {
              this.handleHorizontalTap(event.x, event.y);
            })
          }
        }

        if (this.controlsVisible) {
          // Floating top frosted-glass header with title and quick actions.
          Stack({ alignContent: Alignment.Top }) {
            Row({ space: 10 }) {
              Button({ type: ButtonType.Circle }) {
                Image($r('app.media.icon_chevron_left'))
                  .width(21)
                  .height(21)
                  .renderMode(ImageRenderMode.Template)
                  .fillColor(Color.White)
              }
              .width(38)
              .height(38)
              .backgroundColor('#24FFFFFF')
              .accessibilityText(localized('返回档案库'))
              .onClick(() => {
                this.exitReader();
              })

              Text(this.params.archive.title)
                .fontSize(14.5)
                .fontWeight(FontWeight.Medium)
                .fontColor(Color.White)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)

              if (this.readerModeIndex === 1) {
                Button(this.doublePageOffset === 0 ? '1+2' : '2+3')
                  .height(34)
                  .padding({ left: 11, right: 11 })
                  .fontSize(12)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(Color.White)
                  .backgroundColor('#33FFFFFF')
                  .borderRadius(17)
                  .accessibilityText(this.doublePageOffset === 0 ?
                    localized('当前从第一页开始双页配对，点击改为第二页开始', 'Currently pairing from page 1; tap to start from page 2') :
                    localized('当前从第二页开始双页配对，点击改为第一页开始', 'Currently pairing from page 2; tap to start from page 1'))
                  .onClick(() => {
                    this.toggleDoublePageOffset();
                  })
              } else if (this.readerModeIndex === 2 &&
                Math.abs(this.waterfallScale - 1) > 0.01) {
                Button(`${Math.round(this.waterfallScale * 100)}%`)
                  .height(34)
                  .padding({ left: 11, right: 11 })
                  .fontSize(12)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(Color.White)
                  .backgroundColor('#33FFFFFF')
                  .borderRadius(17)
                  .accessibilityText(localized('重置瀑布页面宽度'))
                  .onClick(() => {
                    this.waterfallScale = 1;
                  })
              }

              if (this.tankChapters.length > 1) {
                Button({ type: ButtonType.Circle }) {
                  Image($r('app.media.icon_category'))
                    .width(20)
                    .height(20)
                    .renderMode(ImageRenderMode.Template)
                    .fillColor(Color.White)
                }
                .width(38)
                .height(38)
                .backgroundColor('#24FFFFFF')
                .accessibilityText(localized('选择单行本内的档案'))
                .onClick(() => {
                  this.readerSettingsVisible = false;
                  this.overviewVisible = false;
                  this.bookmarkPickerVisible = false;
                  this.tankChaptersVisible = true;
                })
              }

              Button({ type: ButtonType.Circle }) {
                Image($r('app.media.icon_info'))
                  .width(20)
                  .height(20)
                  .renderMode(ImageRenderMode.Template)
                  .fillColor(Color.White)
              }
              .width(38)
              .height(38)
              .backgroundColor('#24FFFFFF')
              .accessibilityText(localized('查看档案标签和操作'))
              .onClick(() => {
                this.openArchiveInfo();
              })

              Button({ type: ButtonType.Circle }) {
                Image($r('app.media.icon_settings'))
                  .width(20)
                  .height(20)
                  .renderMode(ImageRenderMode.Template)
                  .fillColor(Color.White)
              }
              .width(38)
              .height(38)
              .backgroundColor('#24FFFFFF')
              .accessibilityText(localized('当前文档阅读设置'))
              .onClick(() => {
                this.readerSettingsVisible = true;
              })
            }
            .width('100%')
            .constraintSize({ maxWidth: 680 })
            .padding({ left: 10, right: 10, top: 8, bottom: 8 })
            .backgroundColor('#CC111620')
            .backgroundBlurStyle(BlurStyle.BACKGROUND_THIN)
            .borderRadius(28)
            .border({ width: 0.5, color: '#29FFFFFF' })
            .shadow({ radius: 22, color: '#80000000', offsetX: 0, offsetY: 6 })
            .transition(TransitionEffect.OPACITY.animation({ duration: 180, curve: Curve.EaseOut }))
          }
          .width('100%')
          .height('100%')
          .padding({ left: 12, right: 12, top: 12 })
          .hitTestBehavior(HitTestMode.Transparent)

          // Floating bottom frosted-glass scrubber dock.
          Stack({ alignContent: Alignment.Bottom }) {
            Column({ space: 10 }) {
              Row({ space: 8 }) {
                this.preloadedAheadRow()

                if (!this.params.offline && this.serverUrl.length > 0 && this.pages.length > 0) {
                  Button(this.isUpdatingCover ? localized('更新中…') : localized('设为封面'))
                    .height(26)
                    .padding({ left: 10, right: 10 })
                    .fontSize(11)
                    .fontWeight(FontWeight.Medium)
                    .fontColor('#FF8AB4FF')
                    .backgroundColor('#2B4C8DFF')
                    .borderRadius(99)
                    .enabled(!this.isUpdatingCover)
                    .accessibilityText(localized('将当前页设为封面'))
                    .onClick(() => {
                      this.handleQuickSetCover();
                    })
                }

                Text(this.readerModeBadge())
                  .fontSize(11)
                  .fontWeight(FontWeight.Medium)
                  .fontColor('#D9FFFFFF')
                  .padding({ left: 9, right: 9, top: 3, bottom: 3 })
                  .backgroundColor('#24FFFFFF')
                  .borderRadius(99)
                  .hitTestBehavior(HitTestMode.None)
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)

              Row({ space: 10 }) {
                Text(this.readerProgressLabel())
                  .fontSize(12.5)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(Color.White)
                  .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                  .backgroundColor('#24FFFFFF')
                  .borderRadius(99)
                  .constraintSize({ minWidth: 64 })
                  .textAlign(TextAlign.Center)

                Slider({
                  value: this.currentPageIndex + 1,
                  min: 1,
                  max: Math.max(this.pages.length, 1),
                  step: 1,
                  style: SliderStyle.OutSet
                })
                  .selectedColor('#FF4C8DFF')
                  .trackColor('#40FFFFFF')
                  .blockColor(Color.White)
                  .layoutWeight(1)
                  .onChange((value: number, mode: SliderChangeMode) => {
                    const targetIndex: number =
                      Math.min(Math.max(Math.round(value) - 1, 0), this.pages.length - 1);
                    this.currentPageIndex = targetIndex;
                    this.moveReaderToIndex(targetIndex);
                    if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
                      this.syncProgress(this.pages[targetIndex]);
                    }
                  })

                Text(`${Math.round((this.currentPageIndex + 1) / Math.max(this.pages.length, 1) * 100)}%`)
                  .fontSize(11.5)
                  .fontWeight(FontWeight.Medium)
                  .fontColor('#B8FFFFFF')
                  .width(38)
                  .textAlign(TextAlign.End)
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)

              Row({ space: 8 }) {
                Row({ space: 6 }) {
                  Image($r('app.media.icon_grid_pages'))
                    .width(15)
                    .height(15)
                    .renderMode(ImageRenderMode.Template)
                    .fillColor('#EBFFFFFF')
                  Text(localized('缩略图'))
                    .fontSize(12)
                    .fontWeight(FontWeight.Medium)
                    .fontColor('#EBFFFFFF')
                    .maxLines(1)
                }
                .height(34)
                .layoutWeight(1)
                .justifyContent(FlexAlign.Center)
                .alignItems(VerticalAlign.Center)
                .borderRadius(17)
                .backgroundColor('#1FFFFFFF')
                .accessibilityText(localized('页面缩略图'))
                .onClick(() => {
                  this.readerSettingsVisible = false;
                  this.overviewInitialTab = 0;
                  this.overviewVisible = true;
                })

                Row({ space: 6 }) {
                  Image($r('app.media.icon_toc'))
                    .width(15)
                    .height(15)
                    .renderMode(ImageRenderMode.Template)
                    .fillColor('#EBFFFFFF')
                  Text(this.tocEntries.length > 0 ?
                    `${localized('目录')} · ${this.tocEntries.length}` :
                    localized('目录'))
                    .fontSize(12)
                    .fontWeight(FontWeight.Medium)
                    .fontColor('#EBFFFFFF')
                    .maxLines(1)
                }
                .height(34)
                .layoutWeight(1)
                .justifyContent(FlexAlign.Center)
                .alignItems(VerticalAlign.Center)
                .borderRadius(17)
                .backgroundColor('#1FFFFFFF')
                .accessibilityText(localized('章节目录'))
                .onClick(() => {
                  this.readerSettingsVisible = false;
                  this.overviewInitialTab = 1;
                  this.overviewVisible = true;
                })

                if (!this.params.offline && this.serverUrl.length > 0) {
                  Row({ space: 6 }) {
                    Image(this.memberCategoryIds.length > 0 ?
                      $r('app.media.icon_bookmark_filled') : $r('app.media.icon_bookmark'))
                      .width(15)
                      .height(15)
                      .renderMode(ImageRenderMode.Template)
                      .fillColor(this.memberCategoryIds.length > 0 ? '#FFFFC44D' : '#EBFFFFFF')
                    Text(this.memberCategoryIds.length > 1 ?
                      `${localized('已收藏')} · ${this.memberCategoryIds.length}` :
                      (this.memberCategoryIds.length > 0 ? localized('已收藏') : localized('收藏')))
                      .fontSize(12)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(this.memberCategoryIds.length > 0 ? '#FFFFC44D' : '#EBFFFFFF')
                      .maxLines(1)
                  }
                  .height(34)
                  .layoutWeight(1)
                  .justifyContent(FlexAlign.Center)
                  .alignItems(VerticalAlign.Center)
                  .borderRadius(17)
                  .backgroundColor(this.memberCategoryIds.length > 0 ? '#2EFFC44D' : '#1FFFFFFF')
                  .accessibilityText(localized('选择收藏夹'))
                  .onClick(() => {
                    this.readerSettingsVisible = false;
                    this.overviewVisible = false;
                    this.bookmarkPickerVisible = true;
                  })
                }
              }
              .width('100%')
            }
            .width('100%')
            .constraintSize({ maxWidth: 640 })
            .padding({ left: 16, right: 16, top: 14, bottom: 14 })
            .margin({ left: 12, right: 12, bottom: 16 })
            .backgroundColor('#D9111620')
            .backgroundBlurStyle(BlurStyle.COMPONENT_THICK)
            .borderRadius(26)
            .border({ width: 0.5, color: '#29FFFFFF' })
            .shadow({ radius: 26, color: '#99000000', offsetX: 0, offsetY: 8 })
            .transition(TransitionEffect.OPACITY.animation({ duration: 180, curve: Curve.EaseOut }))
          }
          .width('100%')
          .height('100%')
          .hitTestBehavior(HitTestMode.Transparent)
        }

        if (this.readerSettingsVisible) {
          Stack({ alignContent: Alignment.Bottom }) {
            Column()
              .width('100%')
              .height('100%')
              .backgroundColor('#73000000')
              .onClick(() => {
                this.readerSettingsVisible = false;
              })

            Column({ space: 18 }) {
              // Sheet handle indicator.
              Row()
                .width(36)
                .height(4)
                .borderRadius(2)
                .backgroundColor('#4DFFFFFF')
                .alignSelf(ItemAlign.Center)

              Row({ space: 10 }) {
                Text(localized('当前文档阅读设置'))
                  .fontSize(18)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(Color.White)
                  .layoutWeight(1)

                Button({ type: ButtonType.Circle }) {
                  Text('×')
                    .fontSize(18)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(Color.White)
                }
                .width(34)
                .height(34)
                .backgroundColor('#24FFFFFF')
                .accessibilityText(localized('取消'))
                .onClick(() => {
                  this.readerSettingsVisible = false;
                })
              }
              .width('100%')

              Column({ space: 10 }) {
                Text(localized('阅读方式'))
                  .fontSize(13)
                  .fontWeight(FontWeight.Medium)
                  .fontColor('#B8FFFFFF')
                  .width('100%')

                SegmentedSelector({
                  options: [localized('单页'), localized('双页'), localized('瀑布'), localized('分镜')],
                  selectedIndex: this.readerModeIndex,
                  darkSurface: true,
                  onSelect: (index: number): void => {
                    this.applyCurrentReaderMode(index);
                  }
                })
              }
              .width('100%')

              Column({ space: 10 }) {
                Text(localized('阅读方向'))
                  .fontSize(13)
                  .fontWeight(FontWeight.Medium)
                  .fontColor('#B8FFFFFF')
                  .width('100%')

                SegmentedSelector({
                  options: [localized('从左向右'), localized('从右向左')],
                  selectedIndex: this.readDirectionIndex,
                  darkSurface: true,
                  onSelect: (index: number): void => {
                    this.applyCurrentReaderDirection(index);
                  }
                })
              }
              .width('100%')

              if (this.readerModeIndex === 3) {
                Column({ space: 10 }) {
                  Text(localized('分镜框选范围', 'Panel box expansion'))
                    .fontSize(13)
                    .fontWeight(FontWeight.Medium)
                    .fontColor('#B8FFFFFF')
                    .width('100%')

                  OptionChipsSelector({
                    options: [
                      localized('默认', 'Default'),
                      '+5%',
                      '+10%',
                      '+15%',
                      '+20%',
                      '+30%'
                    ],
                    selectedIndex: this.panelExpandOptionIndex(),
                    darkSurface: true,
                    onSelect: (index: number): void => {
                      const values: Array<number> = [0, 5, 10, 15, 20, 30];
                      this.panelExpandPercent = values[index] ?? 0;
                    }
                  })
                }
                .width('100%')
              }

              Text(localized('仅对当前文档生效，不会修改设置页中的全局默认值'))
                .fontSize(12)
                .lineHeight(18)
                .fontColor('#8CFFFFFF')
                .width('100%')
            }
            .width('100%')
            .constraintSize({ maxWidth: 560 })
            .padding({ left: 20, right: 20, top: 12, bottom: 28 })
            .backgroundColor('#EB141A24')
            .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
            .borderRadius({ topLeft: 28, topRight: 28 })
            .border({ width: 0.5, color: '#2EFFFFFF' })
            .shadow({ radius: 32, color: '#B3000000', offsetX: 0, offsetY: -6 })
            .transition(TransitionEffect.OPACITY.animation({ duration: 200, curve: Curve.EaseOut }))
          }
          .width('100%')
          .height('100%')
          .position({ x: 0, y: 0 })
          .zIndex(20)
        }

        if (this.tankChaptersVisible) {
          Stack({ alignContent: Alignment.Bottom }) {
            Column()
              .width('100%')
              .height('100%')
              .backgroundColor('#7A000000')
              .onClick(() => {
                this.tankChaptersVisible = false;
              })

            Column({ space: 14 }) {
              Row()
                .width(36)
                .height(4)
                .borderRadius(2)
                .backgroundColor('#4DFFFFFF')
                .alignSelf(ItemAlign.Center)

              Row({ space: 10 }) {
                Text(localized('选择档案', 'Choose archive'))
                  .fontSize(18)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(Color.White)
                  .layoutWeight(1)
                Button({ type: ButtonType.Circle }) {
                  Text('×')
                    .fontSize(18)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(Color.White)
                }
                .width(34)
                .height(34)
                .backgroundColor('#24FFFFFF')
                .accessibilityText(localized('关闭', 'Close'))
                .onClick(() => {
                  this.tankChaptersVisible = false;
                })
              }
              .width('100%')

              List({
                space: 8,
                initialIndex: this.currentTankChapterIndex()
              }) {
                ForEach(this.tankChapters, (chapter: TankChapter, index: number) => {
                  ListItem() {
                    Row({ space: 12 }) {
                      Text(`${index + 1}`)
                        .width(28)
                        .height(28)
                        .textAlign(TextAlign.Center)
                        .fontSize(13)
                        .fontWeight(FontWeight.Bold)
                        .fontColor(Color.White)
                        .backgroundColor(this.isCurrentTankChapter(chapter) ?
                          '#40FFFFFF' : '#24FFFFFF')
                        .borderRadius(14)
                      Column({ space: 3 }) {
                        Text(chapter.title)
                          .fontSize(14.5)
                          .fontWeight(this.isCurrentTankChapter(chapter) ?
                            FontWeight.Bold : FontWeight.Medium)
                          .fontColor(Color.White)
                          .maxLines(2)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .width('100%')
                        Text(`${chapter.pageCount} ${localized('页', 'pages')} · ` +
                          `${chapter.startPage}-${chapter.endPage}`)
                          .fontSize(12)
                          .fontColor('#B8FFFFFF')
                          .width('100%')
                      }
                      .layoutWeight(1)
                      .alignItems(HorizontalAlign.Start)
                      Image($r('app.media.icon_chevron_right'))
                        .width(16)
                        .height(16)
                        .renderMode(ImageRenderMode.Template)
                        .fillColor('#99FFFFFF')
                    }
                    .width('100%')
                    .padding(12)
                    .backgroundColor(this.isCurrentTankChapter(chapter) ?
                      '#404C8DFF' : '#18FFFFFF')
                    .border({
                      width: 0.5,
                      color: this.isCurrentTankChapter(chapter) ? '#804C8DFF' : '#1FFFFFFF'
                    })
                    .borderRadius(14)
                    .accessibilityText(localized('跳到该档案', 'Jump to this archive'))
                    .onClick(() => {
                      this.tankChaptersVisible = false;
                      this.jumpToOneBasedPage(chapter.startPage);
                    })
                  }
                }, (chapter: TankChapter) =>
                  `tank-chapter-${chapter.archiveId}-${chapter.startPage}`)
              }
              .width('100%')
              .layoutWeight(1)
              .scrollBar(BarState.Off)
              .edgeEffect(EdgeEffect.Spring)
            }
            .width('100%')
            .height('70%')
            .constraintSize({ maxWidth: 640 })
            .padding({ left: 18, right: 18, top: 12, bottom: 24 })
            .backgroundColor('#F0141A24')
            .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
            .borderRadius({ topLeft: 28, topRight: 28 })
            .border({ width: 0.5, color: '#2EFFFFFF' })
            .shadow({ radius: 32, color: '#B3000000', offsetX: 0, offsetY: -6 })
            .transition(TransitionEffect.OPACITY.animation({ duration: 200, curve: Curve.EaseOut }))
          }
          .width('100%')
          .height('100%')
          .position({ x: 0, y: 0 })
          .zIndex(24)
        }

        if (this.overviewVisible && this.pages.length > 0) {
          ReaderOverviewSheet({
            archiveId: this.params.archive.id,
            serverUrl: this.serverUrl,
            apiKey: this.apiKey,
            offline: this.params.offline,
            pages: this.pages,
            tankChapters: this.tankChapters,
            currentPageNumber: this.pageNumberAt(this.currentPageIndex),
            initialTabIndex: this.overviewInitialTab,
            tocEntries: $tocEntries,
            onJumpToPage: (oneBasedPage: number): void => {
              this.jumpToOneBasedPage(oneBasedPage);
            },
            onClose: (): void => {
              this.overviewVisible = false;
            }
          })
        }

        if (this.bookmarkPickerVisible && !this.params.offline && this.serverUrl.length > 0) {
          BookmarkPickerSheet({
            archiveId: this.params.archive.id,
            archiveTitle: this.params.archive.title,
            serverUrl: this.serverUrl,
            apiKey: this.apiKey,
            darkSurface: true,
            initialMemberIds: this.memberCategoryIds,
            onMembershipChanged: (memberIds: Array<string>): void => {
              this.memberCategoryIds = memberIds;
            },
            onManageCategories: (): void => {
              this.pathStack.pushPath({
                name: 'CategoryManage',
                param: new Object()
              });
            },
            onClose: (): void => {
              this.bookmarkPickerVisible = false;
            }
          })
        }
      }
      .width('100%')
      .height(LayoutPolicy.matchParent)
      .ignoreLayoutSafeArea()
      .backgroundColor(Color.Black)
    }
    .hideTitleBar(true)
    .onActive(() => {
      this.enterReaderFullscreen();
    })
    .onInactive(() => {
      this.restoreReaderWindow();
    })
  }

  @Builder
  private doublePageSpread(spread: ReaderSpread) {
    Row({ space: 0 }) {
      if (this.readDirectionIndex === 1) {
        this.doublePageSlot(spread.laterPage, Alignment.End)
        this.doublePageSlot(spread.earlierPage, Alignment.Start)
      } else {
        this.doublePageSlot(spread.earlierPage, Alignment.End)
        this.doublePageSlot(spread.laterPage, Alignment.Start)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#FF101010')
  }

  @Builder
  private doublePageSlot(page: ReaderPage | undefined, alignment: Alignment) {
    Stack() {
      if (page !== undefined) {
        ReaderImageView({
          page: page as ReaderPage,
          archiveId: this.params.archive.id,
          serverUrl: this.serverUrl,
          apiKey: this.apiKey,
          continuous: false,
          doublePage: true,
          imageAlignment: alignment,
          interpolationIndex: this.interpolationIndex,
          reportWindowStart: this.pageNumberAt(this.currentPageIndex),
          reportWindowEnd: this.preloadWindowEndPageNumber(),
          pageIsCurrent: page.pageNumber === this.pageNumberAt(this.currentPageIndex),
          resolvePagePath: this.tankChapters.length > 0 ?
            (pageNumber: number): Promise<string> => this.resolveTankPagePath(pageNumber) :
            undefined,
          onZoomChanged: (scale: number): void => {
            this.pageZoomScale = scale;
          },
          onLoadStateChanged: (pageNumber: number, state: ReaderPageLoadState): void => {
            this.handlePageLoadState(pageNumber, state);
          }
        })
      }
    }
    .layoutWeight(1)
    .height('100%')
    .backgroundColor(Color.Black)
  }

  /**
   * How many pages after the current one are ready.
   *
   * A ratio rather than one mark per page: pages finish out of order, so a row
   * of dots would suggest an order that does not exist. The download itself is
   * reported on the page in the middle, not here.
   */
  @Builder
  private preloadedAheadRow() {
    Row({ space: 8 }) {
      Text(this.preloadedAheadLabel())
        .fontSize(11.5)
        .fontColor('#CCFFFFFF')
        .hitTestBehavior(HitTestMode.None)

      Progress({
        value: this.preloadedAheadCount,
        total: Math.max(this.preloadedAheadTotal, 1),
        type: ProgressType.Linear
      })
        .width(68)
        .height(4)
        .color('#FF4C8DFF')
        .backgroundColor('#38FFFFFF')
    }
    .layoutWeight(1)
  }

  private readerModeBadge(): string {
    if (this.readerModeIndex === 2) {
      return localized('瀑布');
    }
    const mode: string = this.readerModeIndex === 3 ? localized('分镜') :
      (this.readerModeIndex === 1 ? localized('双页') : localized('单页'));
    const dir: string = this.readDirectionIndex === 1 ? '←' : '→';
    return `${mode} ${dir}`;
  }

  /**
   * Pages currently visible on screen, ordered left-to-right as displayed.
   * Single-page and waterfall modes return one page; double-page spreads return
   * both visible pages so the user can pick either one as the cover.
   */
  private visibleCoverCandidatePages(): Array<number> {
    if (this.pages.length === 0) {
      return [];
    }
    if (this.readerModeIndex === 1) {
      const spreadIndex: number = this.currentSpreadIndex();
      if (spreadIndex >= 0 && spreadIndex < this.spreadDataSource.totalCount()) {
        const spread: ReaderSpread = this.spreadDataSource.getData(spreadIndex);
        if (spread.laterPage !== undefined) {
          return this.readDirectionIndex === 1 ?
            [spread.laterPage.pageNumber, spread.earlierPage.pageNumber] :
            [spread.earlierPage.pageNumber, spread.laterPage.pageNumber];
        }
        return [spread.earlierPage.pageNumber];
      }
    }
    return [this.pageNumberAt(this.currentPageIndex)];
  }

  private async handleQuickSetCover(): Promise<void> {
    const candidates: Array<number> = this.visibleCoverCandidatePages();
    if (candidates.length === 0) {
      return;
    }
    if (candidates.length === 2) {
      // Two pages are visible side-by-side: ask which page becomes the cover.
      try {
        const result: CoverPageDialogResult = await
          (this.getUIContext().getPromptAction().showDialog({
            title: localized('选择设为封面的页面', 'Choose cover page'),
            message: localized('当前为双页模式，请选择要设为封面的页码。',
              'Choose which visible page to set as the archive cover.'),
            buttons: [
              {
                text: localized(`第 ${candidates[0]} 页`, `Page ${candidates[0]}`),
                color: '#FF4C8DFF'
              },
              {
                text: localized(`第 ${candidates[1]} 页`, `Page ${candidates[1]}`),
                color: '#FF4C8DFF'
              },
              {
                text: localized('取消'),
                color: '#8C8C8C'
              }
            ]
          }) as Promise<CoverPageDialogResult>);
        if (result.index === 0) {
          this.setPageAsCover(candidates[0]);
        } else if (result.index === 1) {
          this.setPageAsCover(candidates[1]);
        }
      } catch (error) {
        // Dismissing the dialog leaves the cover unchanged.
      }
      return;
    }
    this.setPageAsCover(candidates[0]);
  }

  private async setPageAsCover(oneBasedPageNumber: number): Promise<void> {
    if (this.isUpdatingCover || this.params.archive.id.length === 0 ||
      this.serverUrl.length === 0 || oneBasedPageNumber <= 0) {
      return;
    }
    this.isUpdatingCover = true;
    try {
      const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
      await client.updateArchiveThumbnail(this.params.archive.id, oneBasedPageNumber);
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      new ImageDiskCache(context, this.serverUrl).clearArchiveCover(this.params.archive.id);
      AppStorage.setOrCreate(
        'lanarkLastUpdatedCoverId',
        `${this.params.archive.id}:${Date.now()}`
      );
      this.readerSettingsVisible = false;
      this.showReaderToast(
        localized(`已将第 ${oneBasedPageNumber} 页设为封面`,
          `Page ${oneBasedPageNumber} set as cover`)
      );
    } catch (error) {
      this.showReaderToast(
        describeUserFacingError(error, localized('更新封面失败'))
      );
    } finally {
      this.isUpdatingCover = false;
    }
  }

  private showReaderToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message });
    } catch (error) {
      // Toast availability must not affect reading.
    }
  }

  private preloadedAheadLabel(): string {
    if (this.preloadedAheadTotal === 0) {
      return localized('未预载后续页');
    }
    return `${localized('已预载')} ${this.preloadedAheadCount}/${this.preloadedAheadTotal} ${localized('页', 'pages')}`;
  }

  /**
   * Fetches the page list, waiting out an on-demand extraction.
   *
   * LANraragi extracts an archive the first time it is read: that request comes
   * back empty with a Minion job, and the pages only appear once the job has
   * run. Treating the empty answer as a failure sent the reader to an error page
   * for an archive that was merely being prepared.
   */
  /**
   * Polls until the server has finished preparing the archive.
   *
   * Stops as soon as the reader is gone: the server keeps extracting either way,
   * but here the requests and the wait would outlive the screen that asked for
   * them — up to the retry limit, roughly two minutes.
   */
  private async loadSingleArchivePagesFromServer(
    client: LanraragiApiClient,
    archiveId: string
  ): Promise<ArchivePagesResult> {
    let attempts: number = 0;
    while (true) {
      if (this.disposed) {
        return new ArchivePagesResult([]);
      }
      const result: ArchivePagesResult =
        await client.fetchArchivePagesResult(archiveId);
      // Checked again after the request: the reader may have been closed while
      // it was in flight.
      if (this.disposed) {
        return new ArchivePagesResult([]);
      }
      if (result.pages.length > 0 || !result.isPreparing) {
        return result;
      }
      attempts += 1;
      if (attempts > READER_EXTRACT_RETRY_LIMIT) {
        throw new Error(localized('服务器仍在解压该档案，请稍后重试'));
      }
      // The job is already running on the server; this is only the wait for it.
      await this.waitForExtraction();
    }
  }

  private async loadPagesFromServer(client: LanraragiApiClient): Promise<ArchivePagesResult> {
    return this.loadSingleArchivePagesFromServer(client, this.params.archive.id);
  }

  /**
   * Fast-path for large tankoubons: fetches chapter page ranges in 1 request
   * (`/api/tankoubons/:id/full`), then loads ONLY the initial chapter's `/files`
   * so the reader opens immediately. Remaining chapters hydrate on demand.
   */
  private async loadTankoubonLazily(
    client: LanraragiApiClient
  ): Promise<ArchivePagesResult | undefined> {
    let chapters: Array<TankChapter> = [];
    try {
      chapters = await client.fetchTankoubonChapters(this.params.archive.id);
    } catch (error) {
      return undefined;
    }
    if (this.disposed || chapters.length === 0) {
      return undefined;
    }
    let totalPages: number = 0;
    for (let i: number = 0; i < chapters.length; i += 1) {
      const chapter: TankChapter = chapters[i];
      if (chapter.pageCount <= 0 || isTankoubonId(chapter.archiveId)) {
        return undefined;
      }
      totalPages += chapter.pageCount;
    }
    if (totalPages <= 0) {
      return undefined;
    }
    const skeletonPages: Array<ReaderPage> = new Array<ReaderPage>(totalPages);
    for (let i: number = 0; i < totalPages; i += 1) {
      skeletonPages[i] = new ReaderPage('', i + 1);
    }
    const startIndex: number = this.initialPageIndex(totalPages);
    const startPageNum: number = startIndex + 1;
    let initialChapterIdx: number = 0;
    for (let i: number = 0; i < chapters.length; i += 1) {
      if (startPageNum >= chapters[i].startPage && startPageNum <= chapters[i].endPage) {
        initialChapterIdx = i;
        break;
      }
    }
    const initialChapter: TankChapter = chapters[initialChapterIdx];
    const firstResult: ArchivePagesResult =
      await this.loadSingleArchivePagesFromServer(client, initialChapter.archiveId);
    if (this.disposed) {
      return new ArchivePagesResult([]);
    }
    if (firstResult.pages.length === 0) {
      return undefined;
    }
    const fillCount: number = Math.min(firstResult.pages.length, initialChapter.pageCount);
    for (let i: number = 0; i < fillCount; i += 1) {
      const globalIdx: number = initialChapter.startPage - 1 + i;
      if (globalIdx >= 0 && globalIdx < skeletonPages.length) {
        skeletonPages[globalIdx] = new ReaderPage(firstResult.pages[i].path, globalIdx + 1);
      }
    }
    this.loadedTankChapterIds.add(initialChapter.archiveId);
    AppLog.info('reader',
      `lazy tank open: ${chapters.length} chapters (${totalPages} pages), ` +
      `hydrated chapter #${initialChapterIdx + 1} (${initialChapter.archiveId}) first`);
    return new ArchivePagesResult(skeletonPages, 0, chapters);
  }

  private chapterForPageNumber(oneBasedPage: number): TankChapter | undefined {
    for (let i: number = 0; i < this.tankChapters.length; i += 1) {
      const chapter: TankChapter = this.tankChapters[i];
      if (oneBasedPage >= chapter.startPage && oneBasedPage <= chapter.endPage) {
        return chapter;
      }
    }
    return undefined;
  }

  private async ensureTankChapterLoaded(chapter: TankChapter): Promise<Array<ReaderPage>> {
    if (this.disposed || this.serverUrl.length === 0) {
      return [];
    }
    if (this.loadedTankChapterIds.has(chapter.archiveId)) {
      return [];
    }
    const inflight: Promise<Array<ReaderPage>> | undefined =
      this.tankChapterLoadingTasks.get(chapter.archiveId);
    if (inflight !== undefined) {
      return inflight;
    }
    const task: Promise<Array<ReaderPage>> = (async (): Promise<Array<ReaderPage>> => {
      try {
        const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
        const result: ArchivePagesResult =
          await this.loadSingleArchivePagesFromServer(client, chapter.archiveId);
        if (this.disposed) {
          return [];
        }
        const fillCount: number = Math.min(result.pages.length, chapter.pageCount);
        for (let i: number = 0; i < fillCount; i += 1) {
          const globalIdx: number = chapter.startPage - 1 + i;
          if (globalIdx >= 0 && globalIdx < this.pages.length) {
            this.pages[globalIdx] = new ReaderPage(result.pages[i].path, globalIdx + 1);
          }
        }
        if (fillCount > 0) {
          this.loadedTankChapterIds.add(chapter.archiveId);
        }
        return result.pages;
      } finally {
        this.tankChapterLoadingTasks.delete(chapter.archiveId);
      }
    })();
    this.tankChapterLoadingTasks.set(chapter.archiveId, task);
    return task;
  }

  private async resolveTankPagePath(pageNumber: number): Promise<string> {
    const idx: number = pageNumber - 1;
    if (idx >= 0 && idx < this.pages.length && this.pages[idx].path.length > 0) {
      return this.pages[idx].path;
    }
    const chapter: TankChapter | undefined = this.chapterForPageNumber(pageNumber);
    if (chapter === undefined) {
      return '';
    }
    await this.ensureTankChapterLoaded(chapter);
    if (idx >= 0 && idx < this.pages.length) {
      return this.pages[idx].path;
    }
    return '';
  }

  private prefetchAdjacentTankChapters(pageIndex: number): void {
    if (this.disposed || this.params.offline || this.tankChapters.length <= 1) {
      return;
    }
    const oneBasedPage: number = pageIndex + 1;
    let currentIdx: number = -1;
    for (let i: number = 0; i < this.tankChapters.length; i += 1) {
      if (oneBasedPage >= this.tankChapters[i].startPage &&
        oneBasedPage <= this.tankChapters[i].endPage) {
        currentIdx = i;
        break;
      }
    }
    if (currentIdx < 0) {
      return;
    }
    const current: TankChapter = this.tankChapters[currentIdx];
    if (!this.loadedTankChapterIds.has(current.archiveId)) {
      this.ensureTankChapterLoaded(current).catch(() => {});
    }
    if (currentIdx + 1 < this.tankChapters.length &&
      (current.endPage - oneBasedPage <= 8 || oneBasedPage === current.startPage)) {
      const nextChapter: TankChapter = this.tankChapters[currentIdx + 1];
      if (!this.loadedTankChapterIds.has(nextChapter.archiveId)) {
        this.ensureTankChapterLoaded(nextChapter).catch(() => {});
      }
    }
    if (currentIdx - 1 >= 0 && oneBasedPage - current.startPage <= 5) {
      const prevChapter: TankChapter = this.tankChapters[currentIdx - 1];
      if (!this.loadedTankChapterIds.has(prevChapter.archiveId)) {
        this.ensureTankChapterLoaded(prevChapter).catch(() => {});
      }
    }
  }

  /**
   * Waits between extraction polls.
   *
   * The timer is tracked so it can be cleared when the reader closes, rather
   * than leaving a pending callback holding the wait open.
   */
  private waitForExtraction(): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      if (this.disposed) {
        resolve();
        return;
      }
      this.extractionTimer = setTimeout(() => {
        this.extractionTimer = -1;
        resolve();
      }, READER_EXTRACT_RETRY_DELAY_MS);
    });
  }

  private async loadPages(): Promise<void> {
    if (this.isLoading || this.disposed || this.params.archive.id.length === 0) {
      return;
    }
    this.isLoading = true;
    this.errorMessage = '';
    this.tankChapterLoadingTasks.clear();
    this.loadedTankChapterIds.clear();
    try {
      try {
        const settings: ReaderSettings =
          await this.readerSettingsRepository().load();
        // The reader may have been closed while the settings were loading.
        if (this.disposed) {
          return;
        }
        this.readDirectionIndex = settings.directionIndex;
        this.readerModeIndex = settings.modeIndex;
        this.doublePageOffset = settings.doublePageOffset;
        this.controlsVisible = false;
        this.preloadPageCount = settings.preloadPageCount;
        this.interpolationIndex = settings.interpolationIndex;
        this.panelExpandPercent = settings.panelExpandPercent;
      } catch (settingsError) {
        // Reader defaults remain available if local preferences cannot be read.
      }
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      let config: ServerConfig = new ServerConfig();
      try {
        config = await this.repository().load();
      } catch (configError) {
        if (!this.params.offline) {
          throw configError instanceof Error ? configError :
            new Error(localized('请先在设置中配置服务器'));
        }
      }
      if (this.disposed) {
        return;
      }
      this.serverUrl = this.params.offlineServerUrl.length > 0 ?
        this.params.offlineServerUrl : config.serverUrl;
      this.apiKey = config.apiKey;
      const offlineCache: OfflineArchiveCache =
        new OfflineArchiveCache(context, this.serverUrl);
      const offlineRecord: OfflineArchiveRecord | undefined =
        offlineCache.readRecord(this.params.archive.id);
      let loadedPages: Array<ReaderPage> = offlineRecord?.pages ?? [];
      let loadedChapters: Array<TankChapter> = [];
      if (loadedPages.length === 0) {
        if (config.serverUrl.length === 0) {
          throw new Error(localized('请先在设置中配置服务器'));
        }
        const client: LanraragiApiClient =
          new LanraragiApiClient(config.serverUrl, config.apiKey);
        let pageResult: ArchivePagesResult | undefined = undefined;
        if (isTankoubonId(this.params.archive.id)) {
          pageResult = await this.loadTankoubonLazily(client);
        }
        if (pageResult === undefined) {
          pageResult = await this.loadPagesFromServer(client);
        }
        loadedPages = pageResult.pages;
        loadedChapters = pageResult.chapters;
      }
      if (this.disposed) {
        // The polling loop returns an empty list when the reader is gone, so
        // this is also what stops a closed reader from reporting an error.
        return;
      }
      if (loadedPages.length === 0) {
        throw new Error(localized('服务器返回的页面列表为空'));
      }
      this.pages = loadedPages;
      this.tankChapters = loadedChapters;
      this.pageDataSource.replace(loadedPages);
      this.rebuildSpreads();
      if (this.params.offline) {
        this.offlineProgress = await new OfflineProgressRepository(context)
          .load(this.params.archive.id);
      }
      if (this.disposed) {
        return;
      }
      const initialIndex: number = this.initialPageIndex(loadedPages.length);
      this.currentPageIndex = this.readerModeIndex === 1 ?
        this.spreadEndIndexForPage(initialIndex) : initialIndex;
      this.pageLoadStates.clear();
      this.refreshPreloadedAheadCount();
      this.prefetchAdjacentTankChapters(this.currentPageIndex);
      this.tocEntries = this.params.archive.toc.slice();
      this.loadReaderOnlineExtras();
      AppLog.info('reader',
        `opened ${this.params.archive.id} mode=${this.readerModeIndex} ` +
        `pages=${loadedPages.length} start=${this.currentPageIndex + 1} ` +
        `preload=${this.preloadPageCount} offline=${this.params.offline}`);
    } catch (error) {
      if (!this.disposed) {
        this.errorMessage = this.describeError(error);
        this.pages = [];
        this.pageDataSource.replace([]);
        this.spreadDataSource.replace([]);
      }
    } finally {
      if (!this.disposed) {
        this.isLoading = false;
      }
    }
  }

  private initialPageIndex(pageCount: number): number {
    if (this.params.startPageNumber > 0) {
      return Math.min(Math.max(this.params.startPageNumber - 1, 0), pageCount - 1);
    }
    if (this.params.offline) {
      if (this.params.fromStart || this.offlineProgress <= 0) {
        return 0;
      }
      return Math.min(Math.max(this.offlineProgress - 1, 0), pageCount - 1);
    }
    if (this.params.fromStart || this.params.archive.progress <= 0) {
      return 0;
    }
    // Convert LANraragi's one-based progress to ArkUI's zero-based Swiper index.
    return Math.min(Math.max(this.params.archive.progress - 1, 0), pageCount - 1);
  }

  private onVisiblePageChanged(index: number): void {
    if (index < 0 || index >= this.pages.length) {
      return;
    }
    if (index === this.currentPageIndex) {
      return;
    }
    this.currentPageIndex = index;
    this.refreshPreloadedAheadCount();
    this.prefetchAdjacentTankChapters(index);
    this.syncProgress(this.pages[index]);
  }

  private onVisibleSpreadChanged(index: number): void {
    if (index < 0 || index >= this.spreadDataSource.totalCount()) {
      return;
    }
    const spread: ReaderSpread = this.spreadDataSource.getData(index);
    if (spread.endIndex === this.currentPageIndex) {
      return;
    }
    this.currentPageIndex = spread.endIndex;
    this.refreshPreloadedAheadCount();
    this.prefetchAdjacentTankChapters(spread.endIndex);
    this.syncProgress(this.pages[spread.endIndex]);
  }

  /** The one-based page number of a zero-based registry index, or 0 if invalid. */
  private pageNumberAt(index: number): number {
    if (index < 0 || index >= this.pages.length) {
      return 0;
    }
    return this.pages[index].pageNumber;
  }

  /**
   * Last page the reader preloads past the current one.
   *
   * `Swiper.cachedCount(n)` keeps `n` pages alive beyond the current one in
   * single-page mode, and `n` spreads — two pages each — in two-page mode, so
   * that is exactly how many can ever be reported ready: the window has to match
   * it or the count can never fill up. With preloading off the window is empty,
   * which is also all the cache holds.
   */
  private upcomingGuidedPages(fromPageNumber: number): Array<ReaderPage> {
    const count: number = Math.max(this.preloadPageCount, 0);
    if (count === 0 || this.pages.length === 0) {
      return [];
    }
    let startIdx: number = this.currentPageIndex + 1;
    if (this.currentPageIndex < 0 || this.currentPageIndex >= this.pages.length ||
      this.pages[this.currentPageIndex].pageNumber !== fromPageNumber) {
      startIdx = -1;
      for (let i: number = 0; i < this.pages.length; i += 1) {
        if (this.pages[i].pageNumber === fromPageNumber) {
          startIdx = i + 1;
          break;
        }
      }
      if (startIdx < 0) {
        return [];
      }
    }
    const upcoming: Array<ReaderPage> = [];
    const endIdx: number = Math.min(startIdx + count, this.pages.length);
    for (let i: number = startIdx; i < endIdx; i += 1) {
      upcoming.push(this.pages[i]);
    }
    return upcoming;
  }

  private preloadWindowEndPageNumber(): number {
    const start: number = this.pageNumberAt(this.currentPageIndex);
    if (start === 0) {
      return 0;
    }
    const pagesPerTurn: number = this.readerModeIndex === 1 ? 2 : 1;
    return start + Math.max(this.preloadPageCount, 0) * pagesPerTurn;
  }

  private handlePageLoadState(pageNumber: number, state: ReaderPageLoadState): void {
    this.pageLoadStates.set(pageNumber, state);
    this.refreshPreloadedAheadCount();
  }

  /**
   * Counts how many of the next pages are ready to display.
   *
   * Only the pages preloading is configured to fetch are counted, from the one
   * right after the current page up to that window, so the number answers
   * "how many pages can I turn to without waiting".
   */
  private refreshPreloadedAheadCount(): void {
    let total: number = 0;
    let loaded: number = 0;
    const startIndex: number = this.currentPageIndex + 1;
    const endPageNumber: number = this.preloadWindowEndPageNumber();
    for (let index: number = startIndex; index < this.pages.length; index += 1) {
      const pageNumber: number = this.pages[index].pageNumber;
      if (pageNumber > endPageNumber) {
        break;
      }
      total += 1;
      if (this.pageLoadStates.get(pageNumber) === ReaderPageLoadState.Loaded) {
        loaded += 1;
      }
    }
    this.preloadedAheadTotal = total;
    this.preloadedAheadCount = loaded;
  }

  private goToPage(targetIndex: number, animated: boolean = false): void {
    if (targetIndex < 0 || targetIndex >= this.pages.length) {
      return;
    }
    if (animated) {
      // Let the Swiper own the transition. Publishing the index here would make
      // the bound Swiper index jump to the target and cancel the slide, so the
      // settled index is published from onChange instead.
      this.moveReaderToIndex(targetIndex, true);
      return;
    }
    this.currentPageIndex = targetIndex;
    this.refreshPreloadedAheadCount();
    this.prefetchAdjacentTankChapters(targetIndex);
    this.moveReaderToIndex(targetIndex, false);
    this.syncProgress(this.pages[targetIndex]);
  }

  private handleHorizontalTap(localX: number, localY: number): void {
    if (this.isInsideControlsBar(localY)) {
      // The controls own this band; turning a page here would fight the slider.
      return;
    }
    const leftBoundary: number = this.readerViewportWidth * 0.3;
    const rightBoundary: number = this.readerViewportWidth * 0.7;
    if (localX < leftBoundary) {
      this.goToReadingStep(this.readDirectionIndex === 1 ? 1 : -1);
      return;
    }
    if (localX > rightBoundary) {
      this.goToReadingStep(this.readDirectionIndex === 1 ? -1 : 1);
      return;
    }
    this.toggleControlsFromCenter(localX);
  }

  private handleReaderSwipeStart(event: GestureEvent): void {
    this.horizontalSwipeOffset = 0;
    this.horizontalSwipeSuppressed = this.isReaderSwipeSuppressed(event);
  }

  private handleReaderSwipeUpdate(event: GestureEvent): void {
    if (event.fingerList.length > 1) {
      // A second finger means the reader is pinching to zoom, not turning a page.
      this.horizontalSwipeSuppressed = true;
    }
    this.horizontalSwipeOffset = event.offsetX;
  }

  private handleReaderSwipeEnd(): void {
    const offsetX: number = this.horizontalSwipeOffset;
    const suppressed: boolean = this.horizontalSwipeSuppressed;
    this.resetReaderSwipe();
    if (!suppressed) {
      this.turnPageBySwipe(offsetX);
    }
  }

  private handleReaderSwipeCancel(): void {
    this.resetReaderSwipe();
  }

  private resetReaderSwipe(): void {
    this.horizontalSwipeOffset = 0;
    this.horizontalSwipeSuppressed = false;
  }

  private isReaderSwipeSuppressed(event: GestureEvent): boolean {
    if (event.fingerList.length > 1) {
      return true;
    }
    if (event.fingerList.length === 0) {
      return false;
    }
    return this.isInsideControlsBar(event.fingerList[0].localY);
  }

  /**
   * True when a touch is on the controls bar rather than on the page.
   *
   * The overlay lets touches through to the page below it (`HitTestMode.
   * Transparent`), so the page-turn gesture has to exclude this band itself:
   * otherwise a tap on the page number or the left end of the slider also turns
   * a page. The swipe path has always done this; the tap path did not.
   */
  private isInsideControlsBar(localY: number): boolean {
    if (!this.controlsVisible || this.readerViewportHeight <= 0) {
      return false;
    }
    return localY >= this.readerViewportHeight - READER_CONTROLS_BAR_HEIGHT;
  }

  private turnPageBySwipe(offsetX: number): void {
    // While a page is zoomed in, a horizontal drag pans the image instead.
    if (this.pageZoomScale > READER_ZOOM_ACTIVE_SCALE) {
      return;
    }
    const threshold: number = Math.max(
      this.readerViewportWidth * READER_SWIPE_TURN_VIEWPORT_RATIO,
      READER_SWIPE_TURN_MIN_DISTANCE
    );
    if (Math.abs(offsetX) < threshold) {
      return;
    }
    // Dragging the page to the left advances a left-to-right document, while a
    // right-to-left document advances when the page is dragged to the right.
    const swipedForward: boolean = this.readDirectionIndex === 1 ?
      offsetX > 0 : offsetX < 0;
    this.goToReadingStep(swipedForward ? 1 : -1, true);
  }

  private toggleControlsFromCenter(localX: number): void {
    const centerBoundary: number = this.readerViewportWidth * 0.35;
    const rightBoundary: number = this.readerViewportWidth * 0.65;
    if (localX >= centerBoundary && localX <= rightBoundary) {
      this.controlsVisible = !this.controlsVisible;
    }
  }

  private moveReaderToIndex(targetIndex: number, animated: boolean = false): void {
    if (this.readerModeIndex === 3) {
      return;
    }
    if (this.readerModeIndex === 2) {
      this.verticalScroller.scrollToIndex(targetIndex, animated, ScrollAlign.START);
    } else if (this.readerModeIndex === 1) {
      this.swiperController.changeIndex(this.spreadIndexForPage(targetIndex), animated);
    } else {
      this.swiperController.changeIndex(targetIndex, animated);
    }
  }

  private goToReadingStep(delta: number, animated: boolean = false): void {
    if (this.readerModeIndex !== 1) {
      this.goToPage(this.currentPageIndex + delta, animated);
      return;
    }
    const targetSpreadIndex: number = this.currentSpreadIndex() + delta;
    if (targetSpreadIndex < 0 ||
      targetSpreadIndex >= this.spreadDataSource.totalCount()) {
      return;
    }
    const target: ReaderSpread = this.spreadDataSource.getData(targetSpreadIndex);
    if (animated) {
      // As in goToPage: onChange publishes the settled spread index.
      this.swiperController.changeIndex(targetSpreadIndex, true);
      return;
    }
    this.currentPageIndex = target.endIndex;
    this.swiperController.changeIndex(targetSpreadIndex, false);
    this.syncProgress(this.pages[target.endIndex]);
  }

  private rebuildSpreads(): void {
    const spreads: Array<ReaderSpread> = [];
    if (this.pages.length === 0) {
      this.spreadDataSource.replace(spreads);
      return;
    }
    let startIndex: number = 0;
    if (this.doublePageOffset === 1) {
      spreads.push(new ReaderSpread(this.pages[0], undefined, 0, 0));
      startIndex = 1;
    }
    for (let index: number = startIndex; index < this.pages.length; index += 2) {
      const laterIndex: number = index + 1;
      const laterPage: ReaderPage | undefined = laterIndex < this.pages.length ?
        this.pages[laterIndex] : undefined;
      spreads.push(new ReaderSpread(
        this.pages[index],
        laterPage,
        index,
        laterPage === undefined ? index : laterIndex
      ));
    }
    this.spreadDataSource.replace(spreads);
  }

  private spreadIndexForPage(pageIndex: number): number {
    if (this.doublePageOffset === 1) {
      return pageIndex <= 0 ? 0 : 1 + Math.floor((pageIndex - 1) / 2);
    }
    return Math.floor(Math.max(pageIndex, 0) / 2);
  }

  private currentSpreadIndex(): number {
    if (this.spreadDataSource.totalCount() === 0) {
      return 0;
    }
    return Math.min(
      this.spreadIndexForPage(this.currentPageIndex),
      this.spreadDataSource.totalCount() - 1
    );
  }

  private spreadEndIndexForPage(pageIndex: number): number {
    if (this.spreadDataSource.totalCount() === 0) {
      return Math.min(Math.max(pageIndex, 0), Math.max(this.pages.length - 1, 0));
    }
    return this.spreadDataSource.getData(this.spreadIndexForPage(pageIndex)).endIndex;
  }

  private applyCurrentReaderMode(modeIndex: number): void {
    const normalizedMode: number = Math.min(Math.max(modeIndex, 0), 3);
    if (normalizedMode === this.readerModeIndex) {
      return;
    }
    const currentPage: number = this.currentPageIndex;
    this.readerModeIndex = normalizedMode;
    this.pageZoomScale = 1;
    this.waterfallScale = 1;
    this.guidedStartFromLastPanel = false;
    if (normalizedMode === 1) {
      this.rebuildSpreads();
      this.currentPageIndex = this.spreadEndIndexForPage(currentPage);
    } else {
      this.currentPageIndex = Math.min(
        Math.max(currentPage, 0),
        Math.max(this.pages.length - 1, 0)
      );
    }
    this.refreshPreloadedAheadCount();
  }

  private applyCurrentReaderDirection(directionIndex: number): void {
    this.readDirectionIndex = directionIndex === 1 ? 1 : 0;
  }

  private toggleDoublePageOffset(): void {
    if (this.readerModeIndex !== 1 || this.pages.length === 0) {
      return;
    }
    const anchorPageIndex: number = this.currentPageIndex;
    this.doublePageOffset = this.doublePageOffset === 0 ? 1 : 0;
    this.rebuildSpreads();
    this.currentPageIndex = this.spreadEndIndexForPage(anchorPageIndex);
    this.pageZoomScale = 1;
    this.refreshPreloadedAheadCount();
    this.swiperController.changeIndex(this.currentSpreadIndex(), false);
    this.saveCurrentReaderSettings();
  }

  private async saveCurrentReaderSettings(): Promise<void> {
    try {
      await this.readerSettingsRepository().save(new ReaderSettings(
        this.readDirectionIndex,
        this.readerModeIndex,
        this.doublePageOffset,
        this.preloadPageCount,
        this.interpolationIndex,
        this.panelExpandPercent
      ));
    } catch (error) {
      // A temporary preference failure must not interrupt reading.
    }
  }

  private panelExpandOptionIndex(): number {
    const values: Array<number> = [0, 5, 10, 15, 20, 30];
    const idx: number = values.indexOf(this.panelExpandPercent);
    return idx >= 0 ? idx : 0;
  }

  private readerProgressLabel(): string {
    if (this.pages.length === 0) {
      return '';
    }
    if (this.readerModeIndex !== 1 || this.spreadDataSource.totalCount() === 0) {
      return `${this.currentPageIndex + 1}/${this.pages.length}`;
    }
    const spread: ReaderSpread = this.spreadDataSource.getData(this.currentSpreadIndex());
    if (spread.startIndex === spread.endIndex) {
      return `${spread.startIndex + 1}/${this.pages.length}`;
    }
    return `${spread.startIndex + 1}-${spread.endIndex + 1}/${this.pages.length}`;
  }

  private clampScale(value: number, minimum: number, maximum: number): number {
    return Math.min(Math.max(value, minimum), maximum);
  }

  private remoteProgressTimer: number = -1;
  private pendingRemoteProgressPage: number = 0;

  private async syncProgress(page: ReaderPage, immediate: boolean = false): Promise<void> {
    if (this.params.archive.id.length > 0) {
      AppStorage.setOrCreate(
        'lanarkLastUpdatedProgress',
        `${this.params.archive.id}|${page.pageNumber}|${this.pages.length}|${Date.now()}`
      );
    }
    if (this.params.offline) {
      this.offlineProgress = page.pageNumber;
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      await new OfflineProgressRepository(context).save(
        this.params.archive.id,
        page.pageNumber
      );
      return;
    }
    this.onProgressChanged(this.params.archive.id, page.pageNumber);
    if (this.serverUrl.length === 0 || this.params.archive.id.length === 0) {
      return;
    }
    this.pendingRemoteProgressPage = page.pageNumber;
    if (immediate) {
      this.flushRemoteProgressSync();
      return;
    }
    if (this.remoteProgressTimer >= 0) {
      clearTimeout(this.remoteProgressTimer);
    }
    this.remoteProgressTimer = setTimeout(() => {
      this.remoteProgressTimer = -1;
      this.flushRemoteProgressSync();
    }, 600);
  }

  private flushRemoteProgressSync(): void {
    if (this.remoteProgressTimer >= 0) {
      clearTimeout(this.remoteProgressTimer);
      this.remoteProgressTimer = -1;
    }
    const pageNumber: number = this.pendingRemoteProgressPage;
    if (pageNumber <= 0 || this.params.offline ||
      this.serverUrl.length === 0 || this.params.archive.id.length === 0) {
      return;
    }
    this.pendingRemoteProgressPage = 0;
    const serverUrl: string = this.serverUrl;
    const apiKey: string = this.apiKey;
    const archiveId: string = this.params.archive.id;
    const client: LanraragiApiClient = new LanraragiApiClient(serverUrl, apiKey);
    client.updateArchiveProgress(archiveId, pageNumber).catch(() => {
      // Reading must remain uninterrupted when optional progress synchronization fails.
    });
  }

  private exitReader(): void {
    if (this.pages.length > 0 && this.currentPageIndex >= 0 &&
      this.currentPageIndex < this.pages.length) {
      // Update the local library before popping the destination. The callback
      // is synchronous, so the library card is refreshed immediately.
      this.syncProgress(this.pages[this.currentPageIndex], true);
    }
    this.restoreReaderWindow();
    this.pathStack.pop();
  }

  private enterReaderFullscreen(): void {
    if (this.readerFullscreenEnabled) {
      return;
    }
    this.readerFullscreenEnabled = true;
    AppStorage.setOrCreate('lanarkReaderFullscreen', true);
    this.onReaderFullscreenChanged(true);
    this.updateReaderWindow(true);
  }

  private restoreReaderWindow(): void {
    if (!this.readerFullscreenEnabled) {
      return;
    }
    this.readerFullscreenEnabled = false;
    this.updateReaderWindow(false);
  }

  private updateReaderWindow(fullscreen: boolean): void {
    const requestId: number = ++this.readerWindowRequestId;
    this.applyReaderWindow(fullscreen, requestId);
  }

  private async applyReaderWindow(fullscreen: boolean, requestId: number): Promise<void> {
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      const mainWindow: window.Window = await window.getLastWindow(context);
      if (requestId !== this.readerWindowRequestId) {
        return;
      }
        await mainWindow.setWindowLayoutFullScreen(fullscreen);
      if (requestId !== this.readerWindowRequestId) {
        return;
      }
        // Keep the window immersive and explicitly control each system bar. This avoids
        // the platform re-enabling the navigation indicator after leaving the reader.
        await mainWindow.setSpecificSystemBarEnabled('status', !fullscreen, false);
        await mainWindow.setSpecificSystemBarEnabled('navigation', false, false);
        await mainWindow.setSpecificSystemBarEnabled('navigationIndicator', false, false);
        setTimeout(() => {
          mainWindow.setSpecificSystemBarEnabled('navigationIndicator', false, false)
            .catch(() => {});
        }, 400);
      } catch (error) {
      // Full-screen chrome is optional and must not interrupt reading.
    } finally {
      if (!fullscreen && requestId === this.readerWindowRequestId) {
        AppStorage.setOrCreate('lanarkReaderFullscreen', false);
        this.onReaderFullscreenChanged(false);
      }
    }
  }

  private onGlobalCategoriesChanged(): void {
    if (!this.disposed && !this.params.offline && this.serverUrl.length > 0) {
      this.refreshReaderBookmarkState();
    }
  }

  private async loadReaderOnlineExtras(): Promise<void> {
    if (this.disposed || this.params.offline || this.serverUrl.length === 0 ||
      this.params.archive.id.length === 0) {
      return;
    }
    try {
      const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
      try {
        const meta: ArchiveItem = await client.fetchArchiveMetadata(this.params.archive.id);
        if (!this.disposed) {
          this.tocEntries = meta.toc;
        }
      } catch (metaError) {
        // Keep archive snapshot ToC when metadata fetch is unavailable.
      }
      await this.refreshReaderBookmarkState();
    } catch (error) {
      // Optional online metadata must never interrupt reading.
    }
  }

  private async refreshReaderBookmarkState(): Promise<void> {
    if (this.disposed || this.params.offline || this.serverUrl.length === 0 ||
      this.params.archive.id.length === 0) {
      return;
    }
    try {
      const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
      const memberCats: Array<CategoryItem> =
        await client.fetchArchiveCategories(this.params.archive.id);
      if (this.disposed) {
        return;
      }
      this.memberCategoryIds = memberCats.map((cat: CategoryItem) => cat.id);
    } catch (error) {
      // Keep previous membership state if network check fails.
    }
  }

  private currentTankChapterIndex(): number {
    const page: number = this.pageNumberAt(this.currentPageIndex);
    for (let index: number = 0; index < this.tankChapters.length; index += 1) {
      const chapter: TankChapter = this.tankChapters[index];
      if (page >= chapter.startPage && page <= chapter.endPage) {
        return index;
      }
    }
    return 0;
  }

  private isCurrentTankChapter(chapter: TankChapter): boolean {
    const page: number = this.pageNumberAt(this.currentPageIndex);
    return page >= chapter.startPage && page <= chapter.endPage;
  }

  private jumpToOneBasedPage(oneBasedPage: number): void {
    if (this.pages.length === 0) {
      return;
    }
    const clampedIndex: number =
      Math.min(Math.max(Math.floor(oneBasedPage) - 1, 0), this.pages.length - 1);
    const targetIndex: number = this.readerModeIndex === 1 ?
      this.spreadEndIndexForPage(clampedIndex) : clampedIndex;
    this.goToPage(targetIndex, false);
  }

  private currentArchiveSnapshot(): ArchiveItem {
    let latestProgress: number = this.params.offline ?
      Math.max(this.offlineProgress, this.params.archive.progress) :
      this.params.archive.progress;
    if (this.pages.length > 0 && this.currentPageIndex >= 0 &&
      this.currentPageIndex < this.pages.length) {
      latestProgress = this.pages[this.currentPageIndex].pageNumber;
    }
    const payload: ArchiveIndexPayload = this.params.archive.toPayload();
    payload.progress = latestProgress;
    if (this.pages.length > 0) {
      payload.pagecount = this.pages.length;
    }
    if (this.tocEntries.length > 0) {
      payload.toc = this.tocEntries.map((entry: ArchiveTocEntry) => entry.toPayload());
    }
    return new ArchiveItem(payload);
  }

  private openArchiveInfo(): void {
    if (this.pages.length > 0 && this.currentPageIndex >= 0 &&
      this.currentPageIndex < this.pages.length) {
      this.syncProgress(this.pages[this.currentPageIndex]);
    }
    this.pathStack.pushPath({
      name: 'ArchiveInfo',
      param: new ArchiveInfoRouteParams(
        this.currentArchiveSnapshot(),
        this.params.offline,
        this.params.offlineServerUrl,
        (startPage: number): void => {
          // Pop first so the Swiper behind the info page becomes active before jumping.
          this.pathStack.pop();
          setTimeout(() => {
            this.jumpToOneBasedPage(startPage);
          }, 50);
        }
      )
    });
  }

  private repository(): ServerConfigRepository {
    const context: common.UIAbilityContext =
      this.getUIContext().getHostContext() as common.UIAbilityContext;
    return new ServerConfigRepository(context);
  }

  private readerSettingsRepository(): ReaderSettingsRepository {
    const context: common.UIAbilityContext =
      this.getUIContext().getHostContext() as common.UIAbilityContext;
    return new ReaderSettingsRepository(context);
  }

  private imageCache(): ImageDiskCache {
    const context: common.UIAbilityContext =
      this.getUIContext().getHostContext() as common.UIAbilityContext;
    return new ImageDiskCache(context, this.serverUrl);
  }

  private describeError(error: Object): string {
    return describeUserFacingError(error, localized('档案加载失败'));
  }
}
