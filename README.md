# PYNQ-Z2 YOLOv11n ADAS Hardware Acceleration

Host-to-FPGA YOLOv11n vehicle detection demo offloading dense INT8 Conv2D+SiLU layers onto a PYNQ-Z2 (XC7Z020) PL accelerator at 100 MHz via AXI DMA RPC, with calibration, DFL, and NMS on the host PC.

## Included Dashboards & Scripts

- `host/adas_pynq_dashboard.py` — Unified final Streamlit dashboard with **Image Upload** and **Video Upload** modes (FPS-based sampling, one-time static PTQ calibration, Frame Scrubber, optional H.264 transcoding via `ffmpeg`, IoU-matched Precision/Recall/F1 and Mean IoU, CSV/MP4 export).
- `host/adas_pynq_image_dashboard.py` — Standalone Image-only dashboard snapshot (included if `adas_pynq_dashboard.py.bak` existed during export).
- `video_experiment/run_video_pynq.py` — Offline keyframe video comparison CLI generating side-by-side FP32 vs. PYNQ-Z2 PL `.mp4` videos and CSV metrics logs.
- `pynq_tile_server.py` (at its preserved project path) + `.bit` / `.hwh` / RTL files — PYNQ-Z2 board-side tile server and hardware files.

## Hardware & Measured Numbers

- **Target:** PYNQ-Z2 (XC7Z020, 220 DSP slices, 630 KB BRAM, 512 MB DDR3, dual-core 650 MHz ARM Cortex-A9), PL clock `100.00 MHz`.
- **Model:** `yolo11n.pt` fused (`100` layers, `2,616,248` parameters, `6.5` GFLOPs), `imgsz=320`, `59/77` Conv+SiLU layers offloaded (`257` tiles per frame).
- **Single-image benchmark (`image_8d0966.jpg`, `conf=0.25`):** `5/5` vehicle parity vs. FP32, `7.30 s` PL+DMA (`28.40 ms/tile`), `0.97 s` RPC/Net (`11.0 MB`), `8.41 s` end-to-end (excl. calibration).
- **Video keyframe benchmarks (`video_experiment/logs/`):**
  - `vehicles.mp4` (`15` frames): `24` FP32 / `26` PL boxes, `7.30 s` avg PL+DMA, `8.34 s` avg end-to-end.
  - `person-bicycle-car-detection.mp4` (`12` frames): `1` FP32 / `1` PL box, `7.30 s` avg PL+DMA, `8.38 s` avg end-to-end.
  - `car-detection.mp4` (`7` frames): `0` FP32 / `0` PL (COCO viewpoint mismatch even in FP32), `7.30 s` avg PL+DMA, `8.36 s` avg end-to-end.

## Quick Start

1. Install host dependencies:
   ```powershell
   python -m pip install -r requirements.txt
   ```
2. Start `pynq_tile_server.py` on the PYNQ-Z2 (`192.168.2.99:5555`).
3. Launch either dashboard (`python -m streamlit` bypasses broken Windows `.exe` stubs):
   ```powershell
   python -m streamlit run host\adas_pynq_dashboard.py
   python -m streamlit run host\adas_pynq_image_dashboard.py
   ```
