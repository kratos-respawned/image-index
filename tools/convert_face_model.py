#!/usr/bin/env python3
"""Convert facenet-pytorch's InceptionResnetV1 (VGGFace2, MIT license) to Core ML.

The app uses this 512-d face embedding for People clustering — Apple's Vision
framework only *detects* faces; it has no public identity-embedding API.

Usage:
    python3 -m venv /tmp/facevenv
    /tmp/facevenv/bin/pip install torch facenet-pytorch coremltools
    /tmp/facevenv/bin/python tools/convert_face_model.py

Writes facenet_vggface2.mlpackage into ~/Library/Application Support/ImageIndex/models
(and the sandboxed app container, if present) and prints its sha256 manifest line.

Preprocessing baked into the model's image input: facenet-pytorch's
fixed_image_standardization, i.e. (pixel - 127.5) / 128.0, on 160×160 RGB.
"""

import hashlib
import os
import shutil

import torch
import coremltools as ct
from facenet_pytorch import InceptionResnetV1


def main():
    model = InceptionResnetV1(pretrained="vggface2").eval()
    example = torch.rand(1, 3, 160, 160) * 255
    traced = torch.jit.trace(model, example)

    mlmodel = ct.convert(
        traced,
        inputs=[ct.ImageType(name="face", shape=(1, 3, 160, 160),
                             scale=1 / 128.0, bias=[-127.5 / 128.0] * 3)],
        convert_to="mlprogram",
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.macOS15,
    )

    out_name = "facenet_vggface2.mlpackage"
    targets = [
        os.path.expanduser("~/Library/Application Support/ImageIndex/models"),
        os.path.expanduser(
            "~/Library/Containers/com.gaurav.imageindex/Data/Library/Application Support/ImageIndex/models"
        ),
    ]
    primary = os.path.join(targets[0], out_name)
    os.makedirs(targets[0], exist_ok=True)
    if os.path.exists(primary):
        shutil.rmtree(primary)
    mlmodel.save(primary)

    for extra in targets[1:]:
        if os.path.isdir(os.path.dirname(extra)) or os.path.isdir(extra):
            os.makedirs(extra, exist_ok=True)
            dest = os.path.join(extra, out_name)
            if os.path.exists(dest):
                shutil.rmtree(dest)
            shutil.copytree(primary, dest)

    for dirpath, _, names in os.walk(primary):
        for n in sorted(names):
            p = os.path.join(dirpath, n)
            h = hashlib.sha256(open(p, "rb").read()).hexdigest()
            rel = os.path.relpath(p, os.path.dirname(primary))
            print(f"{h}  {os.path.getsize(p):>12}  {rel}")
    print(f"saved → {primary}")


if __name__ == "__main__":
    main()
