import { display } from '@kit.ArkUI';
import { image } from '@kit.ImageKit';
import {
  DownsampleFilter,
  DownsamplePlan,
  DownsampleStep,
  ImageDimensions,
  planCoverDecode,
  planReaderDisplayDecode,
  planReaderFullDetailDecode
} from './DownsamplePlanner';

export class DecodedImageResult {
  readonly pixelMap: image.PixelMap;
  readonly plan: DownsamplePlan;

  constructor(pixelMap: image.PixelMap, plan: DownsamplePlan) {
    this.pixelMap = pixelMap;
    this.plan = plan;
  }
}

/**
 * High-quality multi-stage image downsampler backed by HarmonyOS ImageKit.
 *
 * Replaces coarse single-step `createPixelMap({ desiredSize })` calls with
 * native-resolution decoding (when within safe RAM bounds) followed by
 * progressive `PixelMap.scale` passes: mipmap-filtered halving
 * (`AntiAliasingLevel.MEDIUM`) to eliminate screentone aliasing, finishing with
 * bicubic resampling (`AntiAliasingLevel.HIGH`) for crisp line-art and text.
 */
export class ImageDownsampler {
  /** Reads the device's physical screen size in pixels, or undefined on failure. */
  static defaultDisplayPixels(): ImageDimensions | undefined {
    try {
      const current: display.Display = display.getDefaultDisplaySync();
      if (current.width > 0 && current.height > 0) {
        return new ImageDimensions(current.width, current.height);
      }
    } catch (error) {
      // Fall back to viewport-free ceiling when display metrics are unavailable.
    }
    return undefined;
  }

  /** Decodes a reader page matched to the physical viewport for crisp 1x display. */
  static async decodeReaderPage(
    source: image.ImageSource,
    info: image.ImageInfo,
    viewportWidthPx: number,
    viewportHeightPx: number,
    continuous: boolean,
    doublePage: boolean,
    fullDetail: boolean,
    isCancelled: () => boolean
  ): Promise<DecodedImageResult | undefined> {
    const plan: DownsamplePlan = fullDetail ?
      planReaderFullDetailDecode(info.size.width, info.size.height, continuous) :
      planReaderDisplayDecode(
        info.size.width,
        info.size.height,
        viewportWidthPx,
        viewportHeightPx,
        continuous,
        doublePage
      );
    return ImageDownsampler.executePlan(source, plan, isCancelled);
  }

  /** Decodes a high-DPI cover thumbnail via progressive anti-aliased downsampling. */
  static async decodeCover(
    source: image.ImageSource,
    info: image.ImageInfo,
    isCancelled: () => boolean
  ): Promise<DecodedImageResult | undefined> {
    const plan: DownsamplePlan = planCoverDecode(info.size.width, info.size.height);
    return ImageDownsampler.executePlan(source, plan, isCancelled);
  }

  private static readonly MAX_CONCURRENT_DECODES: number = 2;
  private static activeDecodes: number = 0;
  private static decodeWaiters: Array<() => void> = [];

  private static async acquireDecodeSlot(): Promise<void> {
    if (ImageDownsampler.activeDecodes < ImageDownsampler.MAX_CONCURRENT_DECODES) {
      ImageDownsampler.activeDecodes += 1;
      return;
    }
    await new Promise<void>((resolve: () => void) => {
      ImageDownsampler.decodeWaiters.push(resolve);
    });
    ImageDownsampler.activeDecodes += 1;
  }

  private static releaseDecodeSlot(): void {
    ImageDownsampler.activeDecodes = Math.max(ImageDownsampler.activeDecodes - 1, 0);
    const next: (() => void) | undefined = ImageDownsampler.decodeWaiters.shift();
    if (next !== undefined) {
      next();
    }
  }

  /** Executes a precomputed `DownsamplePlan`, releasing safely on cancellation or error. */
  static async executePlan(
    source: image.ImageSource,
    plan: DownsamplePlan,
    isCancelled: () => boolean
  ): Promise<DecodedImageResult | undefined> {
    if (isCancelled()) {
      return undefined;
    }
    await ImageDownsampler.acquireDecodeSlot();
    try {
      if (isCancelled()) {
        return undefined;
      }
      const needsScale: boolean = plan.steps.length > 0;
      const options: image.DecodingOptions = {
        editable: needsScale,
        desiredPixelFormat: image.PixelMapFormat.RGBA_8888
      };
      if (plan.preDecodeSize !== undefined) {
        options.desiredSize = {
          width: plan.preDecodeSize.width,
          height: plan.preDecodeSize.height
        };
      }

      const pixelMap: image.PixelMap = await source.createPixelMap(options);
      try {
        if (isCancelled()) {
          pixelMap.release().catch(() => {});
          return undefined;
        }
        for (let index: number = 0; index < plan.steps.length; index += 1) {
          const step: DownsampleStep = plan.steps[index];
          const level: image.AntiAliasingLevel =
            step.filter === DownsampleFilter.MipmapHalving ?
              image.AntiAliasingLevel.MEDIUM : image.AntiAliasingLevel.HIGH;
          await pixelMap.scale(step.scaleX, step.scaleY, level);
          if (isCancelled()) {
            pixelMap.release().catch(() => {});
            return undefined;
          }
        }
        return new DecodedImageResult(pixelMap, plan);
      } catch (error) {
        pixelMap.release().catch(() => {});
        throw error as Error;
      }
    } finally {
      ImageDownsampler.releaseDecodeSlot();
    }
  }
}
