/**
 * Pure sizing and multi-stage downsampling planner.
 *
 * Kept free of `@kit.ImageKit` imports so host-side Hypium unit tests can
 * exercise every sizing, aspect-ratio, strip and progressive-halving case.
 */

export const MAX_READER_LONG_EDGE: number = 4096;
export const MAX_READER_STRIP_HEIGHT: number = 6144;
export const MAX_READER_DECODE_BYTES: number = 64 * 1024 * 1024;
// Raw sources up to this memory budget are decoded at native size first so the
// codec never applies coarse DCT/box scaling before our anti-aliased passes.
export const MAX_NATIVE_PREDECODE_BYTES: number = 96 * 1024 * 1024;
export const MAX_NATIVE_PREDECODE_EDGE: number = 8192;
export const RGBA_BYTES_PER_PIXEL: number = 4;

export const COVER_MAX_WIDTH_PX: number = 720;
export const COVER_MAX_HEIGHT_PX: number = 1080;

// Oversampling factors keep ArkUI's GPU scaling in the [0.65x, 1.0x] sweet spot
// where cubic/mipmap filtering stays razor-sharp without aliasing or extra RAM.
const SINGLE_PAGE_OVERSAMPLE: number = 1.5;
const DOUBLE_PAGE_OVERSAMPLE: number = 1.35;
const CONTINUOUS_WIDTH_OVERSAMPLE: number = 1.5;
// Skip resampling altogether when the source is within 8% of the target size:
// a 0.95x resample softens crisp line-art for almost zero memory gain.
const SKIP_RESAMPLE_RATIO: number = 1.08;

export enum DownsampleFilter {
  /** Bilinear + mipmap: ideal for 0.5x halving steps to kill screentone moire. */
  MipmapHalving = 2,
  /** Bicubic: ideal for the final (0.5, 1.0) pass to preserve crisp ink edges. */
  CubicFinal = 3
}

export class ImageDimensions {
  readonly width: number;
  readonly height: number;

  constructor(width: number, height: number) {
    this.width = Math.max(Math.round(width), 1);
    this.height = Math.max(Math.round(height), 1);
  }
}

export class DownsampleStep {
  readonly scaleX: number;
  readonly scaleY: number;
  readonly targetWidth: number;
  readonly targetHeight: number;
  readonly filter: DownsampleFilter;

  constructor(
    scaleX: number,
    scaleY: number,
    targetWidth: number,
    targetHeight: number,
    filter: DownsampleFilter
  ) {
    this.scaleX = scaleX;
    this.scaleY = scaleY;
    this.targetWidth = targetWidth;
    this.targetHeight = targetHeight;
    this.filter = filter;
  }
}

export class DownsamplePlan {
  readonly sourceWidth: number;
  readonly sourceHeight: number;
  readonly preDecodeSize: ImageDimensions | undefined;
  readonly targetWidth: number;
  readonly targetHeight: number;
  readonly steps: Array<DownsampleStep>;
  readonly wasDownsampled: boolean;
  /** True when display-fit decode is smaller than the full-detail ceiling. */
  readonly canPromoteForZoom: boolean;

  constructor(
    sourceWidth: number,
    sourceHeight: number,
    preDecodeSize: ImageDimensions | undefined,
    targetWidth: number,
    targetHeight: number,
    steps: Array<DownsampleStep>,
    canPromoteForZoom: boolean
  ) {
    this.sourceWidth = sourceWidth;
    this.sourceHeight = sourceHeight;
    this.preDecodeSize = preDecodeSize;
    this.targetWidth = targetWidth;
    this.targetHeight = targetHeight;
    this.steps = steps;
    this.wasDownsampled = targetWidth < sourceWidth || targetHeight < sourceHeight;
    this.canPromoteForZoom = canPromoteForZoom;
  }
}

/** Clamps a source dimension into safe GPU texture and RGBA memory ceilings. */
export function clampToReaderCeiling(
  sourceWidth: number,
  sourceHeight: number,
  continuous: boolean
): ImageDimensions {
  const safeWidth: number = Math.max(Math.floor(sourceWidth), 1);
  const safeHeight: number = Math.max(Math.floor(sourceHeight), 1);
  const isTallStrip: boolean = continuous && safeHeight > safeWidth * 2.2;
  const maxWidth: number = MAX_READER_LONG_EDGE;
  const maxHeight: number = isTallStrip ? MAX_READER_STRIP_HEIGHT : MAX_READER_LONG_EDGE;

  const widthScale: number = maxWidth / safeWidth;
  const heightScale: number = maxHeight / safeHeight;
  const sourceBytes: number = safeWidth * safeHeight * RGBA_BYTES_PER_PIXEL;
  const byteScale: number = Math.sqrt(MAX_READER_DECODE_BYTES / sourceBytes);
  const scale: number = Math.min(1, widthScale, heightScale, byteScale);

  if (scale >= 1) {
    return new ImageDimensions(safeWidth, safeHeight);
  }
  return new ImageDimensions(
    Math.max(Math.round(safeWidth * scale), 1),
    Math.max(Math.round(safeHeight * scale), 1)
  );
}

/**
 * Builds a multi-stage progressive downsampling plan from `source` to `target`.
 *
 * 1. If `source` fits inside the native pre-decode budget (`<= 96MB` & `<= 8192`),
 *    decode at full native resolution so the image codec never performs coarse
 *    pre-scaling. Otherwise pre-decode to `min(source, 2x target)` so stage 2
 *    still has full 2x oversampling data for clean anti-aliasing.
 * 2. Halve repeatedly with mipmap filtering (`DownsampleFilter.MipmapHalving`)
 *    whenever the remaining scale is `< 0.5x`.
 * 3. Finish with a single bicubic pass (`DownsampleFilter.CubicFinal`) for the
 *    exact target size.
 */
export function buildDownsamplePlan(
  sourceWidth: number,
  sourceHeight: number,
  targetWidth: number,
  targetHeight: number,
  canPromoteForZoom: boolean = false
): DownsamplePlan {
  const srcW: number = Math.max(Math.floor(sourceWidth), 1);
  const srcH: number = Math.max(Math.floor(sourceHeight), 1);
  const dstW: number = Math.min(Math.max(Math.round(targetWidth), 1), srcW);
  const dstH: number = Math.min(Math.max(Math.round(targetHeight), 1), srcH);

  // Already at target size (or within tiny threshold): decode natively with zero scale passes.
  if (srcW <= dstW * SKIP_RESAMPLE_RATIO && srcH <= dstH * SKIP_RESAMPLE_RATIO &&
    srcW <= MAX_READER_STRIP_HEIGHT && srcH <= MAX_READER_STRIP_HEIGHT) {
    // Only skip if we are not violating an explicit smaller target like cover bounds
    // when source is already close to target.
    if (srcW === dstW && srcH === dstH) {
      return new DownsamplePlan(srcW, srcH, undefined, srcW, srcH, [], canPromoteForZoom);
    }
  }

  let preDecodeSize: ImageDimensions | undefined = undefined;
  let curW: number = srcW;
  let curH: number = srcH;

  const rawBytes: number = srcW * srcH * RGBA_BYTES_PER_PIXEL;
  const rawLongEdge: number = Math.max(srcW, srcH);
  if (rawBytes > MAX_NATIVE_PREDECODE_BYTES || rawLongEdge > MAX_NATIVE_PREDECODE_EDGE) {
    // Pre-decode at 2x target (bounded by native budget) to prevent OOM while
    // keeping 2x pixels for clean anti-aliased downsampling.
    const desiredPreW: number = Math.min(srcW, dstW * 2);
    const desiredPreH: number = Math.min(srcH, dstH * 2);
    const preScaleBudget: number = Math.min(
      1,
      MAX_NATIVE_PREDECODE_EDGE / Math.max(desiredPreW, desiredPreH),
      Math.sqrt(MAX_NATIVE_PREDECODE_BYTES / (desiredPreW * desiredPreH * RGBA_BYTES_PER_PIXEL))
    );
    curW = Math.max(Math.round(desiredPreW * preScaleBudget), dstW);
    curH = Math.max(Math.round(desiredPreH * preScaleBudget), dstH);
    if (curW < srcW || curH < srcH) {
      preDecodeSize = new ImageDimensions(curW, curH);
    }
  }

  const steps: Array<DownsampleStep> = [];
  // Progressive 0.5x mipmap halving until within 2x of target.
  while (curW > dstW * 2 && curH > dstH * 2) {
    const nextW: number = Math.max(Math.round(curW * 0.5), dstW);
    const nextH: number = Math.max(Math.round(curH * 0.5), dstH);
    steps.push(new DownsampleStep(
      nextW / curW,
      nextH / curH,
      nextW,
      nextH,
      DownsampleFilter.MipmapHalving
    ));
    curW = nextW;
    curH = nextH;
  }

  if (curW > dstW || curH > dstH) {
    steps.push(new DownsampleStep(
      dstW / curW,
      dstH / curH,
      dstW,
      dstH,
      DownsampleFilter.CubicFinal
    ));
  }

  return new DownsamplePlan(srcW, srcH, preDecodeSize, dstW, dstH, steps, canPromoteForZoom);
}

/**
 * Viewport-aware reader display plan.
 *
 * Pre-downsamples oversized pages cleanly toward `1.5x` physical display pixels
 * so ArkUI renders inside its sharp `[0.67x, 1.0x]` range, while flagging
 * `canPromoteForZoom` whenever higher native detail remains available for
 * pinch-zoom promotion.
 */
export function planReaderDisplayDecode(
  sourceWidth: number,
  sourceHeight: number,
  viewportWidthPx: number,
  viewportHeightPx: number,
  continuous: boolean,
  doublePage: boolean
): DownsamplePlan {
  const srcW: number = Math.max(Math.floor(sourceWidth), 1);
  const srcH: number = Math.max(Math.floor(sourceHeight), 1);
  const fullCeiling: ImageDimensions = clampToReaderCeiling(srcW, srcH, continuous);

  // Fall back to full-detail ceiling when viewport hasn't been measured yet.
  if (viewportWidthPx <= 0 || viewportHeightPx <= 0) {
    return buildDownsamplePlan(srcW, srcH, fullCeiling.width, fullCeiling.height, false);
  }

  let idealW: number = fullCeiling.width;
  let idealH: number = fullCeiling.height;

  if (continuous) {
    // Waterfall mode fits by width: anchor target width to physical screen width
    // so long webtoon strips remain crisp across their entire length.
    const desiredW: number = Math.round(viewportWidthPx * CONTINUOUS_WIDTH_OVERSAMPLE);
    if (desiredW < fullCeiling.width) {
      const ratio: number = desiredW / srcW;
      idealW = Math.max(Math.round(srcW * ratio), 1);
      idealH = Math.max(Math.round(srcH * ratio), 1);
    }
  } else {
    const slotW: number = doublePage ? Math.max(viewportWidthPx * 0.5, 1) : viewportWidthPx;
    const slotH: number = viewportHeightPx;
    const oversample: number = doublePage ? DOUBLE_PAGE_OVERSAMPLE : SINGLE_PAGE_OVERSAMPLE;
    const fitScale: number = Math.min(slotW / srcW, slotH / srcH);
    const targetScale: number = Math.min(1, fitScale * oversample);
    const candidateW: number = Math.max(Math.round(srcW * targetScale), 1);
    const candidateH: number = Math.max(Math.round(srcH * targetScale), 1);
    if (candidateW < fullCeiling.width && candidateH < fullCeiling.height) {
      idealW = candidateW;
      idealH = candidateH;
    }
  }

  // Clamp to fullCeiling and skip insignificant (<8%) downscales to avoid
  // softening an image that is already close to the target dimensions.
  idealW = Math.min(idealW, fullCeiling.width);
  idealH = Math.min(idealH, fullCeiling.height);

  if (fullCeiling.width <= idealW * SKIP_RESAMPLE_RATIO &&
    fullCeiling.height <= idealH * SKIP_RESAMPLE_RATIO) {
    idealW = fullCeiling.width;
    idealH = fullCeiling.height;
  }

  const canPromote: boolean =
    idealW < fullCeiling.width * 0.92 || idealH < fullCeiling.height * 0.92;
  return buildDownsamplePlan(srcW, srcH, idealW, idealH, canPromote);
}

/** High-detail decode plan used when the user pinches to zoom in. */
export function planReaderFullDetailDecode(
  sourceWidth: number,
  sourceHeight: number,
  continuous: boolean
): DownsamplePlan {
  const srcW: number = Math.max(Math.floor(sourceWidth), 1);
  const srcH: number = Math.max(Math.floor(sourceHeight), 1);
  const ceiling: ImageDimensions = clampToReaderCeiling(srcW, srcH, continuous);
  return buildDownsamplePlan(srcW, srcH, ceiling.width, ceiling.height, false);
}

/** High-DPI cover decode plan (`720x1080` max, never upscaling). */
export function planCoverDecode(
  sourceWidth: number,
  sourceHeight: number
): DownsamplePlan {
  const srcW: number = Math.max(Math.floor(sourceWidth), 1);
  const srcH: number = Math.max(Math.floor(sourceHeight), 1);
  const scale: number = Math.min(
    1,
    COVER_MAX_WIDTH_PX / srcW,
    COVER_MAX_HEIGHT_PX / srcH
  );
  if (scale >= 1) {
    return buildDownsamplePlan(srcW, srcH, srcW, srcH, false);
  }
  const dstW: number = Math.max(Math.round(srcW * scale), 1);
  const dstH: number = Math.max(Math.round(srcH * scale), 1);
  return buildDownsamplePlan(srcW, srcH, dstW, dstH, false);
}
