#!/usr/bin/env python3
"""Convert the stock OpenCV Zoo SFace model (Apache-2.0) to Core ML.

Usage:
    python3.9 -m venv /tmp/facevenv
    /tmp/facevenv/bin/pip install torch coremltools onnx onnx2torch onnxruntime
    /tmp/facevenv/bin/python tools/convert_sface_model.py face_recognition_sface_2021dec.onnx

Writes sface_2021dec.mlpackage into the sandboxed app's models folder,
or into the folder given as the second argument.

Input contract: 112x112 RGB, raw 0..255 pixels, no normalization. Feeding BGR
costs about 5 points of identification accuracy.
"""

import os
import shutil
import sys
import tempfile

import coremltools as ct
import numpy as np
import onnx
import onnxruntime
import torch
from onnx2torch import convert

PACKAGE_NAME = "sface_2021dec.mlpackage"
MINIMUM_COSINE = 0.999


def without_weight_inputs(path):
    model = onnx.load(path)
    weights = {item.name for item in model.graph.initializer}
    kept = [item for item in model.graph.input if item.name not in weights]
    del model.graph.input[:]
    model.graph.input.extend(kept)
    return model


def cosine(a, b):
    a, b = a.ravel(), b.ravel()
    return float(a @ b / (np.linalg.norm(a) * np.linalg.norm(b)))


def main():
    source = sys.argv[1]
    folder = sys.argv[2] if len(sys.argv) > 2 else os.path.expanduser(
        "~/Library/Containers/com.gaurav.imageindex/Data/Library/Application Support/ImageIndex/models"
    )

    stripped = without_weight_inputs(source)
    with tempfile.TemporaryDirectory() as scratch:
        stripped_path = os.path.join(scratch, "sface.onnx")
        onnx.save(stripped, stripped_path)
        reference = onnxruntime.InferenceSession(stripped_path, providers=["CPUExecutionProvider"])
    input_name = reference.get_inputs()[0].name

    torch_model = convert(stripped).eval()
    example = torch.rand(1, 3, 112, 112) * 255
    with torch.no_grad():
        traced = torch.jit.trace(torch_model, example)

    mlmodel = ct.convert(
        traced,
        inputs=[ct.ImageType(name="face", shape=(1, 3, 112, 112), color_layout=ct.colorlayout.RGB)],
        convert_to="mlprogram",
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.macOS15,
    )

    from PIL import Image
    rng = np.random.default_rng(0)
    output_name = mlmodel.get_spec().description.output[0].name
    worst = 1.0
    for _ in range(16):
        low = rng.integers(0, 255, (14, 14, 3), dtype=np.uint8)
        picture = Image.fromarray(low).resize((112, 112), Image.BILINEAR)
        pixels = np.asarray(picture, dtype=np.float32).transpose(2, 0, 1)[None]
        expected = reference.run(None, {input_name: pixels})[0]
        actual = mlmodel.predict({"face": picture})[output_name]
        worst = min(worst, cosine(expected, actual))
    print(f"worst cosine against ONNX over 16 images: {worst:.6f}")
    if worst < MINIMUM_COSINE:
        sys.exit("Core ML output does not match the ONNX model")

    os.makedirs(folder, exist_ok=True)
    destination = os.path.join(folder, PACKAGE_NAME)
    if os.path.exists(destination):
        shutil.rmtree(destination)
    mlmodel.save(destination)
    print(f"saved {destination}")


if __name__ == "__main__":
    main()
