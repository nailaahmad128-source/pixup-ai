import os
import sys
import numpy as np
import onnx
import onnxruntime as ort
from PIL import Image

MODEL = "assets/models/realesrgan_x4.onnx"
os.makedirs("model-test-output", exist_ok=True)

print("STEP 1: Checking ONNX model...")
onnx.checker.check_model(MODEL)
print("PASS: ONNX structure is valid")

print("STEP 2: Loading model with CPU ONNX Runtime...")
session = ort.InferenceSession(
    MODEL,
    providers=["CPUExecutionProvider"]
)

inputs = session.get_inputs()
outputs = session.get_outputs()

if len(inputs) != 1 or len(outputs) != 1:
    raise RuntimeError("Unexpected number of model inputs/outputs")

print("Input:", inputs[0].name, inputs[0].shape, inputs[0].type)
print("Output:", outputs[0].name, outputs[0].shape, outputs[0].type)

if inputs[0].name != "input.1":
    raise RuntimeError("Unexpected input tensor name")
if outputs[0].name != "1895":
    raise RuntimeError("Unexpected output tensor name")

print("STEP 3: Creating a test image...")
y, x = np.mgrid[0:64, 0:64]
test = np.zeros((64, 64, 3), dtype=np.float32)
test[:, :, 0] = x / 63.0
test[:, :, 1] = y / 63.0
test[:, :, 2] = ((x // 8 + y // 8) % 2).astype(np.float32)

Image.fromarray((test * 255).astype(np.uint8)).save(
    "model-test-output/input.png"
)

tensor = np.transpose(test, (2, 0, 1))[None, :, :, :].astype(np.float32)

print("STEP 4: Running REAL neural-network inference...")
result = session.run(
    [outputs[0].name],
    {inputs[0].name: tensor}
)[0]

print("Output shape:", result.shape)
print("Output dtype:", result.dtype)
print("Output min:", float(np.min(result)))
print("Output max:", float(np.max(result)))
print("Output standard deviation:", float(np.std(result)))

if result.shape != (1, 3, 256, 256):
    raise RuntimeError("Output shape is not [1,3,256,256]")

if not np.isfinite(result).all():
    raise RuntimeError("Model returned NaN or infinite values")

if float(np.std(result)) < 0.001:
    raise RuntimeError("Model output is almost constant/blank")

rgb = np.transpose(result[0], (1, 2, 0))
rgb = np.clip(rgb, 0, 1)
Image.fromarray((rgb * 255).astype(np.uint8)).save(
    "model-test-output/output.png"
)

print("PASS: Real ONNX inference completed.")
print("Output image saved: model-test-output/output.png")
