import { common } from '@kit.AbilityKit';
import { image } from '@kit.ImageKit';
import { ImageDiskCache } from '../../data/cache/ImageDiskCache';
import { OfflineArchiveCache } from '../../data/cache/OfflineArchiveCache';
import { DecodedImageResult, ImageDownsampler } from '../../data/image/ImageDownsampler';
import {
  MangaPanelCache,
  PanelDetectionResult,
  PanelRect,
  sortPanelsMAGI
} from '../../data/image/MangaPanelDetector';
import { AppLog } from '../../data/log/AppLog';
import { LanraragiApiClient } from '../../data/network/LanraragiApiClient';
import { ReaderPage } from '../../domain/model/LanraragiModels';
import { describeUserFacingError, localized } from '../../common/Localization';

const GUIDED_CAMERA_DURATION_MS: number = 260;
const GUIDED_SWIPE_MIN_DISTANCE: number = 36;
const GUIDED_CONTROLS_BAR_HEIGHT: number = 158;

@Component
export struct GuidedPanelView {
  @Prop @Watch('onPageChanged') pageNumber: number = 1;
  @Prop pagePath: string = '';
  archiveId: string = '';
  serverUrl: string = '';
  apiKey: string = '';
  @Prop @Watch('onDirectionChanged') readDirectionIndex: number = 1;
  @Prop interpolationIndex: number = 3;
  @Prop @Watch('onPanelExpandChanged') panelExpandPercent: number = 0;
  @Prop startFromLastPanel: boolean = false;
  @Prop controlsVisible: boolean = false;
  resolvePagePath: ((pageNumber: number) => Promise<string>) | undefined = undefined;
  resolveUpcomingPages: ((fromPageNumber: number) => Array<ReaderPage>) | undefined = undefined;
  onRequestPageTurn: (delta: number, landOnLastPanel: boolean) => void =
    (delta: number, landOnLastPanel: boolean): void => {};
  onToggleControls: () => void = (): void => {};
  onToggleDirection: () => void = (): void => {};
  onPageStateChanged: (pageNumber: number, stateCode: number) => void =
    (pageNumber: number, stateCode: number): void => {};

  @State private pixelMap: image.PixelMap | undefined = undefined;
  @State private isLoading: boolean = false;
  @State private isDetecting: boolean = false;
  @State private errorMessage: string = '';
  @State private imageAspectRatio: number = 0.707;
  @State private viewportWidth: number = 1;
  @State private viewportHeight: number = 1;

  @State private panels: Array<PanelRect> = [];
  @State private activePanelIndex: number = 0;
  @State private showFullPagePreview: boolean = false;
  @State private usedAI: boolean = false;

  @State private cameraScale: number = 1;
  @State private cameraTx: number = 0;
  @State private cameraTy: number = 0;

  private destroyed: boolean = false;
  private loadGeneration: number = 0;
  private prefetchTimer: number = -1;
  private pendingReleasePixelMaps: Array<image.PixelMap> = [];
  private panOffsetX: number = 0;
  private panSuppressed: boolean = false;

  aboutToAppear(): void {
    this.loadCurrentPage();
  }

  aboutToDisappear(): void {
    this.destroyed = true;
    this.loadGeneration += 1;
    this.clearPrefetchTimer();
    this.releasePixelMap();
    this.flushPendingPixelMapReleases();
  }

  private clearPrefetchTimer(): void {
    if (this.prefetchTimer >= 0) {
      clearTimeout(this.prefetchTimer);
      this.prefetchTimer = -1;
    }
  }

  private releasePixelMap(): void {
    if (this.pixelMap !== undefined) {
      this.pixelMap.release().catch(() => {});
      this.pixelMap = undefined;
    }
  }

  private schedulePixelMapRelease(oldPixelMap: image.PixelMap): void {
    this.pendingReleasePixelMaps.push(oldPixelMap);
    setTimeout(() => {
      const idx: number = this.pendingReleasePixelMaps.indexOf(oldPixelMap);
      if (idx >= 0) {
        this.pendingReleasePixelMaps.splice(idx, 1);
        oldPixelMap.release().catch(() => {});
      }
    }, 150);
  }

  private flushPendingPixelMapReleases(): void {
    while (this.pendingReleasePixelMaps.length > 0) {
      const pm: image.PixelMap | undefined = this.pendingReleasePixelMaps.pop();
      if (pm !== undefined) {
        pm.release().catch(() => {});
      }
    }
  }

  private onPageChanged(): void {
    this.loadCurrentPage();
  }

  private onDirectionChanged(): void {
    if (this.panels.length <= 1) {
      return;
    }
    const isRTL: boolean = this.readDirectionIndex === 1;
    const currentPanel: PanelRect | undefined = this.rawCurrentPanel();
    const resorted: Array<PanelRect> =
      sortPanelsMAGI(this.panels, isRTL, this.imageAspectRatio);
    this.panels = resorted;
    if (currentPanel !== undefined) {
      let bestIdx: number = 0;
      let bestIou: number = -1;
      for (let i: number = 0; i < resorted.length; i += 1) {
        const overlap: number = resorted[i].iou(currentPanel);
        if (overlap > bestIou) {
          bestIou = overlap;
          bestIdx = i;
        }
      }
      this.activePanelIndex = bestIdx;
    } else {
      this.activePanelIndex = 0;
    }
    this.updateCamera(true);
  }

  private onPanelExpandChanged(): void {
    this.updateCamera(true);
  }

  private isRTL(): boolean {
    return this.readDirectionIndex === 1;
  }

  private rawCurrentPanel(): PanelRect | undefined {
    if (this.panels.length === 0) {
      return undefined;
    }
    const clamped: number =
      Math.min(Math.max(this.activePanelIndex, 0), this.panels.length - 1);
    return this.panels[clamped];
  }

  private expandPanel(panel: PanelRect): PanelRect {
    if (this.panelExpandPercent <= 0) {
      return panel;
    }
    const scale: number = 1 + this.panelExpandPercent / 100;
    const halfW: number = panel.width * scale * 0.5;
    const halfH: number = panel.height * scale * 0.5;
    const x0: number = Math.max(0, panel.midX - halfW);
    const y0: number = Math.max(0, panel.midY - halfH);
    const x1: number = Math.min(1, panel.midX + halfW);
    const y1: number = Math.min(1, panel.midY + halfH);
    return new PanelRect(x0, y0, Math.max(x1 - x0, 0.01), Math.max(y1 - y0, 0.01));
  }

  private currentPanel(): PanelRect | undefined {
    const raw: PanelRect | undefined = this.rawCurrentPanel();
    return raw !== undefined ? this.expandPanel(raw) : undefined;
  }

  private fittedPageWidth(): number {
    if (this.viewportWidth <= 1 || this.viewportHeight <= 1) {
      return 1;
    }
    const vpAspect: number = this.viewportWidth / this.viewportHeight;
    if (vpAspect >= this.imageAspectRatio) {
      return this.viewportHeight * this.imageAspectRatio;
    }
    return this.viewportWidth;
  }

  private fittedPageHeight(): number {
    const w: number = this.fittedPageWidth();
    return this.imageAspectRatio > 0 ? w / this.imageAspectRatio : 1;
  }

  private updateCamera(animated: boolean): void {
    const baseW: number = this.fittedPageWidth();
    const baseH: number = this.fittedPageHeight();
    let targetScale: number = 1;
    let targetTx: number = 0;
    let targetTy: number = 0;

    const panel: PanelRect | undefined = this.currentPanel();
    if (!this.showFullPagePreview && panel !== undefined && this.panels.length > 0 &&
      baseW > 1 && baseH > 1) {
      const panelW: number = Math.max(panel.width * baseW, 1);
      const panelH: number = Math.max(panel.height * baseH, 1);
      const fitW: number = (this.viewportWidth * 0.92) / panelW;
      const fitH: number = (this.viewportHeight * 0.92) / panelH;
      targetScale = Math.min(Math.max(Math.min(fitW, fitH), 1.0), 4.5);

      const centerOffsetX: number = (panel.midX - 0.5) * baseW;
      const centerOffsetY: number = (panel.midY - 0.5) * baseH;
      targetTx = -centerOffsetX * targetScale;
      targetTy = -centerOffsetY * targetScale;
    }

    if (animated) {
      try {
        this.getUIContext().animateTo({
          duration: GUIDED_CAMERA_DURATION_MS,
          curve: Curve.EaseInOut
        }, () => {
          this.cameraScale = targetScale;
          this.cameraTx = targetTx;
          this.cameraTy = targetTy;
        });
      } catch (error) {
        this.cameraScale = targetScale;
        this.cameraTx = targetTx;
        this.cameraTy = targetTy;
      }
    } else {
      try {
        this.getUIContext().animateTo({ duration: 0 }, () => {
          this.cameraScale = targetScale;
          this.cameraTx = targetTx;
          this.cameraTy = targetTy;
        });
      } catch (error) {
        this.cameraScale = targetScale;
        this.cameraTx = targetTx;
        this.cameraTy = targetTy;
      }
    }
  }

  private stepPanel(delta: number): void {
    if (this.showFullPagePreview) {
      this.showFullPagePreview = false;
      this.updateCamera(true);
      return;
    }
    if (this.panels.length === 0) {
      this.onRequestPageTurn(delta, delta < 0);
      return;
    }
    const nextIdx: number = this.activePanelIndex + delta;
    if (nextIdx >= 0 && nextIdx < this.panels.length) {
      this.activePanelIndex = nextIdx;
      this.updateCamera(true);
    } else if (nextIdx >= this.panels.length) {
      this.onRequestPageTurn(1, false);
    } else {
      this.onRequestPageTurn(-1, true);
    }
  }

  private handleTap(localX: number, localY: number): void {
    if (this.controlsVisible && this.viewportHeight > 0 &&
      localY >= this.viewportHeight - GUIDED_CONTROLS_BAR_HEIGHT) {
      return;
    }
    const leftBound: number = this.viewportWidth * 0.30;
    const rightBound: number = this.viewportWidth * 0.70;
    if (localX < leftBound) {
      this.stepPanel(this.isRTL() ? 1 : -1);
      return;
    }
    if (localX > rightBound) {
      this.stepPanel(this.isRTL() ? -1 : 1);
      return;
    }
    this.onToggleControls();
  }

  private handleSwipeEnd(offsetX: number): void {
    const threshold: number = Math.max(this.viewportWidth * 0.10, GUIDED_SWIPE_MIN_DISTANCE);
    if (Math.abs(offsetX) < threshold) {
      return;
    }
    const swipedForward: boolean = this.isRTL() ? offsetX > 0 : offsetX < 0;
    this.stepPanel(swipedForward ? 1 : -1);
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

  private async loadCurrentPage(): Promise<void> {
    if (this.destroyed || this.pageNumber <= 0) {
      return;
    }
    const currentPageNum: number = this.pageNumber;
    const generation: number = ++this.loadGeneration;
    const isRTL: boolean = this.isRTL();
    const hadPreviousPage: boolean = this.pixelMap !== undefined;
    const panelCached: boolean =
      MangaPanelCache.hasCached(this.archiveId, currentPageNum, isRTL);
    this.clearPrefetchTimer();
    this.errorMessage = '';
    if (!hadPreviousPage) {
      this.isLoading = true;
      this.isDetecting = false;
      this.panels = [];
      this.activePanelIndex = 0;
      this.showFullPagePreview = false;
      this.cameraScale = 1;
      this.cameraTx = 0;
      this.cameraTy = 0;
    } else if (!panelCached) {
      // Keep the previous page and its camera framing frozen until the next page
      // is fully decoded and detected, avoiding a full-page flash between turns.
      this.isDetecting = true;
    }
    this.onPageStateChanged(currentPageNum, 0);

    let effectivePath: string = this.pagePath;
    let decodedPixelMap: image.PixelMap | undefined = undefined;
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      const cache: ImageDiskCache = new ImageDiskCache(context, this.serverUrl);
      const offlineCache: OfflineArchiveCache =
        new OfflineArchiveCache(context, this.serverUrl);

      let buffer: ArrayBuffer | undefined =
        offlineCache.readPage(this.archiveId, currentPageNum);
      if (buffer === undefined) {
        buffer = cache.readPage(this.archiveId, currentPageNum);
      }
      let shouldCache: boolean = false;
      if (buffer === undefined) {
        if (effectivePath.length === 0 && this.resolvePagePath !== undefined) {
          effectivePath = await this.resolvePagePath(currentPageNum);
          if (this.destroyed || generation !== this.loadGeneration) {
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
        const resolvedPage: ReaderPage = new ReaderPage(effectivePath, currentPageNum);
        buffer = await client.fetchArchivePage(
          resolvedPage,
          this.archiveId,
          undefined,
          true,
          true
        );
        shouldCache = buffer !== undefined;
      }
      if (buffer === undefined) {
        throw new Error(localized('服务器暂未生成该页面'));
      }
      if (shouldCache) {
        cache.writePage(this.archiveId, currentPageNum, buffer);
      }
      if (this.destroyed || generation !== this.loadGeneration) {
        return;
      }

      const source: image.ImageSource = image.createImageSource(buffer);
      let pageAspect: number = 0.707;
      try {
        const info: image.ImageInfo = await source.getImageInfo();
        if (this.destroyed || generation !== this.loadGeneration) {
          return;
        }
        if (info.size.width > 0 && info.size.height > 0) {
          pageAspect = info.size.width / info.size.height;
        }
        // Decode full-detail PixelMap because Guided Panel Mode zooms into individual panels.
        const decoded: DecodedImageResult | undefined =
          await ImageDownsampler.decodeReaderPage(
            source,
            info,
            0,
            0,
            false,
            false,
            true,
            (): boolean => this.destroyed || generation !== this.loadGeneration
          );
        if (decoded === undefined || this.destroyed || generation !== this.loadGeneration) {
          if (decoded !== undefined) {
            decoded.pixelMap.release().catch(() => {});
          }
          return;
        }
        decodedPixelMap = decoded.pixelMap;
      } finally {
        await source.release();
      }

      // Run AI / CV panel detection and MAGI topological sort before swapping the
      // visible PixelMap so both image and camera framing commit in a single frame.
      if (!panelCached) {
        this.isDetecting = true;
      }
      const detection: PanelDetectionResult = await MangaPanelCache.detectPanels(
        context,
        this.archiveId,
        currentPageNum,
        buffer,
        pageAspect,
        isRTL
      );
      if (this.destroyed || generation !== this.loadGeneration) {
        return;
      }

      const previousPixelMap: image.PixelMap | undefined = this.pixelMap;
      this.imageAspectRatio = pageAspect;
      this.pixelMap = decodedPixelMap;
      decodedPixelMap = undefined;
      this.panels = detection.panels;
      this.usedAI = detection.usedAI;
      this.activePanelIndex = this.startFromLastPanel && detection.panels.length > 0 ?
        detection.panels.length - 1 : 0;
      this.showFullPagePreview = false;
      this.isLoading = false;
      this.isDetecting = false;
      this.updateCamera(false);
      if (previousPixelMap !== undefined) {
        this.schedulePixelMapRelease(previousPixelMap);
      }
      this.onPageStateChanged(currentPageNum, 1);
      this.scheduleUpcomingPrefetch(generation, currentPageNum);
    } catch (error) {
      if (!this.destroyed && generation === this.loadGeneration) {
        this.releasePixelMap();
        this.panels = [];
        this.activePanelIndex = 0;
        this.cameraScale = 1;
        this.cameraTx = 0;
        this.cameraTy = 0;
        this.errorMessage = describeUserFacingError(error, localized('页面加载失败'));
        AppLog.error('panel', `Guided page ${currentPageNum} failed: ${AppLog.describe(error)}`);
        this.onPageStateChanged(currentPageNum, 2);
      }
    } finally {
      if (decodedPixelMap !== undefined) {
        decodedPixelMap.release().catch(() => {});
        decodedPixelMap = undefined;
      }
      if (!this.destroyed && generation === this.loadGeneration) {
        this.isLoading = false;
        this.isDetecting = false;
      }
    }
  }

  private scheduleUpcomingPrefetch(generation: number, currentPageNum: number): void {
    if (this.destroyed || this.resolveUpcomingPages === undefined) {
      return;
    }
    const targets: Array<ReaderPage> = this.resolveUpcomingPages(currentPageNum);
    if (targets.length === 0) {
      return;
    }
    const isRTL: boolean = this.isRTL();
    this.clearPrefetchTimer();
    this.prefetchTimer = setTimeout(() => {
      this.prefetchTimer = -1;
      this.prefetchUpcomingPages(generation, targets, isRTL).catch(() => {});
    }, 180);
  }

  private async prefetchUpcomingPages(
    generation: number,
    targets: Array<ReaderPage>,
    isRTL: boolean
  ): Promise<void> {
    for (let i: number = 0; i < targets.length; i += 1) {
      if (this.destroyed || generation !== this.loadGeneration) {
        return;
      }
      const target: ReaderPage = targets[i];
      if (target.pageNumber <= 0) {
        continue;
      }
      await this.prefetchSinglePage(generation, target.pageNumber, target.path, isRTL);
    }
  }

  private async prefetchSinglePage(
    generation: number,
    targetPageNum: number,
    initialPath: string,
    isRTL: boolean
  ): Promise<void> {
    if (this.destroyed || generation !== this.loadGeneration || targetPageNum <= 0) {
      return;
    }
    if (MangaPanelCache.hasCached(this.archiveId, targetPageNum, isRTL)) {
      this.onPageStateChanged(targetPageNum, 1);
      return;
    }
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      const cache: ImageDiskCache = new ImageDiskCache(context, this.serverUrl);
      const offlineCache: OfflineArchiveCache =
        new OfflineArchiveCache(context, this.serverUrl);

      let buffer: ArrayBuffer | undefined =
        offlineCache.readPage(this.archiveId, targetPageNum);
      if (buffer === undefined) {
        buffer = cache.readPage(this.archiveId, targetPageNum);
      }
      let shouldCache: boolean = false;
      if (buffer === undefined) {
        let effectivePath: string = initialPath;
        if (effectivePath.length === 0 && this.resolvePagePath !== undefined) {
          effectivePath = await this.resolvePagePath(targetPageNum);
          if (this.destroyed || generation !== this.loadGeneration || effectivePath.length === 0) {
            return;
          }
        }
        if (this.serverUrl.length === 0 || effectivePath.length === 0) {
          return;
        }
        const client: LanraragiApiClient =
          new LanraragiApiClient(this.serverUrl, this.apiKey);
        const resolvedPage: ReaderPage = new ReaderPage(effectivePath, targetPageNum);
        buffer = await client.fetchArchivePage(
          resolvedPage,
          this.archiveId,
          undefined,
          false,
          true
        );
        shouldCache = buffer !== undefined;
      }
      if (buffer === undefined || this.destroyed || generation !== this.loadGeneration) {
        return;
      }
      if (shouldCache) {
        cache.writePage(this.archiveId, targetPageNum, buffer);
      }

      let pageAspect: number = 0.707;
      const source: image.ImageSource = image.createImageSource(buffer);
      try {
        const info: image.ImageInfo = await source.getImageInfo();
        if (info.size.width > 0 && info.size.height > 0) {
          pageAspect = info.size.width / info.size.height;
        }
      } finally {
        await source.release();
      }
      if (this.destroyed || generation !== this.loadGeneration) {
        return;
      }

      await MangaPanelCache.detectPanels(
        context,
        this.archiveId,
        targetPageNum,
        buffer,
        pageAspect,
        isRTL
      );
      if (!this.destroyed && generation === this.loadGeneration) {
        this.onPageStateChanged(targetPageNum, 1);
      }
    } catch (error) {
      // Background prefetch is best-effort and must never interrupt reading.
    }
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.pixelMap !== undefined) {
        // Outer translation container (applied after inner scale).
        Stack({ alignContent: Alignment.Center }) {
          // Inner scaled page coordinate space (`baseW x baseH`).
          Stack({ alignContent: Alignment.TopStart }) {
            Image(this.pixelMap as image.PixelMap)
              .width(this.fittedPageWidth())
              .height(this.fittedPageHeight())
              .objectFit(ImageFit.Fill)
              .syncLoad(true)
              .interpolation(this.imageInterpolation())

            if (!this.showFullPagePreview && this.panels.length > 1) {
              this.activePanelCutoutOverlay()
            }

            if (this.showFullPagePreview && this.panels.length > 0) {
              this.fullPagePreviewOverlay()
            }
          }
          .width(this.fittedPageWidth())
          .height(this.fittedPageHeight())
          .scale({
            x: this.cameraScale,
            y: this.cameraScale,
            centerX: '50%',
            centerY: '50%'
          })
        }
        .width('100%')
        .height('100%')
        .translate({ x: this.cameraTx, y: this.cameraTy })
      } else if (this.isLoading) {
        Column({ space: 12 }) {
          LoadingProgress()
            .width(38)
            .height(38)
            .color('#FF4C8DFF')
          Text(localized(`正在加载第 ${this.pageNumber} 页`,
            `Loading page ${this.pageNumber}`))
            .fontSize(13.5)
            .fontWeight(FontWeight.Medium)
            .fontColor('#EBFFFFFF')
        }
        .padding({ left: 22, right: 22, top: 18, bottom: 18 })
        .backgroundColor('#B3111620')
        .borderRadius(20)
        .border({ width: 0.5, color: '#24FFFFFF' })
      } else if (this.errorMessage.length > 0) {
        Column({ space: 14 }) {
          Text(this.errorMessage)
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
              this.loadCurrentPage();
            })
        }
        .padding({ left: 24, right: 24, top: 20, bottom: 20 })
        .constraintSize({ maxWidth: 280 })
        .backgroundColor('#B3111620')
        .borderRadius(20)
        .border({ width: 0.5, color: '#24FFFFFF' })
      }

      // Floating bottom-right HUD pill (hidden when bottom scrubber dock is open).
      if (!this.controlsVisible && this.pixelMap !== undefined) {
        this.guidedHudPill()
      }
    }
    .width('100%')
    .height('100%')
    .clip(true)
    .backgroundColor(Color.Black)
    .onAreaChange((oldValue: Area, newValue: Area) => {
      const nextW: number = typeof newValue.width === 'number' ? newValue.width : 0;
      const nextH: number = typeof newValue.height === 'number' ? newValue.height : 0;
      if (nextW > 0 && nextH > 0 &&
        (Math.abs(nextW - this.viewportWidth) > 0.5 || Math.abs(nextH - this.viewportHeight) > 0.5)) {
        this.viewportWidth = nextW;
        this.viewportHeight = nextH;
        this.updateCamera(false);
      }
    })
    .onClick((event: ClickEvent) => {
      this.handleTap(event.x, event.y);
    })
    .parallelGesture(
      PanGesture({
        fingers: 1,
        direction: PanDirection.Horizontal,
        distance: 12
      })
        .onActionStart((event: GestureEvent) => {
          this.panOffsetX = 0;
          this.panSuppressed = event.fingerList.length > 1 ||
            (this.controlsVisible && event.fingerList.length > 0 &&
              event.fingerList[0].localY >= this.viewportHeight - GUIDED_CONTROLS_BAR_HEIGHT);
        })
        .onActionUpdate((event: GestureEvent) => {
          if (event.fingerList.length > 1) {
            this.panSuppressed = true;
          }
          this.panOffsetX = event.offsetX;
        })
        .onActionEnd(() => {
          const dx: number = this.panOffsetX;
          const suppressed: boolean = this.panSuppressed;
          this.panOffsetX = 0;
          this.panSuppressed = false;
          if (!suppressed) {
            this.handleSwipeEnd(dx);
          }
        })
        .onActionCancel(() => {
          this.panOffsetX = 0;
          this.panSuppressed = false;
        })
    )
  }

  @Builder
  private activePanelCutoutOverlay() {
    if (this.currentPanel() !== undefined) {
      Stack({ alignContent: Alignment.TopStart }) {
        // Top dim bar
        Column()
          .width(this.fittedPageWidth())
          .height((this.currentPanel() as PanelRect).y * this.fittedPageHeight())
          .backgroundColor('#B3000000')
          .position({ x: 0, y: 0 })
        // Bottom dim bar
        Column()
          .width(this.fittedPageWidth())
          .height((1 - (this.currentPanel() as PanelRect).y2) * this.fittedPageHeight())
          .backgroundColor('#B3000000')
          .position({
            x: 0,
            y: (this.currentPanel() as PanelRect).y2 * this.fittedPageHeight()
          })
        // Left dim bar
        Column()
          .width((this.currentPanel() as PanelRect).x * this.fittedPageWidth())
          .height((this.currentPanel() as PanelRect).height * this.fittedPageHeight())
          .backgroundColor('#B3000000')
          .position({
            x: 0,
            y: (this.currentPanel() as PanelRect).y * this.fittedPageHeight()
          })
        // Right dim bar
        Column()
          .width((1 - (this.currentPanel() as PanelRect).x2) * this.fittedPageWidth())
          .height((this.currentPanel() as PanelRect).height * this.fittedPageHeight())
          .backgroundColor('#B3000000')
          .position({
            x: (this.currentPanel() as PanelRect).x2 * this.fittedPageWidth(),
            y: (this.currentPanel() as PanelRect).y * this.fittedPageHeight()
          })
      }
      .width(this.fittedPageWidth())
      .height(this.fittedPageHeight())
      .hitTestBehavior(HitTestMode.None)
    }
  }

  @Builder
  private previewPanelBox(panel: PanelRect, idx: number) {
    Stack({ alignContent: Alignment.TopStart }) {
      Text(`${idx + 1}`)
        .fontSize(12)
        .fontWeight(FontWeight.Bold)
        .fontColor(Color.White)
        .padding({ left: 7, right: 7, top: 2, bottom: 2 })
        .backgroundColor(idx === this.activePanelIndex ? '#FF4C8DFF' : '#CC111620')
        .borderRadius(9)
        .margin({ left: 4, top: 4 })
    }
    .width(panel.width * this.fittedPageWidth())
    .height(panel.height * this.fittedPageHeight())
    .position({
      x: panel.x * this.fittedPageWidth(),
      y: panel.y * this.fittedPageHeight()
    })
    .backgroundColor(idx === this.activePanelIndex ? '#264C8DFF' : '#1AFFFFFF')
    .border({
      width: idx === this.activePanelIndex ? 2 : 1.2,
      color: idx === this.activePanelIndex ? '#FF4C8DFF' : '#B3FFFFFF'
    })
    .borderRadius(4)
    .onClick(() => {
      this.activePanelIndex = idx;
      this.showFullPagePreview = false;
      this.updateCamera(true);
    })
  }

  @Builder
  private fullPagePreviewOverlay() {
    Stack({ alignContent: Alignment.TopStart }) {
      ForEach(this.panels, (panel: PanelRect, idx: number) => {
        this.previewPanelBox(this.expandPanel(panel), idx)
      }, (panel: PanelRect, idx: number) =>
        `panel-box-${this.pageNumber}-${idx}-${this.panelExpandPercent}-${Math.round(panel.x * 1000)}-${Math.round(panel.y * 1000)}`)
    }
    .width(this.fittedPageWidth())
    .height(this.fittedPageHeight())
  }

  @Builder
  private guidedHudPill() {
    Stack({ alignContent: Alignment.BottomEnd }) {
      Row({ space: 8 }) {
        if (this.isDetecting) {
          LoadingProgress()
            .width(14)
            .height(14)
            .color('#FF4C8DFF')
          Text(localized('识别分镜中…', 'Detecting…'))
            .fontSize(11.5)
            .fontColor('#D9FFFFFF')
        } else {
          if (this.usedAI) {
            Text('AI')
              .fontSize(10)
              .fontWeight(FontWeight.Bold)
              .fontColor('#FF7AD99E')
              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
              .backgroundColor('#2E34C759')
              .borderRadius(8)
          }

          Text(this.panels.length > 0 ?
            localized(`第 ${this.activePanelIndex + 1}/${this.panels.length} 格`,
              `Panel ${this.activePanelIndex + 1}/${this.panels.length}`) :
            localized('整页', 'Full page'))
            .fontSize(11.5)
            .fontWeight(FontWeight.Medium)
            .fontColor(Color.White)

          Button(this.showFullPagePreview ?
            localized('分镜', 'Panel') : localized('整页', 'Full'))
            .type(ButtonType.Normal)
            .height(26)
            .padding({ left: 10, right: 10 })
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.showFullPagePreview ? Color.White : '#D9FFFFFF')
            .backgroundColor(this.showFullPagePreview ? '#FF4C8DFF' : '#26FFFFFF')
            .borderRadius(13)
            .onClick(() => {
              this.showFullPagePreview = !this.showFullPagePreview;
              this.updateCamera(true);
            })

          Button(this.isRTL() ?
            localized('从右到左', 'RTL') : localized('从左到右', 'LTR'))
            .type(ButtonType.Normal)
            .height(26)
            .padding({ left: 10, right: 10 })
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor('#D9FFFFFF')
            .backgroundColor('#26FFFFFF')
            .borderRadius(13)
            .onClick(() => {
              this.onToggleDirection();
            })
        }
      }
      .padding({ left: 12, right: 8, top: 6, bottom: 6 })
      .backgroundColor('#CC111620')
      .backgroundBlurStyle(BlurStyle.BACKGROUND_THIN)
      .borderRadius(20)
      .border({ width: 0.5, color: '#29FFFFFF' })
      .shadow({ radius: 16, color: '#80000000', offsetX: 0, offsetY: 4 })
      .margin({ right: 14, bottom: 22 })
    }
    .width('100%')
    .height('100%')
    .hitTestBehavior(HitTestMode.Transparent)
  }
}
