import { common } from '@kit.AbilityKit';
import { taskpool } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  OnnxArkTSType,
  OnnxEnvironment,
  OnnxExecutionMode,
  OnnxLoggingLevel,
  OnnxOptimizationLevel,
  OnnxResult,
  OnnxSession,
  OnnxSessionOptions,
  OnnxTensor,
  OnnxValue,
  OnnxValueType,
  TensorInfo
} from '@ohos/onnxruntime';
import { AppLog } from '../log/AppLog';

const PANEL_LOG_DOMAIN: number = 0x0001;
const PANEL_LOG_TAG: string = 'LanArkPanel';

function panelLog(msg: string): void {
  hilog.info(PANEL_LOG_DOMAIN, PANEL_LOG_TAG, '%{public}s', msg);
  AppLog.info('panel', msg);
}

function panelErr(msg: string): void {
  hilog.error(PANEL_LOG_DOMAIN, PANEL_LOG_TAG, '%{public}s', msg);
  AppLog.error('panel', msg);
}

const RFDETR_INPUT_SIZE: number = 576;
const MODEL_FILENAMES: Array<string> = ['MangaPanelRFDETR.onnx', 'MangaPanelDetector.onnx'];
const IMAGENET_MEAN_R: number = 0.485;
const IMAGENET_MEAN_G: number = 0.456;
const IMAGENET_MEAN_B: number = 0.406;
const IMAGENET_STD_R: number = 0.229;
const IMAGENET_STD_G: number = 0.224;
const IMAGENET_STD_B: number = 0.225;

/**
 * Normalized manga panel bounding box in top-left origin `[0, 1]` coordinates.
 */
export class PanelRect {
  readonly x: number;
  readonly y: number;
  readonly width: number;
  readonly height: number;

  constructor(x: number, y: number, width: number, height: number) {
    const clampedX: number = Math.min(Math.max(x, 0), 1);
    const clampedY: number = Math.min(Math.max(y, 0), 1);
    const maxW: number = Math.max(0, 1 - clampedX);
    const maxH: number = Math.max(0, 1 - clampedY);
    this.x = clampedX;
    this.y = clampedY;
    this.width = Math.min(Math.max(width, 0), maxW);
    this.height = Math.min(Math.max(height, 0), maxH);
  }

  get x2(): number {
    return this.x + this.width;
  }

  get y2(): number {
    return this.y + this.height;
  }

  get midX(): number {
    return this.x + this.width * 0.5;
  }

  get midY(): number {
    return this.y + this.height * 0.5;
  }

  get area(): number {
    return this.width * this.height;
  }

  eroded(fraction: number): PanelRect {
    const dx: number = this.width * fraction;
    const dy: number = this.height * fraction;
    const newW: number = Math.max(this.width - 2 * dx, 0.001);
    const newH: number = Math.max(this.height - 2 * dy, 0.001);
    return new PanelRect(this.x + dx, this.y + dy, newW, newH);
  }

  padded(pad: number): PanelRect {
    const x0: number = Math.max(0, this.x - pad);
    const y0: number = Math.max(0, this.y - pad);
    const x1: number = Math.min(1, this.x2 + pad);
    const y1: number = Math.min(1, this.y2 + pad);
    return new PanelRect(x0, y0, Math.max(x1 - x0, 0.04), Math.max(y1 - y0, 0.04));
  }

  iou(other: PanelRect): number {
    const ix1: number = Math.max(this.x, other.x);
    const iy1: number = Math.max(this.y, other.y);
    const ix2: number = Math.min(this.x2, other.x2);
    const iy2: number = Math.min(this.y2, other.y2);
    if (ix2 <= ix1 || iy2 <= iy1) {
      return 0;
    }
    const inter: number = (ix2 - ix1) * (iy2 - iy1);
    const union: number = this.area + other.area - inter;
    return union > 0 ? inter / union : 0;
  }

  static fullPage(): PanelRect {
    return new PanelRect(0, 0, 1, 1);
  }
}

export class PanelDetectionResult {
  readonly panels: Array<PanelRect>;
  readonly usedAI: boolean;

  constructor(panels: Array<PanelRect>, usedAI: boolean) {
    this.panels = panels;
    this.usedAI = usedAI;
  }
}

class ScoredBox {
  readonly rect: PanelRect;
  readonly score: number;

  constructor(rect: PanelRect, score: number) {
    this.rect = rect;
    this.score = score;
  }
}

class IndexedRect {
  readonly index: number;
  readonly rect: PanelRect;

  constructor(index: number, rect: PanelRect) {
    this.index = index;
    this.rect = rect;
  }
}

class DirectedEdge {
  readonly from: number;
  readonly to: number;
  readonly weight: number;

  constructor(from: number, to: number, weight: number) {
    this.from = from;
    this.to = to;
    this.weight = weight;
  }
}

class ValleySegment {
  readonly start: number;
  readonly end: number;

  constructor(start: number, end: number) {
    this.start = start;
    this.end = end;
  }
}

class IntBox {
  readonly x0: number;
  readonly y0: number;
  readonly x1: number;
  readonly y1: number;

  constructor(x0: number, y0: number, x1: number, y1: number) {
    this.x0 = x0;
    this.y0 = y0;
    this.x1 = x1;
    this.y1 = y1;
  }
}

/** Converts IEEE-754 float16 bits (uint16) to JS float64. */
function float16ToFloat32(bits: number): number {
  const sign: number = (bits & 0x8000) !== 0 ? -1 : 1;
  const exp: number = (bits >> 10) & 0x1f;
  const frac: number = bits & 0x03ff;
  if (exp === 0) {
    return sign * Math.pow(2, -14) * (frac / 1024);
  }
  if (exp === 31) {
    return frac === 0 ? sign * Infinity : NaN;
  }
  return sign * Math.pow(2, exp - 15) * (1 + frac / 1024);
}

function sigmoid(x: number): number {
  if (x >= 0) {
    const z: number = Math.exp(-x);
    return 1 / (1 + z);
  }
  const z: number = Math.exp(x);
  return z / (1 + z);
}

class OnnxOutputData {
  readonly shape: Array<number>;
  readonly data: Float32Array;

  constructor(shape: Array<number>, data: Float32Array) {
    this.shape = shape;
    this.data = data;
  }
}

/**
 * Runs RF-DETR ONNX inference on a TaskPool worker thread so UI animations and
 * background next-page prefetching never stall the main thread.
 *
 * Returns a packed Float32Array: `[loadMs, inferMs, numQueries, numClasses, ...dets, ...labels]`.
 */
@Concurrent
function runOnnxRFDETRWorker(
  modelPath: string,
  tensorBuf: ArrayBuffer,
  inSize: number
): Float32Array {
  let options: OnnxSessionOptions | undefined = undefined;
  let inputTensor: OnnxTensor | undefined = undefined;
  let session: OnnxSession | undefined = undefined;
  let result: OnnxResult | undefined = undefined;
  try {
    const startMs: number = Date.now();
    options = new OnnxSessionOptions();
    options.SetOptimizationLevel(OnnxOptimizationLevel.ALL);
    options.SetExecutionMode(OnnxExecutionMode.SEQUENTIAL);
    options.SetIntraOpNumThreads(4);
    options.SetInterOpNumThreads(1);
    options.SetMemoryPatternOptimizationEnabled(true);
    options.SetCPUArenaAllocatorEnabled(true);

    inputTensor = new OnnxTensor(
      tensorBuf,
      [1, 3, inSize, inSize],
      OnnxArkTSType.FLOAT
    );

    session = OnnxEnvironment.CreateSessionFromModelFileWithOptions(modelPath, options);
    const loadMs: number = Date.now() - startMs;

    const inNames: Array<string> = session.GetInputNames();
    const outNames: Array<string> = session.GetOutputNames();
    if (inNames.length === 0 || outNames.length < 2) {
      throw new Error(`Unexpected ONNX I/O: in=${inNames.length} out=${outNames.length}`);
    }

    const inputs: Record<string, OnnxValue> = {};
    inputs[inNames[0]] = inputTensor;

    const inferStartMs: number = Date.now();
    result = session.Run(inputs);
    const inferMs: number = Date.now() - inferStartMs;

    let detsData: Float32Array | undefined = undefined;
    let detsQueries: number = 300;
    let labelsData: Float32Array | undefined = undefined;
    let labelsQueries: number = 300;
    let numClasses: number = 5;

    for (let i: number = 0; i < outNames.length; i += 1) {
      const val: OnnxValue = result.GetValueByName(outNames[i]);
      if (val.GetType() !== OnnxValueType.TENSOR) {
        continue;
      }
      const tensor: OnnxTensor = val as OnnxTensor;
      const tInfo: TensorInfo = tensor.GetInfo();
      const shape: Array<number> = tInfo.GetShape();
      const rawBuf: ArrayBuffer = tensor.GetDataAsArrayBuffer();
      const data: Float32Array = new Float32Array(rawBuf);
      if (shape.length >= 2) {
        const q: number = shape[shape.length - 2];
        const f: number = shape[shape.length - 1];
        if (q >= 50 && f === 4 && detsData === undefined) {
          detsData = data;
          detsQueries = q;
        } else if (q >= 50 && f >= 2 && f !== 4 && labelsData === undefined) {
          labelsData = data;
          labelsQueries = q;
          numClasses = f;
        }
      }
    }

    if (detsData === undefined || labelsData === undefined) {
      throw new Error('Missing dets or labels tensor output');
    }

    const numQueries: number = Math.min(detsQueries, labelsQueries);
    const detsLen: number = Math.min(detsData.length, numQueries * 4);
    const labelsLen: number = Math.min(labelsData.length, numQueries * numClasses);
    const packed: Float32Array = new Float32Array(4 + detsLen + labelsLen);
    packed[0] = loadMs;
    packed[1] = inferMs;
    packed[2] = numQueries;
    packed[3] = numClasses;
    packed.set(detsData.subarray(0, detsLen), 4);
    packed.set(labelsData.subarray(0, labelsLen), 4 + detsLen);
    return packed;
  } finally {
    if (result !== undefined) {
      try {
        result.Close();
      } catch (e) {
        // ignore
      }
    }
    if (session !== undefined) {
      try {
        session.Close();
      } catch (e) {
        // ignore
      }
    }
    if (inputTensor !== undefined) {
      try {
        inputTensor.Close();
      } catch (e) {
        // ignore
      }
    }
    if (options !== undefined) {
      try {
        options.Close();
      } catch (e) {
        // ignore
      }
    }
  }
}

/**
 * On-device manga panel detector backed by `@ohos/onnxruntime` running the exact
 * same `forkger/manga-panel-rfdetr` (RF-DETR-Medium 576x576, Manga109-s) model
 * used on macOS, dynamically quantized to INT8 for fast ARM64 CPU execution.
 *
 * Lookup order for `MangaPanelRFDETR.onnx`:
 * 1. Bundled HAP `rawfile/MangaPanelRFDETR.onnx` (extracted once to `${filesDir}/models/` for file-backed loading)
 * 2. User-provided sandbox `${filesDir}/models/MangaPanelRFDETR.onnx`
 */
class OnnxRFDETRPanelEngine {
  private static envInitialized: boolean = false;
  private static modelPath: string | undefined = undefined;
  private static sessionOptions: OnnxSessionOptions | undefined = undefined;
  private static resolveAttempted: boolean = false;
  private static resolvePromise: Promise<string | undefined> | undefined = undefined;
  private static workerDisabled: boolean = false;
  private static inferenceQueue: Promise<void> = Promise.resolve();

  private static async ensureReady(
    context: common.UIAbilityContext
  ): Promise<string | undefined> {
    if (OnnxRFDETRPanelEngine.modelPath !== undefined) {
      return OnnxRFDETRPanelEngine.modelPath;
    }
    if (OnnxRFDETRPanelEngine.resolveAttempted) {
      return undefined;
    }
    if (OnnxRFDETRPanelEngine.resolvePromise !== undefined) {
      return OnnxRFDETRPanelEngine.resolvePromise;
    }
    OnnxRFDETRPanelEngine.resolvePromise = OnnxRFDETRPanelEngine.initInternal(context);
    try {
      const resolved: string | undefined = await OnnxRFDETRPanelEngine.resolvePromise;
      OnnxRFDETRPanelEngine.modelPath = resolved;
      OnnxRFDETRPanelEngine.resolveAttempted = true;
      return resolved;
    } finally {
      OnnxRFDETRPanelEngine.resolvePromise = undefined;
    }
  }

  private static async resolveModelFilePath(
    context: common.UIAbilityContext
  ): Promise<string | undefined> {
    const modelsDir: string = `${context.filesDir}/models`;
    try {
      if (!fs.accessSync(modelsDir)) {
        fs.mkdirSync(modelsDir, true);
      }
    } catch (dirErr) {
      try {
        fs.mkdirSync(modelsDir, true);
      } catch (mkdirErr) {
        panelErr(`Failed to create models dir: ${AppLog.describe(mkdirErr)}`);
      }
    }

    for (let i: number = 0; i < MODEL_FILENAMES.length; i += 1) {
      const fileName: string = MODEL_FILENAMES[i];
      const dstPath: string = `${modelsDir}/${fileName}`;
      try {
        const rawFd = await context.resourceManager.getRawFd(fileName);
        const expectedSize: number = rawFd.length;
        try {
          await context.resourceManager.closeRawFd(fileName);
        } catch (closeErr) {
          // ignore close error
        }

        let needsCopy: boolean = true;
        try {
          if (fs.accessSync(dstPath)) {
            const st: fs.Stat = fs.statSync(dstPath);
            if (st.size === expectedSize && expectedSize > 0) {
              needsCopy = false;
            }
          }
        } catch (statErr) {
          needsCopy = true;
        }

        if (needsCopy) {
          panelLog(`Extracting ${fileName} (${expectedSize} bytes) to sandbox...`);
          const rawBytes: Uint8Array = await context.resourceManager.getRawFileContent(fileName);
          const file: fs.File = fs.openSync(
            dstPath,
            fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY
          );
          try {
            const buf: ArrayBuffer = rawBytes.buffer.slice(
              rawBytes.byteOffset,
              rawBytes.byteOffset + rawBytes.byteLength
            );
            fs.writeSync(file.fd, buf);
          } finally {
            fs.closeSync(file);
          }
        }
        return dstPath;
      } catch (rawErr) {
        // Not bundled in rawfile; check if user placed one directly in sandbox.
        try {
          if (fs.accessSync(dstPath)) {
            return dstPath;
          }
        } catch (sandboxErr) {
          // continue
        }
      }
    }
    return undefined;
  }

  private static async initInternal(
    context: common.UIAbilityContext
  ): Promise<string | undefined> {
    const modelPath: string | undefined =
      await OnnxRFDETRPanelEngine.resolveModelFilePath(context);
    if (modelPath === undefined) {
      panelLog('No ONNX RF-DETR model found; using CV fallback');
      return undefined;
    }

    try {
      if (!OnnxRFDETRPanelEngine.envInitialized) {
        OnnxEnvironment.InitEnvironmentWithLogLevel(OnnxLoggingLevel.WARNING);
        OnnxRFDETRPanelEngine.envInitialized = true;
        panelLog(`ONNX Runtime initialized, version=${OnnxEnvironment.GetVersion()}`);
      }

      // `new OnnxSessionOptions()` is shared_ptr-owned by its JS wrapper (GC-safe),
      // unlike `CreateSessionFromModelFileWithOptions` which has an upstream GC bug in
      // `@ohos/onnxruntime@1.0.0` (`CreateExternal<OnnxSession>` frees the C++ session on GC).
      if (OnnxRFDETRPanelEngine.sessionOptions === undefined) {
        const options: OnnxSessionOptions = new OnnxSessionOptions();
        options.SetOptimizationLevel(OnnxOptimizationLevel.ALL);
        options.SetExecutionMode(OnnxExecutionMode.SEQUENTIAL);
        options.SetIntraOpNumThreads(4);
        options.SetInterOpNumThreads(1);
        options.SetMemoryPatternOptimizationEnabled(true);
        options.SetCPUArenaAllocatorEnabled(true);
        OnnxRFDETRPanelEngine.sessionOptions = options;
      }

      return modelPath;
    } catch (error) {
      panelErr(`ONNX RF-DETR init failed: ${AppLog.describe(error)}`);
      return undefined;
    }
  }

  static async detect(
    context: common.UIAbilityContext,
    imageBuffer: ArrayBuffer
  ): Promise<Array<PanelRect> | undefined> {
    const modelPath: string | undefined =
      await OnnxRFDETRPanelEngine.ensureReady(context);
    const options: OnnxSessionOptions | undefined = OnnxRFDETRPanelEngine.sessionOptions;
    if (modelPath === undefined || options === undefined) {
      return undefined;
    }

    const inSize: number = RFDETR_INPUT_SIZE;
    let source: image.ImageSource | undefined = undefined;
    let resizedPm: image.PixelMap | undefined = undefined;
    let tensorData: Float32Array | undefined = undefined;

    try {
      source = image.createImageSource(imageBuffer);
      // Direct stretch resize to 576x576 RGB (matches macOS VNCoreMLRequest .scaleFill).
      resizedPm = await source.createPixelMap({
        editable: false,
        desiredPixelFormat: image.PixelMapFormat.RGBA_8888,
        desiredSize: { width: inSize, height: inSize }
      });
      const pixelCount: number = inSize * inSize;
      const rgbaBuf: ArrayBuffer = new ArrayBuffer(pixelCount * 4);
      await resizedPm.readPixelsToBuffer(rgbaBuf);
      const rgba: Uint8Array = new Uint8Array(rgbaBuf);
      tensorData = OnnxRFDETRPanelEngine.buildImageNetNCHW(rgba, pixelCount);
    } catch (imgErr) {
      panelErr(`ONNX RF-DETR preprocess error: ${AppLog.describe(imgErr)}`);
      return undefined;
    } finally {
      if (resizedPm !== undefined) {
        resizedPm.release().catch(() => {});
      }
      if (source !== undefined) {
        await source.release();
      }
    }

    const inputBuf: ArrayBuffer = tensorData.buffer as ArrayBuffer;
    return OnnxRFDETRPanelEngine.enqueueInference(
      (): Promise<Array<PanelRect> | undefined> =>
        OnnxRFDETRPanelEngine.runSerialized(modelPath, options, inputBuf, inSize)
    );
  }

  private static enqueueInference<T>(task: () => Promise<T>): Promise<T> {
    const prev: Promise<void> = OnnxRFDETRPanelEngine.inferenceQueue;
    let release: () => void = (): void => {};
    OnnxRFDETRPanelEngine.inferenceQueue = new Promise<void>((resolve: () => void) => {
      release = resolve;
    });
    return prev.then((): Promise<T> => task()).finally((): void => {
      release();
    });
  }

  private static async runSerialized(
    modelPath: string,
    options: OnnxSessionOptions,
    tensorBuf: ArrayBuffer,
    inSize: number
  ): Promise<Array<PanelRect> | undefined> {
    // Prefer TaskPool worker execution so UI animations and background prefetching
    // never block the main thread; fall back to main thread if worker fails.
    if (!OnnxRFDETRPanelEngine.workerDisabled) {
      try {
        const startMs: number = Date.now();
        const workerBuf: ArrayBuffer = tensorBuf.slice(0);
        const packed: Float32Array = await taskpool.execute(
          runOnnxRFDETRWorker,
          modelPath,
          workerBuf,
          inSize
        ) as Float32Array;
        if (packed.length >= 4) {
          const loadMs: number = Math.round(packed[0]);
          const inferMs: number = Math.round(packed[1]);
          const numQueries: number = Math.round(packed[2]);
          const numClasses: number = Math.round(packed[3]);
          const detsLen: number = numQueries * 4;
          const dets: Float32Array = packed.subarray(4, 4 + detsLen);
          const labels: Float32Array = packed.subarray(4 + detsLen);
          const parsedOutputs: Array<OnnxOutputData> = [
            new OnnxOutputData([1, numQueries, 4], dets),
            new OnnxOutputData([1, numQueries, numClasses], labels)
          ];
          const panels: Array<PanelRect> =
            OnnxRFDETRPanelEngine.decodeRFDETR(parsedOutputs, inSize);
          const totalMs: number = Date.now() - startMs;
          panelLog(
            `RF-DETR detected ${panels.length} panels in ${totalMs}ms (load ${loadMs}ms + infer ${inferMs}ms, worker CPU)`
          );
          return panels;
        }
      } catch (workerErr) {
        OnnxRFDETRPanelEngine.workerDisabled = true;
        panelErr(`ONNX TaskPool worker unavailable, falling back to main thread: ${AppLog.describe(workerErr)}`);
      }
    }

    return OnnxRFDETRPanelEngine.runOnMainThread(modelPath, options, tensorBuf, inSize);
  }

  private static runOnMainThread(
    modelPath: string,
    options: OnnxSessionOptions,
    tensorBuf: ArrayBuffer,
    inSize: number
  ): Array<PanelRect> | undefined {
    // Run CreateSession -> Run -> decode -> Close synchronously with zero awaits in
    // between so ArkTS GC cannot fire `SafeGCFunc<OnnxSession>` / `SafeGCFunc<OnnxResult>`
    // while either native object is still in use.
    let inputTensor: OnnxTensor | undefined = undefined;
    let session: OnnxSession | undefined = undefined;
    let result: OnnxResult | undefined = undefined;
    try {
      const startMs: number = Date.now();
      inputTensor = new OnnxTensor(
        tensorBuf,
        [1, 3, inSize, inSize],
        OnnxArkTSType.FLOAT
      );

      session = OnnxEnvironment.CreateSessionFromModelFileWithOptions(modelPath, options);
      const loadMs: number = Date.now() - startMs;

      const inNames: Array<string> = session.GetInputNames();
      const outNames: Array<string> = session.GetOutputNames();
      if (inNames.length === 0 || outNames.length < 2) {
        panelErr(`Unexpected ONNX I/O: inputs=${inNames.join(',')} outputs=${outNames.join(',')}`);
        return undefined;
      }

      const inputs: Record<string, OnnxValue> = {};
      inputs[inNames[0]] = inputTensor;

      const inferStartMs: number = Date.now();
      result = session.Run(inputs);
      const parsedOutputs: Array<OnnxOutputData> = [];
      for (let i: number = 0; i < outNames.length; i += 1) {
        const name: string = outNames[i];
        const val: OnnxValue = result.GetValueByName(name);
        if (val.GetType() !== OnnxValueType.TENSOR) {
          continue;
        }
        // Output tensors are owned and deleted by `result.Close()`; do not close individually.
        const tensor: OnnxTensor = val as OnnxTensor;
        const tInfo: TensorInfo = tensor.GetInfo();
        const shape: Array<number> = tInfo.GetShape();
        const rawBuf: ArrayBuffer = tensor.GetDataAsArrayBuffer();
        const data: Float32Array = OnnxRFDETRPanelEngine.readAsFloat32(
          rawBuf,
          tInfo.arktsElementType
        );
        parsedOutputs.push(new OnnxOutputData(shape, data));
      }

      if (parsedOutputs.length < 2) {
        panelErr(`RF-DETR ONNX returned ${parsedOutputs.length} tensor outputs`);
        return undefined;
      }

      const panels: Array<PanelRect> =
        OnnxRFDETRPanelEngine.decodeRFDETR(parsedOutputs, inSize);
      const inferMs: number = Date.now() - inferStartMs;
      const totalMs: number = Date.now() - startMs;
      panelLog(
        `RF-DETR detected ${panels.length} panels in ${totalMs}ms (load ${loadMs}ms + infer ${inferMs}ms, ONNX CPU)`
      );
      return panels;
    } catch (error) {
      panelErr(`ONNX RF-DETR inference error: ${AppLog.describe(error)}`);
      return undefined;
    } finally {
      if (result !== undefined) {
        try {
          result.Close();
        } catch (closeErr) {
          // ignore
        }
      }
      if (session !== undefined) {
        try {
          session.Close();
        } catch (closeErr) {
          // ignore
        }
      }
      if (inputTensor !== undefined) {
        try {
          inputTensor.Close();
        } catch (closeErr) {
          // ignore
        }
      }
    }
  }

  private static buildImageNetNCHW(rgba: Uint8Array, pixelCount: number): Float32Array {
    const tensorData: Float32Array = new Float32Array(3 * pixelCount);
    const inv255: number = 1.0 / 255.0;
    const gOffset: number = pixelCount;
    const bOffset: number = pixelCount * 2;
    for (let i: number = 0; i < pixelCount; i += 1) {
      const src: number = i * 4;
      tensorData[i] = (rgba[src] * inv255 - IMAGENET_MEAN_R) / IMAGENET_STD_R;
      tensorData[gOffset + i] = (rgba[src + 1] * inv255 - IMAGENET_MEAN_G) / IMAGENET_STD_G;
      tensorData[bOffset + i] = (rgba[src + 2] * inv255 - IMAGENET_MEAN_B) / IMAGENET_STD_B;
    }
    return tensorData;
  }

  private static readAsFloat32(
    rawBuf: ArrayBuffer,
    elemType: OnnxArkTSType
  ): Float32Array {
    if (elemType === OnnxArkTSType.FLOAT16) {
      const u16: Uint16Array = new Uint16Array(rawBuf);
      const out: Float32Array = new Float32Array(u16.length);
      for (let i: number = 0; i < u16.length; i += 1) {
        out[i] = float16ToFloat32(u16[i]);
      }
      return out;
    }
    return new Float32Array(rawBuf);
  }

  /**
   * Decodes `forkger/manga-panel-rfdetr` outputs (identical to macOS `CoreMLPanelEngine`):
   * - `dets`: `[1, 300, 4]` normalized `(cx, cy, w, h)`
   * - `labels`: `[1, 300, 5]` logits with sigmoid, class `1 = panel` (`2 = text`, `3 = body`)
   */
  private static decodeRFDETR(
    outputs: Array<OnnxOutputData>,
    inputSize: number
  ): Array<PanelRect> {
    let detsOut: OnnxOutputData | undefined = undefined;
    let labelsOut: OnnxOutputData | undefined = undefined;
    for (let i: number = 0; i < outputs.length; i += 1) {
      const out: OnnxOutputData = outputs[i];
      const shape: Array<number> = out.shape;
      if (shape.length < 2) {
        continue;
      }
      const queries: number = shape[shape.length - 2];
      const feat: number = shape[shape.length - 1];
      if (queries >= 50 && feat === 4 && detsOut === undefined) {
        detsOut = out;
      } else if (queries >= 50 && feat >= 2 && feat !== 4 && labelsOut === undefined) {
        labelsOut = out;
      }
    }
    if (detsOut === undefined || labelsOut === undefined) {
      detsOut = outputs[0];
      labelsOut = outputs[1];
    }

    const dShape: Array<number> = detsOut.shape;
    const lShape: Array<number> = labelsOut.shape;
    const numQueries: number = Math.min(
      dShape.length >= 2 ? dShape[dShape.length - 2] : 300,
      lShape.length >= 2 ? lShape[lShape.length - 2] : 300
    );
    const numClasses: number = lShape.length >= 1 ? lShape[lShape.length - 1] : 5;
    const panelClassIdx: number = numClasses >= 5 ? 1 : 0;

    const dets: Float32Array = detsOut.data;
    const labels: Float32Array = labelsOut.data;

    const extract = (threshold: number): Array<ScoredBox> => {
      const kept: Array<ScoredBox> = [];
      for (let q: number = 0; q < numQueries; q += 1) {
        const labelOffset: number = q * numClasses + panelClassIdx;
        if (labelOffset >= labels.length) {
          break;
        }
        const score: number = sigmoid(labels[labelOffset]);
        if (score < threshold) {
          continue;
        }
        const boxOffset: number = q * 4;
        if (boxOffset + 3 >= dets.length) {
          break;
        }
        let cx: number = dets[boxOffset];
        let cy: number = dets[boxOffset + 1];
        let w: number = dets[boxOffset + 2];
        let h: number = dets[boxOffset + 3];
        if (Math.max(cx, cy, w, h) > 2.0) {
          cx /= inputSize;
          cy /= inputSize;
          w /= inputSize;
          h /= inputSize;
        }
        if (w < 0.055 || h < 0.055 || w * h < 0.012) {
          continue;
        }
        const rect: PanelRect = new PanelRect(cx - w * 0.5, cy - h * 0.5, w, h);
        kept.push(new ScoredBox(rect, score));
      }
      return kept;
    };

    let candidates: Array<ScoredBox> = extract(0.42);
    if (candidates.length < 2) {
      candidates = extract(0.28);
    }
    return applyNMS(candidates, 0.60);
  }
}

function applyNMS(boxes: Array<ScoredBox>, iouThreshold: number): Array<PanelRect> {
  const sorted: Array<ScoredBox> = boxes.slice().sort(
    (a: ScoredBox, b: ScoredBox): number => b.score - a.score
  );
  const kept: Array<PanelRect> = [];
  for (let i: number = 0; i < sorted.length; i += 1) {
    const cand: PanelRect = sorted[i].rect;
    let suppressed: boolean = false;
    for (let j: number = 0; j < kept.length; j += 1) {
      if (cand.iou(kept[j]) > iouThreshold) {
        suppressed = true;
        break;
      }
    }
    if (!suppressed) {
      kept.push(cand);
    }
  }
  return kept;
}

/**
 * Pure-ArkTS computer vision fallback (Valley XY-Cut + 4-connected CCL).
 * Works immediately with zero external models.
 */
async function detectPanelsCV(imageBuffer: ArrayBuffer): Promise<Array<PanelRect>> {
  const source: image.ImageSource = image.createImageSource(imageBuffer);
  let workPm: image.PixelMap | undefined = undefined;
  try {
    const info: image.ImageInfo = await source.getImageInfo();
    const srcW: number = info.size.width;
    const srcH: number = info.size.height;
    if (srcW <= 0 || srcH <= 0) {
      return [PanelRect.fullPage()];
    }
    const maxDim: number = 420;
    const scale: number = Math.min(1, maxDim / Math.max(srcW, srcH));
    const w: number = Math.max(32, Math.round(srcW * scale));
    const h: number = Math.max(32, Math.round(srcH * scale));

    workPm = await source.createPixelMap({
      editable: false,
      desiredPixelFormat: image.PixelMapFormat.RGBA_8888,
      desiredSize: { width: w, height: h }
    });
    const rgbaBuf: ArrayBuffer = new ArrayBuffer(w * h * 4);
    await workPm.readPixelsToBuffer(rgbaBuf);
    const rgba: Uint8Array = new Uint8Array(rgbaBuf);

    const gray: Uint8Array = new Uint8Array(w * h);
    for (let i: number = 0; i < w * h; i += 1) {
      const p: number = i * 4;
      gray[i] = Math.round(0.299 * rgba[p] + 0.587 * rgba[p + 1] + 0.114 * rgba[p + 2]);
    }

    // Estimate gutter polarity from page borders.
    let borderSum: number = 0;
    let borderCount: number = 0;
    for (let x: number = 0; x < w; x += 1) {
      borderSum += gray[x] + gray[(h - 1) * w + x];
      borderCount += 2;
    }
    for (let y: number = 1; y < h - 1; y += 1) {
      borderSum += gray[y * w] + gray[y * w + (w - 1)];
      borderCount += 2;
    }
    const avgBorder: number = borderCount > 0 ? borderSum / borderCount : 255;
    const isDarkGutter: boolean = avgBorder < 80;

    // Build foreground mask (1 = ink/panel content, 0 = gutter).
    const fg: Uint8Array = new Uint8Array(w * h);
    if (isDarkGutter) {
      for (let i: number = 0; i < w * h; i += 1) {
        fg[i] = gray[i] > 42 ? 1 : 0;
      }
    } else {
      for (let i: number = 0; i < w * h; i += 1) {
        fg[i] = gray[i] < 232 ? 1 : 0;
      }
    }

    // Trim outer page margins.
    const rootBox: IntBox = trimBox(fg, w, h, new IntBox(0, 0, w, h));
    if (rootBox.x1 - rootBox.x0 < w * 0.15 || rootBox.y1 - rootBox.y0 < h * 0.15) {
      return [PanelRect.fullPage()];
    }

    // 1. Recursive Valley XY-Cut
    const xyBoxes: Array<IntBox> = [];
    recursiveXYCut(fg, w, h, rootBox, 0, xyBoxes);

    let panels: Array<PanelRect> = [];
    for (let i: number = 0; i < xyBoxes.length; i += 1) {
      const b: IntBox = xyBoxes[i];
      const rect: PanelRect = new PanelRect(
        b.x0 / w,
        b.y0 / h,
        (b.x1 - b.x0) / w,
        (b.y1 - b.y0) / h
      );
      if (rect.width >= 0.08 && rect.height >= 0.06 && rect.area >= 0.015) {
        panels.push(rect);
      }
    }

    // 2. Fallback to 4-connected component labeling if XY-Cut found < 2 panels.
    if (panels.length < 2) {
      const cclPanels: Array<PanelRect> = detectPanelsCCL(fg, w, h);
      if (cclPanels.length >= 2) {
        panels = cclPanels;
      }
    }

    if (panels.length === 0) {
      return [PanelRect.fullPage()];
    }
    return panels;
  } catch (error) {
    return [PanelRect.fullPage()];
  } finally {
    if (workPm !== undefined) {
      workPm.release().catch(() => {});
    }
    await source.release();
  }
}

function trimBox(fg: Uint8Array, imgW: number, imgH: number, box: IntBox): IntBox {
  let x0: number = box.x0;
  let y0: number = box.y0;
  let x1: number = box.x1;
  let y1: number = box.y1;
  const minRowInk: number = Math.max(2, Math.floor((x1 - x0) * 0.015));
  const minColInk: number = Math.max(2, Math.floor((y1 - y0) * 0.015));

  while (y0 < y1 - 1) {
    let count: number = 0;
    const rowOff: number = y0 * imgW;
    for (let x: number = x0; x < x1; x += 1) {
      count += fg[rowOff + x];
    }
    if (count >= minRowInk) {
      break;
    }
    y0 += 1;
  }
  while (y1 > y0 + 1) {
    let count: number = 0;
    const rowOff: number = (y1 - 1) * imgW;
    for (let x: number = x0; x < x1; x += 1) {
      count += fg[rowOff + x];
    }
    if (count >= minRowInk) {
      break;
    }
    y1 -= 1;
  }
  while (x0 < x1 - 1) {
    let count: number = 0;
    for (let y: number = y0; y < y1; y += 1) {
      count += fg[y * imgW + x0];
    }
    if (count >= minColInk) {
      break;
    }
    x0 += 1;
  }
  while (x1 > x0 + 1) {
    let count: number = 0;
    for (let y: number = y0; y < y1; y += 1) {
      count += fg[y * imgW + (x1 - 1)];
    }
    if (count >= minColInk) {
      break;
    }
    x1 -= 1;
  }
  return new IntBox(x0, y0, x1, y1);
}

function findProjectionSegments(
  profile: Int32Array,
  threshold: number,
  minGap: number,
  minSeg: number
): Array<ValleySegment> {
  const n: number = profile.length;
  const gaps: Array<ValleySegment> = [];
  let inGap: boolean = false;
  let gapStart: number = 0;
  for (let i: number = 0; i < n; i += 1) {
    const isGutter: boolean = profile[i] <= threshold;
    if (isGutter && !inGap) {
      inGap = true;
      gapStart = i;
    } else if (!isGutter && inGap) {
      inGap = false;
      if (i - gapStart >= minGap) {
        gaps.push(new ValleySegment(gapStart, i));
      }
    }
  }
  if (gaps.length === 0) {
    return [];
  }
  const segs: Array<ValleySegment> = [];
  let cursor: number = 0;
  for (let i: number = 0; i < gaps.length; i += 1) {
    const g: ValleySegment = gaps[i];
    if (g.start - cursor >= minSeg) {
      segs.push(new ValleySegment(cursor, g.start));
    }
    cursor = g.end;
  }
  if (n - cursor >= minSeg) {
    segs.push(new ValleySegment(cursor, n));
  }
  return segs.length >= 2 ? segs : [];
}

function recursiveXYCut(
  fg: Uint8Array,
  imgW: number,
  imgH: number,
  rawBox: IntBox,
  depth: number,
  out: Array<IntBox>
): void {
  const box: IntBox = trimBox(fg, imgW, imgH, rawBox);
  const bw: number = box.x1 - box.x0;
  const bh: number = box.y1 - box.y0;
  if (depth >= 6 || bw < imgW * 0.14 || bh < imgH * 0.10) {
    out.push(box);
    return;
  }

  const rowProf: Int32Array = new Int32Array(bh);
  const colProf: Int32Array = new Int32Array(bw);
  for (let y: number = box.y0; y < box.y1; y += 1) {
    const rowOff: number = y * imgW;
    let rSum: number = 0;
    for (let x: number = box.x0; x < box.x1; x += 1) {
      const v: number = fg[rowOff + x];
      rSum += v;
      colProf[x - box.x0] += v;
    }
    rowProf[y - box.y0] = rSum;
  }

  const minGapY: number = Math.max(3, Math.floor(imgH * 0.008));
  const minGapX: number = Math.max(3, Math.floor(imgW * 0.008));
  const minSegY: number = Math.max(16, Math.floor(imgH * 0.07));
  const minSegX: number = Math.max(16, Math.floor(imgW * 0.09));

  // Try horizontal splits first (strict gutter <= 2% ink, then relaxed <= 4%).
  let hSegs: Array<ValleySegment> =
    findProjectionSegments(rowProf, Math.floor(bw * 0.02), minGapY, minSegY);
  if (hSegs.length < 2) {
    hSegs = findProjectionSegments(rowProf, Math.floor(bw * 0.045), minGapY, minSegY);
  }
  if (hSegs.length >= 2) {
    for (let i: number = 0; i < hSegs.length; i += 1) {
      const seg: ValleySegment = hSegs[i];
      recursiveXYCut(
        fg,
        imgW,
        imgH,
        new IntBox(box.x0, box.y0 + seg.start, box.x1, box.y0 + seg.end),
        depth + 1,
        out
      );
    }
    return;
  }

  // Try vertical splits next.
  let vSegs: Array<ValleySegment> =
    findProjectionSegments(colProf, Math.floor(bh * 0.02), minGapX, minSegX);
  if (vSegs.length < 2) {
    vSegs = findProjectionSegments(colProf, Math.floor(bh * 0.045), minGapX, minSegX);
  }
  if (vSegs.length >= 2) {
    for (let i: number = 0; i < vSegs.length; i += 1) {
      const seg: ValleySegment = vSegs[i];
      recursiveXYCut(
        fg,
        imgW,
        imgH,
        new IntBox(box.x0 + seg.start, box.y0, box.x0 + seg.end, box.y1),
        depth + 1,
        out
      );
    }
    return;
  }

  out.push(box);
}

function detectPanelsCCL(fg: Uint8Array, w: number, h: number): Array<PanelRect> {
  const visited: Uint8Array = new Uint8Array(w * h);
  const queue: Int32Array = new Int32Array(w * h);
  const rects: Array<PanelRect> = [];

  for (let y: number = 0; y < h; y += 1) {
    for (let x: number = 0; x < w; x += 1) {
      const startIdx: number = y * w + x;
      if (fg[startIdx] === 0 || visited[startIdx] !== 0) {
        continue;
      }
      let head: number = 0;
      let tail: number = 0;
      queue[tail++] = startIdx;
      visited[startIdx] = 1;
      let minX: number = x;
      let maxX: number = x;
      let minY: number = y;
      let maxY: number = y;

      while (head < tail) {
        const cur: number = queue[head++];
        const cy: number = Math.floor(cur / w);
        const cx: number = cur - cy * w;
        if (cx < minX) {
          minX = cx;
        }
        if (cx > maxX) {
          maxX = cx;
        }
        if (cy < minY) {
          minY = cy;
        }
        if (cy > maxY) {
          maxY = cy;
        }

        if (cx > 0) {
          const ni: number = cur - 1;
          if (fg[ni] !== 0 && visited[ni] === 0) {
            visited[ni] = 1;
            queue[tail++] = ni;
          }
        }
        if (cx + 1 < w) {
          const ni: number = cur + 1;
          if (fg[ni] !== 0 && visited[ni] === 0) {
            visited[ni] = 1;
            queue[tail++] = ni;
          }
        }
        if (cy > 0) {
          const ni: number = cur - w;
          if (fg[ni] !== 0 && visited[ni] === 0) {
            visited[ni] = 1;
            queue[tail++] = ni;
          }
        }
        if (cy + 1 < h) {
          const ni: number = cur + w;
          if (fg[ni] !== 0 && visited[ni] === 0) {
            visited[ni] = 1;
            queue[tail++] = ni;
          }
        }
      }

      const rect: PanelRect = new PanelRect(
        minX / w,
        minY / h,
        (maxX - minX + 1) / w,
        (maxY - minY + 1) / h
      );
      if (rect.width >= 0.10 && rect.height >= 0.08 && rect.area >= 0.02 && rect.area <= 0.92) {
        rects.push(rect);
      }
    }
  }
  return rects;
}

/**
 * MAGI DAG topological reading-order sort (`ragavsachdeva/magi`).
 *
 * Splits landscape two-page spreads first, then builds a pairwise precedence
 * DAG on 5%-eroded boxes, breaks any cycles by removing the heaviest edge, and
 * finishes with Kahn's topological sort using `(midY, -midX)` tie-breaking.
 */
export function sortPanelsMAGI(
  panels: Array<PanelRect>,
  isRTL: boolean,
  pageAspect: number = 0.7
): Array<PanelRect> {
  if (panels.length <= 1) {
    return panels.slice();
  }

  // Landscape two-page spread: sort each half page separately.
  if (pageAspect > 1.15) {
    const rightHalf: Array<PanelRect> = [];
    const leftHalf: Array<PanelRect> = [];
    for (let i: number = 0; i < panels.length; i += 1) {
      const p: PanelRect = panels[i];
      if (p.midX >= 0.5) {
        rightHalf.push(p);
      } else {
        leftHalf.push(p);
      }
    }
    if (rightHalf.length > 0 && leftHalf.length > 0) {
      const firstHalf: Array<PanelRect> =
        sortSinglePageMAGI(isRTL ? rightHalf : leftHalf, isRTL);
      const secondHalf: Array<PanelRect> =
        sortSinglePageMAGI(isRTL ? leftHalf : rightHalf, isRTL);
      const combined: Array<PanelRect> = [];
      for (let i: number = 0; i < firstHalf.length; i += 1) {
        combined.push(firstHalf[i]);
      }
      for (let i: number = 0; i < secondHalf.length; i += 1) {
        combined.push(secondHalf[i]);
      }
      return combined;
    }
  }

  return sortSinglePageMAGI(panels, isRTL);
}

function sortSinglePageMAGI(panels: Array<PanelRect>, isRTL: boolean): Array<PanelRect> {
  const n: number = panels.length;
  if (n <= 1) {
    return panels.slice();
  }

  // Erode by 5% and mirror X when LTR so identical RTL precedence rules apply.
  const work: Array<PanelRect> = [];
  for (let i: number = 0; i < n; i += 1) {
    const eroded: PanelRect = panels[i].eroded(0.05);
    if (isRTL) {
      work.push(eroded);
    } else {
      work.push(new PanelRect(1 - eroded.x2, eroded.y, eroded.width, eroded.height));
    }
  }

  const edges: Array<DirectedEdge> = [];
  for (let i: number = 0; i < n; i += 1) {
    for (let j: number = i + 1; j < n; j += 1) {
      let a: PanelRect = work[i];
      let b: PanelRect = work[j];
      for (let shrink: number = 0; shrink < 6; shrink += 1) {
        const overlapsX: boolean = Math.min(a.x2, b.x2) > Math.max(a.x, b.x);
        const overlapsY: boolean = Math.min(a.y2, b.y2) > Math.max(a.y, b.y);
        if (!overlapsX || !overlapsY) {
          break;
        }
        a = a.eroded(0.12);
        b = b.eroded(0.12);
      }

      const aAboveB: boolean = a.y2 <= b.y;
      const bAboveA: boolean = b.y2 <= a.y;
      const aBelowB: boolean = bAboveA;
      const bBelowA: boolean = aAboveB;
      const aRightOfB: boolean = a.x >= b.x2;
      const bRightOfA: boolean = b.x >= a.x2;
      const aLeftOfB: boolean = bRightOfA;
      const bLeftOfA: boolean = aRightOfB;

      let from: number = i;
      let to: number = j;
      if (aAboveB && !aLeftOfB) {
        from = i;
        to = j;
      } else if (bAboveA && !bLeftOfA) {
        from = j;
        to = i;
      } else if (aRightOfB && !aBelowB) {
        from = i;
        to = j;
      } else if (bRightOfA && !bBelowA) {
        from = j;
        to = i;
      } else if (Math.abs(work[i].midY - work[j].midY) > 0.05) {
        if (work[i].midY < work[j].midY) {
          from = i;
          to = j;
        } else {
          from = j;
          to = i;
        }
      } else {
        if (work[i].midX >= work[j].midX) {
          from = i;
          to = j;
        } else {
          from = j;
          to = i;
        }
      }

      const dx: number = work[from].midX - work[to].midX;
      const dy: number = work[from].midY - work[to].midY;
      const weight: number = Math.sqrt(dx * dx + dy * dy);
      edges.push(new DirectedEdge(from, to, weight));
    }
  }

  // Break any directed cycles by removing the maximum-weight edge in the cycle.
  const activeEdges: Array<DirectedEdge> = breakCycles(n, edges);

  // Build adjacency and in-degree for Kahn's topological sort.
  const adj: Array<Array<number>> = [];
  const inDegree: Int32Array = new Int32Array(n);
  for (let i: number = 0; i < n; i += 1) {
    adj.push([]);
  }
  for (let i: number = 0; i < activeEdges.length; i += 1) {
    const e: DirectedEdge = activeEdges[i];
    adj[e.from].push(e.to);
    inDegree[e.to] += 1;
  }

  const ready: Array<number> = [];
  for (let i: number = 0; i < n; i += 1) {
    if (inDegree[i] === 0) {
      ready.push(i);
    }
  }

  const orderedIndices: Array<number> = [];
  while (ready.length > 0) {
    ready.sort((ia: number, ib: number): number => {
      const ra: PanelRect = work[ia];
      const rb: PanelRect = work[ib];
      if (Math.abs(ra.midY - rb.midY) > 0.03) {
        return ra.midY - rb.midY;
      }
      return rb.midX - ra.midX;
    });
    const cur: number = ready.shift() as number;
    orderedIndices.push(cur);
    const neighbors: Array<number> = adj[cur];
    for (let k: number = 0; k < neighbors.length; k += 1) {
      const nxt: number = neighbors[k];
      inDegree[nxt] -= 1;
      if (inDegree[nxt] === 0) {
        ready.push(nxt);
      }
    }
  }

  // Append any remaining nodes (defensive guard).
  if (orderedIndices.length < n) {
    const seen: Set<number> = new Set<number>(orderedIndices);
    const remaining: Array<IndexedRect> = [];
    for (let i: number = 0; i < n; i += 1) {
      if (!seen.has(i)) {
        remaining.push(new IndexedRect(i, work[i]));
      }
    }
    remaining.sort((a: IndexedRect, b: IndexedRect): number => {
      if (Math.abs(a.rect.midY - b.rect.midY) > 0.03) {
        return a.rect.midY - b.rect.midY;
      }
      return b.rect.midX - a.rect.midX;
    });
    for (let i: number = 0; i < remaining.length; i += 1) {
      orderedIndices.push(remaining[i].index);
    }
  }

  const result: Array<PanelRect> = [];
  for (let i: number = 0; i < orderedIndices.length; i += 1) {
    result.push(panels[orderedIndices[i]]);
  }
  return result;
}

function breakCycles(n: number, initialEdges: Array<DirectedEdge>): Array<DirectedEdge> {
  const edges: Array<DirectedEdge> = initialEdges.slice();
  for (let iter: number = 0; iter < edges.length; iter += 1) {
    const cycleEdgeIndices: Array<number> | undefined = findCycleEdgeIndices(n, edges);
    if (cycleEdgeIndices === undefined || cycleEdgeIndices.length === 0) {
      break;
    }
    let heaviestIdx: number = cycleEdgeIndices[0];
    let heaviestWeight: number = edges[heaviestIdx].weight;
    for (let i: number = 1; i < cycleEdgeIndices.length; i += 1) {
      const edgeIdx: number = cycleEdgeIndices[i];
      if (edges[edgeIdx].weight > heaviestWeight) {
        heaviestWeight = edges[edgeIdx].weight;
        heaviestIdx = edgeIdx;
      }
    }
    edges.splice(heaviestIdx, 1);
  }
  return edges;
}

function findCycleEdgeIndices(
  n: number,
  edges: Array<DirectedEdge>
): Array<number> | undefined {
  const outEdges: Array<Array<number>> = [];
  for (let i: number = 0; i < n; i += 1) {
    outEdges.push([]);
  }
  for (let i: number = 0; i < edges.length; i += 1) {
    outEdges[edges[i].from].push(i);
  }

  // 0 = unvisited, 1 = on stack, 2 = done
  const state: Int8Array = new Int8Array(n);
  const parentEdge: Int32Array = new Int32Array(n);
  parentEdge.fill(-1);

  const dfs = (u: number): Array<number> | undefined => {
    state[u] = 1;
    const list: Array<number> = outEdges[u];
    for (let i: number = 0; i < list.length; i += 1) {
      const edgeIdx: number = list[i];
      const v: number = edges[edgeIdx].to;
      if (state[v] === 1) {
        const cycle: Array<number> = [edgeIdx];
        let cur: number = u;
        while (cur !== v && parentEdge[cur] !== -1) {
          const pe: number = parentEdge[cur];
          cycle.push(pe);
          cur = edges[pe].from;
        }
        return cycle;
      }
      if (state[v] === 0) {
        parentEdge[v] = edgeIdx;
        const found: Array<number> | undefined = dfs(v);
        if (found !== undefined) {
          return found;
        }
      }
    }
    state[u] = 2;
    return undefined;
  };

  for (let i: number = 0; i < n; i += 1) {
    if (state[i] === 0) {
      const found: Array<number> | undefined = dfs(i);
      if (found !== undefined) {
        return found;
      }
    }
  }
  return undefined;
}

/**
 * In-memory LRU cache of detected panels per archive page and reading direction.
 */
export class MangaPanelCache {
  private static readonly MAX_ENTRIES: number = 40;
  private static cache: Map<string, PanelDetectionResult> =
    new Map<string, PanelDetectionResult>();
  private static inFlight: Map<string, Promise<PanelDetectionResult>> =
    new Map<string, Promise<PanelDetectionResult>>();
  private static order: Array<string> = [];

  private static cacheKey(archiveId: string, pageNumber: number, isRTL: boolean): string {
    return `${archiveId}#${pageNumber}#${isRTL ? 'rtl' : 'ltr'}`;
  }

  static hasCached(archiveId: string, pageNumber: number, isRTL: boolean): boolean {
    const key: string = MangaPanelCache.cacheKey(archiveId, pageNumber, isRTL);
    return MangaPanelCache.cache.has(key) || MangaPanelCache.inFlight.has(key);
  }

  static async detectPanels(
    context: common.UIAbilityContext,
    archiveId: string,
    pageNumber: number,
    imageBuffer: ArrayBuffer,
    pageAspect: number,
    isRTL: boolean
  ): Promise<PanelDetectionResult> {
    const key: string = MangaPanelCache.cacheKey(archiveId, pageNumber, isRTL);
    const existing: PanelDetectionResult | undefined = MangaPanelCache.cache.get(key);
    if (existing !== undefined) {
      return existing;
    }
    const pending: Promise<PanelDetectionResult> | undefined = MangaPanelCache.inFlight.get(key);
    if (pending !== undefined) {
      return pending;
    }

    const task: Promise<PanelDetectionResult> = (async (): Promise<PanelDetectionResult> => {
      try {
        const aiPanels: Array<PanelRect> | undefined =
          await OnnxRFDETRPanelEngine.detect(context, imageBuffer);
        let usedAI: boolean = false;
        let finalPanels: Array<PanelRect>;
        if (aiPanels !== undefined) {
          usedAI = true;
          if (aiPanels.length >= 2) {
            const sorted: Array<PanelRect> = sortPanelsMAGI(aiPanels, isRTL, pageAspect);
            finalPanels = [];
            for (let i: number = 0; i < sorted.length; i += 1) {
              finalPanels.push(sorted[i].padded(0.008));
            }
          } else {
            finalPanels = [PanelRect.fullPage()];
          }
        } else {
          const cvPanels: Array<PanelRect> = await detectPanelsCV(imageBuffer);
          const sorted: Array<PanelRect> = sortPanelsMAGI(cvPanels, isRTL, pageAspect);
          finalPanels = sorted.length > 0 ? sorted : [PanelRect.fullPage()];
        }

        const result: PanelDetectionResult = new PanelDetectionResult(finalPanels, usedAI);
        MangaPanelCache.cache.set(key, result);
        MangaPanelCache.order.push(key);
        while (MangaPanelCache.order.length > MangaPanelCache.MAX_ENTRIES) {
          const oldest: string | undefined = MangaPanelCache.order.shift();
          if (oldest !== undefined) {
            MangaPanelCache.cache.delete(oldest);
          }
        }
        return result;
      } finally {
        MangaPanelCache.inFlight.delete(key);
      }
    })();

    MangaPanelCache.inFlight.set(key, task);
    return task;
  }

  static clearArchive(archiveId: string): void {
    const prefix: string = `${archiveId}#`;
    const keptOrder: Array<string> = [];
    for (let i: number = 0; i < MangaPanelCache.order.length; i += 1) {
      const key: string = MangaPanelCache.order[i];
      if (key.startsWith(prefix)) {
        MangaPanelCache.cache.delete(key);
      } else {
        keptOrder.push(key);
      }
    }
    MangaPanelCache.order = keptOrder;
  }
}
