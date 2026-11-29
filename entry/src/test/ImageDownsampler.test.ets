import { describe, expect, it } from '@ohos/hypium';
import {
  buildDownsamplePlan,
  clampToReaderCeiling,
  COVER_MAX_HEIGHT_PX,
  COVER_MAX_WIDTH_PX,
  DownsampleFilter,
  DownsamplePlan,
  ImageDimensions,
  MAX_READER_DECODE_BYTES,
  MAX_READER_LONG_EDGE,
  MAX_READER_STRIP_HEIGHT,
  planCoverDecode,
  planReaderDisplayDecode,
  planReaderFullDetailDecode,
  RGBA_BYTES_PER_PIXEL
} from '../main/ets/data/image/DownsamplePlanner';

export default function imageDownsamplerTest() {
  describe('imageDownsampler', () => {
    it('keeps native resolution with zero resampling when source fits viewport headroom', 0, () => {
      const plan: DownsamplePlan = planReaderDisplayDecode(
        1800, 2500, 1600, 2560, false, false
      );
      expect(plan.targetWidth).assertEqual(1800);
      expect(plan.targetHeight).assertEqual(2500);
      expect(plan.steps.length).assertEqual(0);
      expect(plan.wasDownsampled).assertFalse();
      expect(plan.canPromoteForZoom).assertFalse();
    });

    it('uses progressive mipmap halving plus cubic final pass for oversized high-res scans', 0, () => {
      // 6000x8400 exceeds 96MB raw RGBA (>200MB) and shrinks >2x to 2400x3360 on a 1600x2560 screen.
      const plan: DownsamplePlan = planReaderDisplayDecode(
        6000, 8400, 1600, 2560, false, false
      );
      expect(plan.wasDownsampled).assertTrue();
      expect(plan.canPromoteForZoom).assertTrue();
      expect(plan.targetWidth).assertEqual(2400);
      expect(plan.targetHeight).assertEqual(3360);
      expect(plan.preDecodeSize !== undefined).assertTrue();
      expect(plan.steps.length >= 1).assertTrue();
      const lastFilter: DownsampleFilter = plan.steps[plan.steps.length - 1].filter;
      expect(lastFilter).assertEqual(DownsampleFilter.CubicFinal);
    });

    it('decodes medium-large high-res scans natively before anti-aliased downsampling', 0, () => {
      // 3600x5040 is ~72MB RGBA (<96MB budget), so codec must NOT coarse-prescale it.
      const plan: DownsamplePlan = planReaderDisplayDecode(
        3600, 5040, 1600, 2560, false, false
      );
      expect(plan.preDecodeSize).assertUndefined();
      expect(plan.targetWidth).assertEqual(2400);
      expect(plan.targetHeight).assertEqual(3360);
      expect(plan.steps.length).assertEqual(1);
      expect(plan.steps[0].filter).assertEqual(DownsampleFilter.CubicFinal);
      expect(plan.canPromoteForZoom).assertTrue();
    });

    it('promotes zoomed high-res scans up to the 4096/64MB full-detail ceiling', 0, () => {
      const fullPlan: DownsamplePlan = planReaderFullDetailDecode(3600, 5040, false);
      expect(fullPlan.targetHeight).assertEqual(MAX_READER_LONG_EDGE);
      expect(fullPlan.targetWidth).assertEqual(2926);
      expect(fullPlan.canPromoteForZoom).assertFalse();
      const bytes: number = fullPlan.targetWidth * fullPlan.targetHeight * RGBA_BYTES_PER_PIXEL;
      expect(bytes <= MAX_READER_DECODE_BYTES).assertTrue();
    });

    it('preserves full readable width on tall continuous webtoon strips', 0, () => {
      const ceiling: ImageDimensions = clampToReaderCeiling(1400, 10000, true);
      expect(ceiling.height).assertEqual(MAX_READER_STRIP_HEIGHT);
      expect(ceiling.width).assertEqual(860);

      // A 1600x5600 webtoon strip fits inside MAX_READER_STRIP_HEIGHT and 64MB,
      // keeping full 1600px native width instead of being crushed to 4096px height.
      const stripPlan: DownsamplePlan = planReaderDisplayDecode(
        1600, 5600, 1600, 2560, true, false
      );
      expect(stripPlan.targetWidth).assertEqual(1600);
      expect(stripPlan.targetHeight).assertEqual(5600);
      expect(stripPlan.steps.length).assertEqual(0);
    });

    it('uses progressive halving steps when downsampling covers from large originals', 0, () => {
      const coverPlan: DownsamplePlan = planCoverDecode(3000, 4200);
      expect(coverPlan.targetWidth <= COVER_MAX_WIDTH_PX).assertTrue();
      expect(coverPlan.targetHeight <= COVER_MAX_HEIGHT_PX).assertTrue();
      expect(coverPlan.targetWidth).assertEqual(720);
      expect(coverPlan.targetHeight).assertEqual(1008);
      // 3000 -> 1500 (MipmapHalving) -> 750 (MipmapHalving) -> 720 (CubicFinal)
      expect(coverPlan.steps.length).assertEqual(3);
      expect(coverPlan.steps[0].filter).assertEqual(DownsampleFilter.MipmapHalving);
      expect(coverPlan.steps[1].filter).assertEqual(DownsampleFilter.MipmapHalving);
      expect(coverPlan.steps[2].filter).assertEqual(DownsampleFilter.CubicFinal);
    });

    it('never upscales small images or covers', 0, () => {
      const smallCover: DownsamplePlan = planCoverDecode(400, 560);
      expect(smallCover.targetWidth).assertEqual(400);
      expect(smallCover.targetHeight).assertEqual(560);
      expect(smallCover.steps.length).assertEqual(0);

      const direct: DownsamplePlan = buildDownsamplePlan(800, 600, 1600, 1200, false);
      expect(direct.targetWidth).assertEqual(800);
      expect(direct.targetHeight).assertEqual(600);
      expect(direct.steps.length).assertEqual(0);
    });
  });
}
