#!/usr/bin/env python3
"""
Download forkger/manga-panel-rfdetr (RF-DETR-Medium 576x576, same checkpoint as macOS)
and dynamically quantize MatMul/Gemm weights to INT8 (QUInt8) for fast on-device
ONNX Runtime CPU inference on HarmonyOS NEXT.

Usage:
  uv run --with huggingface_hub --with onnx --with onnxruntime python3 quantize_rfdetr_int8.py
"""

from __future__ import annotations

import os
import shutil
import time
from pathlib import Path

import numpy as np
import onnx
import onnxruntime as ort
from huggingface_hub import hf_hub_download
from onnxruntime.quantization import QuantType, quantize_dynamic

REPO_ID = "forkger/manga-panel-rfdetr"
ONNX_FILENAME = "manga-panel-rfdetr-med-576.onnx"
NOTICE_FILENAME = "NOTICE"


def main() -> None:
    root = Path(__file__).resolve().parent
    work_dir = Path("/tmp/lanark_rfdetr_onnx")
    work_dir.mkdir(parents=True, exist_ok=True)

    print(f"Downloading {REPO_ID}/{ONNX_FILENAME} ...")
    fp32_path = Path(
        hf_hub_download(
            repo_id=REPO_ID,
            filename=ONNX_FILENAME,
            local_dir=str(work_dir),
        )
    )
    notice_path = Path(
        hf_hub_download(
            repo_id=REPO_ID,
            filename=NOTICE_FILENAME,
            local_dir=str(work_dir),
        )
    )

    fp32_mb = fp32_path.stat().st_size / (1024 * 1024)
    print(f"Downloaded FP32 ONNX: {fp32_path} ({fp32_mb:.2f} MB)")

    # Quantize MatMul & Gemm (ViT + Transformer encoder/decoder) to QUInt8.
    # Leaving Conv in FP32 avoids unsupported ConvInteger kernels on mobile ARM64 CPU
    # while still achieving ~3x size reduction and 2x+ speedup with minimal mAP drop.
    int8_path = work_dir / "MangaPanelRFDETR.int8.onnx"
    print("Running dynamic INT8 quantization (MatMul, Gemm -> QUInt8) ...")
    quantize_dynamic(
        model_input=str(fp32_path),
        model_output=str(int8_path),
        op_types_to_quantize=["MatMul", "Gemm"],
        weight_type=QuantType.QUInt8,
        extra_options={"DefaultTensorType": onnx.TensorProto.FLOAT},
    )

    int8_mb = int8_path.stat().st_size / (1024 * 1024)
    print(f"Quantized INT8 ONNX: {int8_path} ({int8_mb:.2f} MB, {int8_mb / fp32_mb * 100:.1f}% of FP32)")

    # Smoke-test both models on CPU and compare outputs.
    rng = np.random.default_rng(42)
    dummy = rng.standard_normal((1, 3, 576, 576), dtype=np.float32)

    so = ort.SessionOptions()
    so.intra_op_num_threads = 4
    so.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL

    sess_fp32 = ort.InferenceSession(str(fp32_path), sess_options=so, providers=["CPUExecutionProvider"])
    in_name = sess_fp32.get_inputs()[0].name
    out_names = [o.name for o in sess_fp32.get_outputs()]
    print(f"Model inputs: {[(i.name, i.shape, i.type) for i in sess_fp32.get_inputs()]}")
    print(f"Model outputs: {[(o.name, o.shape, o.type) for o in sess_fp32.get_outputs()]}")

    t0 = time.perf_counter()
    fp32_outs = sess_fp32.run(None, {in_name: dummy})
    t_fp32 = (time.perf_counter() - t0) * 1000

    sess_int8 = ort.InferenceSession(str(int8_path), sess_options=so, providers=["CPUExecutionProvider"])
    t0 = time.perf_counter()
    int8_outs = sess_int8.run(None, {in_name: dummy})
    t_int8 = (time.perf_counter() - t0) * 1000

    print(f"Host CPU inference: FP32={t_fp32:.1f}ms, INT8={t_int8:.1f}ms")
    for name, a, b in zip(out_names, fp32_outs, int8_outs):
        assert a.shape == b.shape, f"Shape mismatch on {name}: {a.shape} vs {b.shape}"
        assert not np.isnan(b).any(), f"NaN detected in quantized output {name}"
        diff = np.abs(a - b)
        print(f"  {name} {list(b.shape)}: mean_abs_diff={diff.mean():.5f}, max_abs_diff={diff.max():.5f}")

    # Install into HarmonyOS rawfile/ and remove old YOLO26 .ms model.
    rawfile_dir = root / "entry" / "src" / "main" / "resources" / "rawfile"
    rawfile_dir.mkdir(parents=True, exist_ok=True)

    dst_onnx = rawfile_dir / "MangaPanelRFDETR.onnx"
    dst_notice = rawfile_dir / "MangaPanelRFDETR.NOTICE"
    shutil.copy2(int8_path, dst_onnx)
    shutil.copy2(notice_path, dst_notice)

    old_ms = rawfile_dir / "MangaPanelDetector.ms"
    if old_ms.exists():
        old_ms.unlink()
        print(f"Removed old {old_ms.name}")

    print(f"Installed: {dst_onnx} ({dst_onnx.stat().st_size / (1024 * 1024):.2f} MB)")
    print(f"Installed: {dst_notice}")


if __name__ == "__main__":
    main()
