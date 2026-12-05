import { common } from '@kit.AbilityKit';
import { image } from '@kit.ImageKit';
import { ImageDiskCache } from '../../data/cache/ImageDiskCache';
import { DecodedImageResult, ImageDownsampler } from '../../data/image/ImageDownsampler';
import { LanraragiApiClient } from '../../data/network/LanraragiApiClient';
import { archiveTypeLabel } from '../../domain/model/LanraragiModels';

/**
 * Thumbnail for one archive, decoded from the disk cache or the server.
 *
 * Shared by the library grid/list and the history list: both show the same
 * covers for the same archive, so the decode, downscale and release rules live
 * in one place instead of being copied per screen.
 */
@Component
export struct ArchiveCoverView {
  archiveId: string = '';
  fileExtension: string = '';
  serverUrl: string = '';
  apiKey: string = '';
  coverWidth: number | string = 68;
  coverHeight: number | string = 92;
  coverRadius: number | BorderRadiuses = 12;
  /**
   * Whether a cover may be cropped, decided per image by its shape.
   *
   * Portrait covers fill the card and are trimmed: they are roughly the card's
   * own proportions, so little is lost. Landscape ones are shown whole, since
   * trimming a wide image to a tall card throws away most of the artwork.
   */
  @Prop cropCover: boolean = true;
  @State private cover: image.PixelMap | undefined = undefined;
  @State private isLoading: boolean = false;
  /** False once a decoded cover has been measured and found to be wide. */
  @State private coverIsPortrait: boolean = true;
  /**
   * Written by the reader when a user sets a new cover for an archive (`<id>:<ts>`).
   * Only the mounted cover matching that archive id reloads itself.
   */
  @StorageProp('lanarkLastUpdatedCoverId') @Watch('onGlobalCoverUpdated')
  private lastUpdatedCoverId: string = '';
  // Set when the component is destroyed. A cover decode that is still awaiting
  // when that happens would otherwise assign `cover` after the only release ran.
  private destroyed: boolean = false;
  private coverGeneration: number = 0;
  private pendingReload: boolean = false;

  aboutToAppear(): void {
    this.loadCover();
  }

  private onGlobalCoverUpdated(): void {
    if (this.destroyed || this.archiveId.length === 0 ||
      !this.lastUpdatedCoverId.startsWith(`${this.archiveId}:`)) {
      return;
    }
    this.coverGeneration += 1;
    this.releaseCover();
    if (this.isLoading) {
      this.pendingReload = true;
      return;
    }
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
          // A portrait cover fills the card and trims the overflow, which is
          // close to its own shape. A landscape one is kept whole: fitting it to
          // a tall card would discard most of the artwork. `cropCover` is the
          // user's switch for whether any of this happens at all.
          .objectFit(this.cropCover && this.coverIsPortrait ?
            ImageFit.Cover : ImageFit.Contain)
          .interpolation(ImageInterpolation.Medium)
      } else {
        Column({ space: 8 }) {
          if (this.isLoading) {
            LoadingProgress()
              .width(22)
              .height(22)
              .color($r('app.color.text_tertiary'))
          }
          if (this.fileExtension.length > 0) {
            Text(archiveTypeLabel(this.fileExtension))
              .fontSize(10)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.extension_text'))
              .padding({ left: 7, right: 7, top: 3, bottom: 3 })
              .backgroundColor($r('app.color.surface'))
              .borderRadius(6)
              .hitTestBehavior(HitTestMode.None)
          }
        }
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      }
    }
    .width(this.coverWidth)
    .height(this.coverHeight)
    .backgroundColor($r('app.color.surface_muted'))
    .borderRadius(this.coverRadius)
    .clip(true)
  }

  /**
   * Records whether the decoded cover is portrait or landscape.
   *
   * Defaults to portrait on failure, so a cover that cannot be measured keeps
   * the filling behaviour rather than suddenly showing as a small centred image.
   */
  private async measureCover(decoded: image.PixelMap): Promise<void> {
    try {
      const info: image.ImageInfo = await decoded.getImageInfo();
      const width: number = info.size.width;
      const height: number = info.size.height;
      if (width > 0 && height > 0) {
        this.coverIsPortrait = height >= width;
      }
    } catch (error) {
      // Leave the default in place.
    }
  }

  private async loadCover(): Promise<void> {
    if (this.isLoading || this.archiveId.length === 0 || this.serverUrl.length === 0) {
      return;
    }
    const generation: number = this.coverGeneration;
    this.isLoading = true;
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      const cache: ImageDiskCache = new ImageDiskCache(context, this.serverUrl);
      let buffer: ArrayBuffer | undefined = cache.readCover(this.archiveId);
      let shouldCache: boolean = false;
      const client: LanraragiApiClient =
        new LanraragiApiClient(this.serverUrl, this.apiKey);
      if (buffer === undefined) {
        buffer = await client.fetchArchiveThumbnail(this.archiveId);
        shouldCache = buffer !== undefined;
      }
      if (buffer === undefined || this.destroyed || generation !== this.coverGeneration) {
        return;
      }
      const source: image.ImageSource = image.createImageSource(buffer);
      try {
        let decoded: image.PixelMap | undefined = undefined;
        if (shouldCache) {
          const info: image.ImageInfo = await source.getImageInfo();
          if (this.destroyed || generation !== this.coverGeneration) {
            return;
          }
          const result: DecodedImageResult | undefined =
            await ImageDownsampler.decodeCover(
              source,
              info,
              (): boolean => this.destroyed || generation !== this.coverGeneration
            );
          if (result === undefined) {
            return;
          }
          decoded = result.pixelMap;
        } else {
          decoded = await source.createPixelMap();
        }
        if (this.destroyed || generation !== this.coverGeneration) {
          decoded.release().catch(() => {});
          return;
        }
        // Written before the state takes ownership: publishing the PixelMap
        // first would let aboutToBeDeleted release it while the encoder is still
        // reading it, and a shortened encode would be cached for good.
        if (shouldCache) {
          await cache.writeCover(this.archiveId, decoded);
        }
        if (this.destroyed || generation !== this.coverGeneration) {
          decoded.release().catch(() => {});
          return;
        }
        // Measured on the decoded cover, so the cached path is measured too —
        // it never reads the ImageInfo that the encoding path needed.
        await this.measureCover(decoded);
        if (this.destroyed || generation !== this.coverGeneration) {
          decoded.release().catch(() => {});
          return;
        }
        this.releaseCover();
        this.cover = decoded;
      } finally {
        await source.release();
      }
    } catch (error) {
      // The extension placeholder remains available when a cover cannot be loaded.
    } finally {
      this.isLoading = false;
      if (this.pendingReload && !this.destroyed) {
        this.pendingReload = false;
        this.loadCover();
      }
    }
  }
}
