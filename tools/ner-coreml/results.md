
## tiny

| variant | size | min OS (spec) | max abs diff vs torch fp32 (random windows) |
|---|---|---|---|
| fp16 | 58.3 MB | iOS17/macOS14 | 0.071 |
| int8 | 29.5 MB | iOS17/macOS14 | 0.124 |
| int8sym | 29.4 MB | iOS17/macOS14 | 0.139 |

Source check (torch fp32 checkpoint against ONNX Runtime):

- torch_fp32_vs_ort_fp32: token agreement 100.000%, max |dlogit| 2.22e-05
- torch_fp32_vs_ort_int8: token agreement 99.315%, max |dlogit| 1.08e+00

Corpus: {'items': 432, 'windows': 488, 'tokens': 24673, 'max_window_tokens': 256, 'items_with_multiple_windows': 12, 'sentences': 420}

| comparison | token agreement | max abs dlogit | p99 abs dlogit | exact entity P | R | F1 | items differing |
|---|---|---|---|---|---|---|---|
| ort_int8_vs_ort_fp32 | 99.315% (169/24673) | 1.083 | 0.280 | 0.9665 | 0.9716 | 0.9690 | 49/432 |
| coreml_fp16_CPU_ONLY_vs_ort_int8 | 99.319% (168/24673) | 1.128 | 0.281 | 0.9733 | 0.9674 | 0.9703 | 49/432 |
| coreml_fp16_CPU_ONLY_vs_ort_fp32 | 99.931% (17/24673) | 0.122 | 0.028 | 0.9969 | 0.9961 | 0.9965 | 8/432 |
| coreml_int8_CPU_ONLY_vs_ort_int8 | 99.331% (165/24673) | 0.991 | 0.277 | 0.9738 | 0.9691 | 0.9714 | 49/432 |
| coreml_int8_CPU_ONLY_vs_ort_fp32 | 99.842% (39/24673) | 0.267 | 0.063 | 0.9943 | 0.9948 | 0.9945 | 11/432 |
| coreml_fp16_CPU_AND_GPU_vs_ort_int8 | 99.307% (171/24673) | 1.081 | 0.280 | 0.9716 | 0.9661 | 0.9688 | 48/432 |
| coreml_fp16_CPU_AND_GPU_vs_ort_fp32 | 99.984% (4/24673) | 0.030 | 0.005 | 0.9996 | 0.9991 | 0.9993 | 2/432 |
| coreml_int8_CPU_AND_GPU_vs_ort_int8 | 99.339% (163/24673) | 1.014 | 0.276 | 0.9738 | 0.9691 | 0.9714 | 47/432 |
| coreml_int8_CPU_AND_GPU_vs_ort_fp32 | 99.870% (32/24673) | 0.229 | 0.057 | 0.9948 | 0.9952 | 0.9950 | 11/432 |
| coreml_fp16_CPU_AND_NE_vs_ort_int8 | 99.319% (168/24673) | 1.128 | 0.281 | 0.9733 | 0.9674 | 0.9703 | 49/432 |
| coreml_fp16_CPU_AND_NE_vs_ort_fp32 | 99.931% (17/24673) | 0.122 | 0.028 | 0.9969 | 0.9961 | 0.9965 | 8/432 |
| coreml_int8_CPU_AND_NE_vs_ort_int8 | 99.331% (165/24673) | 0.991 | 0.277 | 0.9738 | 0.9691 | 0.9714 | 49/432 |
| coreml_int8_CPU_AND_NE_vs_ort_fp32 | 99.842% (39/24673) | 0.267 | 0.063 | 0.9943 | 0.9948 | 0.9945 | 11/432 |
| coreml_fp16_ALL_vs_ort_int8 | 99.307% (171/24673) | 1.081 | 0.280 | 0.9716 | 0.9661 | 0.9688 | 48/432 |
| coreml_fp16_ALL_vs_ort_fp32 | 99.984% (4/24673) | 0.030 | 0.005 | 0.9996 | 0.9991 | 0.9993 | 2/432 |
| coreml_int8_ALL_vs_ort_int8 | 99.339% (163/24673) | 1.014 | 0.276 | 0.9738 | 0.9691 | 0.9714 | 47/432 |
| coreml_int8_ALL_vs_ort_fp32 | 99.870% (32/24673) | 0.229 | 0.057 | 0.9948 | 0.9952 | 0.9950 | 11/432 |
| coreml_int8_CPU_ONLY_vs_coreml_fp16_CPU_ONLY | 99.838% (40/24673) | 0.264 | 0.063 | 0.9930 | 0.9943 | 0.9937 | 13/432 |
| coreml_int8_CPU_AND_GPU_vs_coreml_fp16_CPU_AND_GPU | 99.862% (34/24673) | 0.232 | 0.058 | 0.9943 | 0.9952 | 0.9948 | 11/432 |
| coreml_int8_CPU_AND_NE_vs_coreml_fp16_CPU_AND_NE | 99.838% (40/24673) | 0.264 | 0.063 | 0.9930 | 0.9943 | 0.9937 | 13/432 |
| coreml_int8_ALL_vs_coreml_fp16_ALL | 99.862% (34/24673) | 0.232 | 0.058 | 0.9943 | 0.9952 | 0.9948 | 11/432 |
| coreml_fp16_CPU_AND_GPU_vs_coreml_fp16_CPU_ONLY | 99.939% (15/24673) | 0.143 | 0.029 | 0.9969 | 0.9974 | 0.9972 | 6/432 |
| coreml_int8_CPU_AND_GPU_vs_coreml_int8_CPU_ONLY | 99.947% (13/24673) | 0.166 | 0.029 | 0.9983 | 0.9983 | 0.9983 | 5/432 |
| coreml_fp16_CPU_AND_NE_vs_coreml_fp16_CPU_ONLY | 100.000% (0/24673) | 0.000 | 0.000 | 1.0000 | 1.0000 | 1.0000 | 0/432 |
| coreml_int8_CPU_AND_NE_vs_coreml_int8_CPU_ONLY | 100.000% (0/24673) | 0.000 | 0.000 | 1.0000 | 1.0000 | 1.0000 | 0/432 |
| coreml_fp16_ALL_vs_coreml_fp16_CPU_ONLY | 99.939% (15/24673) | 0.143 | 0.029 | 0.9969 | 0.9974 | 0.9972 | 6/432 |
| coreml_int8_ALL_vs_coreml_int8_CPU_ONLY | 99.947% (13/24673) | 0.166 | 0.029 | 0.9983 | 0.9983 | 0.9983 | 5/432 |

Latency, median ms per window (batch 1, 60 runs after 10 warm-up), load average before/after 5.7/4.3

| engine | len 32 | len 128 | len 256 | cold load+first | ops placement |
|---|---|---|---|---|---|
| ORT 1.24.2 CPU int8 threads1 | 0.599 | 2.462 | 6.284 | | |
| ORT 1.24.2 CPU int8 threads4 | 0.424 | 1.294 | 2.885 | | |
| Core ML fp16_CPU_ONLY | 0.247 | 1.043 | 2.729 | 0.17 s | {'unavailable': 'RuntimeError: {\n NSLocalizedDescription = "Failed to construct compute p |
| Core ML fp16_CPU_AND_GPU | 1.198 | 1.284 | 1.276 | 0.22 s | {'MLGPUComputeDevice': 106} |
| Core ML fp16_CPU_AND_NE | 0.247 | 1.04 | 2.742 | 0.4 s | {'MLCPUComputeDevice': 57, 'MLNeuralEngineComputeDevice': 49} |
| Core ML fp16_ALL | 1.18 | 1.361 | 1.272 | 0.31 s | {} |
| Core ML int8_CPU_ONLY | 0.243 | 1.07 | 2.787 | 0.12 s | {'unavailable': 'RuntimeError: {\n NSLocalizedDescription = "Failed to construct compute p |
| Core ML int8_CPU_AND_GPU | 1.166 | 1.238 | 1.265 | 1.24 s | {'plan_query_failed': "ces/MetalPerformanceShadersGraph/mpsgraph/MetalPerformanceShadersGr |
| Core ML int8_CPU_AND_NE | 0.244 | 1.025 | 2.72 | 1.13 s | {'MLCPUComputeDevice': 60, 'MLNeuralEngineComputeDevice': 49} |
| Core ML int8_ALL | 1.13 | 1.23 | 1.24 | 2.06 s | {'MLGPUComputeDevice': 109} |

## a1

| variant | size | min OS (spec) | max abs diff vs torch fp32 (random windows) |
|---|---|---|---|
| fp16 | 192.7 MB | iOS17/macOS14 | 0.117 |
| int8 | 96.9 MB | iOS17/macOS14 | 0.306 |
| int8sym | 96.8 MB | iOS17/macOS14 | 0.418 |

Source check (torch fp32 checkpoint against ONNX Runtime):

- torch_fp32_vs_ort_fp32: token agreement 100.000%, max |dlogit| 2.53e-05
- torch_fp32_vs_ort_int8: token agreement 99.987%, max |dlogit| 1.39e+00

Corpus: {'items': 432, 'windows': 497, 'tokens': 28842, 'max_window_tokens': 256, 'items_with_multiple_windows': 12, 'sentences': 420}

| comparison | token agreement | max abs dlogit | p99 abs dlogit | exact entity P | R | F1 | items differing |
|---|---|---|---|---|---|---|---|
| ort_int8_vs_ort_fp32 | 99.987% (94/721050) | 1.391 | 0.179 | 0.9877 | 0.9911 | 0.9894 | 18/432 |
| coreml_fp16_CPU_ONLY_vs_ort_int8 | 99.987% (94/721050) | 1.469 | 0.187 | 0.9916 | 0.9887 | 0.9901 | 17/432 |
| coreml_fp16_CPU_ONLY_vs_ort_fp32 | 99.999% (10/721050) | 0.155 | 0.069 | 0.9965 | 0.9970 | 0.9968 | 5/432 |
| coreml_int8_CPU_ONLY_vs_ort_int8 | 99.987% (97/721050) | 1.298 | 0.199 | 0.9906 | 0.9887 | 0.9896 | 17/432 |
| coreml_int8_CPU_ONLY_vs_ort_fp32 | 99.996% (29/721050) | 0.711 | 0.100 | 0.9941 | 0.9955 | 0.9948 | 10/432 |
| coreml_fp16_CPU_AND_GPU_vs_ort_int8 | 99.987% (94/721050) | 1.411 | 0.179 | 0.9916 | 0.9882 | 0.9899 | 18/432 |
| coreml_fp16_CPU_AND_GPU_vs_ort_fp32 | 100.000% (2/721050) | 0.028 | 0.007 | 0.9995 | 0.9995 | 0.9995 | 1/432 |
| coreml_int8_CPU_AND_GPU_vs_ort_int8 | 99.987% (95/721050) | 1.239 | 0.192 | 0.9906 | 0.9896 | 0.9901 | 17/432 |
| coreml_int8_CPU_AND_GPU_vs_ort_fp32 | 99.996% (31/721050) | 0.673 | 0.074 | 0.9936 | 0.9960 | 0.9948 | 10/432 |
| coreml_fp16_CPU_AND_NE_vs_ort_int8 | 99.987% (94/721050) | 1.469 | 0.187 | 0.9916 | 0.9887 | 0.9901 | 17/432 |
| coreml_fp16_CPU_AND_NE_vs_ort_fp32 | 99.999% (10/721050) | 0.155 | 0.069 | 0.9965 | 0.9970 | 0.9968 | 5/432 |
| coreml_int8_CPU_AND_NE_vs_ort_int8 | 99.987% (97/721050) | 1.298 | 0.199 | 0.9906 | 0.9887 | 0.9896 | 17/432 |
| coreml_int8_CPU_AND_NE_vs_ort_fp32 | 99.996% (29/721050) | 0.711 | 0.100 | 0.9941 | 0.9955 | 0.9948 | 10/432 |
| coreml_fp16_ALL_vs_ort_int8 | 99.987% (94/721050) | 1.411 | 0.179 | 0.9916 | 0.9882 | 0.9899 | 18/432 |
| coreml_fp16_ALL_vs_ort_fp32 | 100.000% (2/721050) | 0.028 | 0.007 | 0.9995 | 0.9995 | 0.9995 | 1/432 |
| coreml_int8_ALL_vs_ort_int8 | 99.987% (95/721050) | 1.239 | 0.192 | 0.9906 | 0.9896 | 0.9901 | 17/432 |
| coreml_int8_ALL_vs_ort_fp32 | 99.996% (31/721050) | 0.673 | 0.074 | 0.9936 | 0.9960 | 0.9948 | 10/432 |
| coreml_int8_CPU_ONLY_vs_coreml_fp16_CPU_ONLY | 99.996% (27/721050) | 0.681 | 0.090 | 0.9941 | 0.9951 | 0.9946 | 10/432 |
| coreml_int8_CPU_AND_GPU_vs_coreml_fp16_CPU_AND_GPU | 99.995% (33/721050) | 0.661 | 0.074 | 0.9931 | 0.9955 | 0.9943 | 10/432 |
| coreml_int8_CPU_AND_NE_vs_coreml_fp16_CPU_AND_NE | 99.996% (27/721050) | 0.681 | 0.090 | 0.9941 | 0.9951 | 0.9946 | 10/432 |
| coreml_int8_ALL_vs_coreml_fp16_ALL | 99.995% (33/721050) | 0.661 | 0.074 | 0.9931 | 0.9955 | 0.9943 | 10/432 |
| coreml_fp16_CPU_AND_GPU_vs_coreml_fp16_CPU_ONLY | 99.999% (10/721050) | 0.156 | 0.070 | 0.9975 | 0.9970 | 0.9973 | 5/432 |
| coreml_int8_CPU_AND_GPU_vs_coreml_int8_CPU_ONLY | 99.999% (10/721050) | 0.188 | 0.070 | 0.9980 | 0.9990 | 0.9985 | 4/432 |
| coreml_fp16_CPU_AND_NE_vs_coreml_fp16_CPU_ONLY | 100.000% (0/721050) | 0.000 | 0.000 | 1.0000 | 1.0000 | 1.0000 | 0/432 |
| coreml_int8_CPU_AND_NE_vs_coreml_int8_CPU_ONLY | 100.000% (0/721050) | 0.000 | 0.000 | 1.0000 | 1.0000 | 1.0000 | 0/432 |
| coreml_fp16_ALL_vs_coreml_fp16_CPU_ONLY | 99.999% (10/721050) | 0.156 | 0.070 | 0.9975 | 0.9970 | 0.9973 | 5/432 |
| coreml_int8_ALL_vs_coreml_int8_CPU_ONLY | 99.999% (10/721050) | 0.188 | 0.070 | 0.9980 | 0.9990 | 0.9985 | 4/432 |

Latency, median ms per window (batch 1, 60 runs after 10 warm-up), load average before/after 4.2/4.8

| engine | len 32 | len 128 | len 256 | cold load+first | ops placement |
|---|---|---|---|---|---|
| ORT 1.24.2 CPU int8 threads1 | 8.291 | 31.903 | 67.332 | | |
| ORT 1.24.2 CPU int8 threads4 | 4.786 | 16.633 | 34.048 | | |
| Core ML fp16_CPU_ONLY | 3.734 | 9.145 | 18.702 | 0.47 s | {'MLCPUComputeDevice': 414} |
| Core ML fp16_CPU_AND_GPU | 3.026 | 4.195 | 6.324 | 0.49 s | {'MLGPUComputeDevice': 414} |
| Core ML fp16_CPU_AND_NE | 3.927 | 9.364 | 18.723 | 3.22 s | {'MLCPUComputeDevice': 17, 'MLNeuralEngineComputeDevice': 397} |
| Core ML fp16_ALL | 3.144 | 4.182 | 6.269 | 4.16 s | {'MLCPUComputeDevice': 17, 'MLNeuralEngineComputeDevice': 397} |
| Core ML int8_CPU_ONLY | 3.785 | 9.277 | 18.381 | 0.35 s | {'unavailable': 'RuntimeError: {\n NSLocalizedDescription = "Failed to construct compute p |
| Core ML int8_CPU_AND_GPU | 3.257 | 4.479 | 6.417 | 3.9 s | {'MLGPUComputeDevice': 414} |
| Core ML int8_CPU_AND_NE | 4.1 | 9.338 | 18.261 | 3.74 s | {'MLCPUComputeDevice': 17, 'MLNeuralEngineComputeDevice': 397} |
| Core ML int8_ALL | 3.296 | 4.411 | 6.473 | 7.37 s | {'MLCPUComputeDevice': 17, 'MLNeuralEngineComputeDevice': 397} |

Enumerated-shape export (iOS18 spec, buckets 32/64/128/256), median ms, load average before/after 59.8/63.2

| engine | len 32 | len 128 | len 256 |
|---|---|---|---|
| Core ML fp16_CPU_ONLY (enum) | 10.726 | 41.084 | 79.405 |
| Core ML fp16_CPU_AND_NE (enum) | 1.642 | 2.389 | 6.028 |
| Core ML fp16_ALL (enum) | 4.58 | 4.795 | 7.25 |

Neural Engine check on the enumerated export (padded windows):

- enum_cpu_padded_vs_flexible_cpu: token agreement 100.000%, max |dlogit| 0.082, p99 0.035
- enum_ane_padded_vs_flexible_cpu: token agreement 99.994%, max |dlogit| 0.125, p99 0.070
- enum_ane_vs_enum_cpu: token agreement 99.994%, max |dlogit| 0.125, p99 0.070
