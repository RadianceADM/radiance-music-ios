# ONNX Runtime 1.24.2 (Objective-C bindings)

From Microsoft's `onnxruntime-swift-package-manager`, tag 1.24.2 (commit `b7fb7f7dea8a2469e6335d95a61b8f36d0dc83b2`),
which Microsoft took down in November 2026. MIT License (`LICENSE`).

- `objectivec/`: the files its `OnnxRuntimeBindings` target compiles, unmodified. Its tests, docs, training API and
  the extensions package are left out.
- `Package.swift`: ours; the same product, target and build settings, with the binary at a local path.
- `onnxruntime.xcframework`: not in git. `scripts/ribs.sh` unpacks it here from Microsoft's
  `pod-archive-onnxruntime-c-1.24.2.zip`
  (sha256 `f7100a992d2a8135168c8afd831e6a58b465349101982aa58b3e11d36e600b54`).
