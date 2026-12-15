import json
import time
from pathlib import Path

import numpy as np
from PIL import Image
from ai_edge_litert.interpreter import Interpreter

MODEL = Path("assets/models/ESRGAN.tflite")
OUT = Path("tflite-test-output")
OUT.mkdir(exist_ok=True)

if not MODEL.exists():
    raise FileNotFoundError(f"Model missing: {MODEL}")

print("MODEL:", MODEL)
print("SIZE:", MODEL.stat().st_size)

interpreter = Interpreter(model_path=str(MODEL), num_threads=2)
interpreter.allocate_tensors()

inputs = interpreter.get_input_details()
outputs = interpreter.get_output_details()

print("INPUT TENSORS:")
for item in inputs:
    print(json.dumps({
        "name": item["name"],
        "shape": item["shape"].tolist(),
        "dtype": str(item["dtype"]),
        "quantization": item["quantization"],
    }))

print("OUTPUT TENSORS:")
for item in outputs:
    print(json.dumps({
        "name": item["name"],
        "shape": item["shape"].tolist(),
        "dtype": str(item["dtype"]),
        "quantization": item["quantization"],
    }))

if len(inputs) != 1 or len(outputs) < 1:
    raise RuntimeError("Unexpected model input/output count")

detail = inputs[0]
shape = detail["shape"].tolist()

if len(shape) != 4:
    raise RuntimeError(f"Expected 4D image input, got {shape}")

if shape[-1] == 3:
    layout = "NHWC"
    height, width = shape[1], shape[2]
elif shape[1] == 3:
    layout = "NCHW"
    height, width = shape[2], shape[3]
else:
    raise RuntimeError(f"Cannot identify RGB channel dimension: {shape}")

if height <= 0 or width <= 0:
    raise RuntimeError(f"Dynamic input dimensions need handling: {shape}")

# Deterministic RGB gradient test image.
y, x = np.mgrid[0:height, 0:width]
rgb = np.stack([
    x / max(width - 1, 1),
    y / max(height - 1, 1),
    (x + y) / max(width + height - 2, 1),
], axis=-1).astype(np.float32)

if layout == "NCHW":
    rgb = np.transpose(rgb, (2, 0, 1))

data = np.expand_dims(rgb, axis=0)
dtype = detail["dtype"]

if np.issubdtype(dtype, np.integer):
    scale, zero = detail["quantization"]
    if scale:
        data = np.round(data / scale + zero)
    else:
        data = np.zeros(data.shape, dtype=dtype)
    limits = np.iinfo(dtype)
    data = np.clip(data, limits.min, limits.max).astype(dtype)
else:
    data = data.astype(dtype)

print("TEST INPUT:", data.shape, data.dtype)

interpreter.set_tensor(detail["index"], data)

start = time.time()
interpreter.invoke()
elapsed = time.time() - start

result = interpreter.get_tensor(outputs[0]["index"])
print("INFERENCE: PASSED")
print("TIME_SECONDS:", round(elapsed, 3))
print("RESULT_SHAPE:", result.shape)
print("RESULT_DTYPE:", result.dtype)
print("RESULT_MIN:", float(np.min(result)))
print("RESULT_MAX:", float(np.max(result)))
print("RESULT_MEAN:", float(np.mean(result)))

np.save(OUT / "output.npy", result)

# Save a viewable output only when it is a standard RGB image tensor.
image_data = np.squeeze(result)
if image_data.ndim == 3:
    if image_data.shape[-1] == 3:
        pass
    elif image_data.shape[0] == 3:
        image_data = np.transpose(image_data, (1, 2, 0))
    else:
        image_data = None
else:
    image_data = None

if image_data is not None:
    image_data = image_data.astype(np.float32)
    low, high = float(image_data.min()), float(image_data.max())
    if low >= 0.0 and high <= 1.1:
        image_data = image_data * 255.0
    elif low >= -1.1 and high <= 1.1:
        image_data = (image_data + 1.0) * 127.5
    image_data = np.clip(image_data, 0, 255).astype(np.uint8)
    Image.fromarray(image_data, "RGB").save(OUT / "model-output.png")
    print("OUTPUT_IMAGE: model-output.png")
else:
    print("OUTPUT_IMAGE: skipped (unsupported output shape)")

print("TFLITE MODEL INFERENCE TEST: PASSED")
interpreter = None
