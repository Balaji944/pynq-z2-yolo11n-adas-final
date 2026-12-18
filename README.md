# YOLO11n vehicle detection on PYNQ-Z2

A PC and a Zynq-7020 FPGA share the work of detecting cars, motorcycles, buses and trucks in road scenes. The PC runs a floating-point reference and a hybrid version of the same model. In the hybrid run, an RV32I processor in programmable logic controls a dedicated INT8 convolution and SiLU engine. The Streamlit dashboard shows where the two predictions agree and how long the board takes.

![Same road image with three vehicle detections from the PC and three from the hybrid implementation](docs/image-comparison.jpg)

**Scope.** This is an offline hardware and software prototype. The hybrid path took **8.373 seconds per sampled frame** across 43 measurements. The board executed **59 of 77** convolution and SiLU blocks. Counting blocks does not measure the fraction of total arithmetic or establish a speedup.

[Watch or download a recorded comparison](results/road-comparison.mp4) · [Inspect the measurements](results/metrics) · [Open the dashboard source](host/adas_pynq_dashboard.py)

## Start without a board

Clone the repository and check the saved measurements with Python 3. The verifier uses only the standard library. It checks the deployment files, model metadata, hardware handoff, source paths and result counts before calculating the means and detection agreement.

~~~sh
git clone https://github.com/Balaji944/pynq-z2-yolo11n-adas-final.git
cd pynq-z2-yolo11n-adas-final
python scripts/verify_results.py
~~~

The [saved video](results/road-comparison.mp4) plays ten sampled frames. Playback speed is independent of inference throughput. The [two dashboard examples](#dashboard-results) below use the saved predictions. Running a new hybrid prediction requires a connected board.

## Run the demo

### 1. Prepare the PC

Use a Python virtual environment. Host checks used Python 3.13, PyTorch 2.9.1, Ultralytics 8.3.229, Streamlit 1.53.0, OpenCV 4.11.0.86, NumPy 2.3.1, pandas 2.3.3 and Plotly 6.5.2. Install FFmpeg on the system path if you want H.264 transcoding for browser playback.

~~~powershell
python -m venv .venv
.\.venv\Scripts\Activate.ps1
python -m pip install -r requirements.txt
~~~

On Linux, activate the environment with `source .venv/bin/activate`. Run the commands from the repository root. The [model configuration](runs/yolov8_int8_preview/pynq_int8_package/meta.json) selects the included `yolo11n.pt`, a 320-pixel image-size setting and COCO IDs 2, 3, 5 and 7. Some filenames retain the earlier YOLOv8 project name. Keep the overlay filenames together because the PYNQ loader uses their shared basename.

### 2. Start the PYNQ-Z2 tile server

Boot a PYNQ-Z2 with a PYNQ Linux image that provides NumPy, Overlay, Clocks and allocate. Connect the PC and board over a trusted Ethernet network. The default address is `192.168.2.99`. Substitute the actual address in the transfer command, SSH login and sidebar. The server accepts raw TCP requests without authentication. Keep it off public networks.

~~~sh
scp build_pynq_yolov8_int8/out/pynq_yolov8_int8.bit build_pynq_yolov8_int8/out/pynq_yolov8_int8.hwh host/pynq_tile_server.py xilinx@192.168.2.99:/home/xilinx/jupyter_notebooks/
ssh xilinx@192.168.2.99
~~~

In the board terminal, use the board's PYNQ Python environment with hardware access.

~~~sh
cd /home/xilinx/jupyter_notebooks
python3 pynq_tile_server.py
~~~

Wait for `OVERLAY_READY FCLK0=100.00MHz` and the listening message. Leave the server running. The [server](host/pynq_tile_server.py) loads the bitstream from the absolute path above, reads its matching HWH and opens TCP port 5555. The neural network weights and the dashboard stay on the PC.

### 3. Compare an image or video

In a separate PC terminal with the environment active, run

~~~sh
python -m streamlit run host/adas_pynq_dashboard.py
~~~

- **Image Upload** — Choose a JPEG from [demo_test_images](demo_test_images), start with confidence 0.25 and NMS IoU 0.50, then select **Run Image Inference on PYNQ-Z2**. Compare box positions, class names and confidence values on the same scene.
- **Video Upload** — Choose a local clip. Start with one sample per second, ten sampled frames and five calibration frames. Select **Run Video Inference on PYNQ-Z2**. Allow about 84 seconds for ten predictions plus calibration and encoding. Inspect the frame scrubber, timing plot and per-frame table, then download the CSV or MP4.
- **Image-only interface** — Run `python -m streamlit run host/adas_pynq_image_dashboard.py` for the separate still-image view.

For a command-line run, supply your own source video. For a 30 FPS clip, a step of 30 selects about one frame per second.

~~~sh
python video_experiment/run_video_pynq.py video_experiment/input_videos/road.mp4 --ip 192.168.2.99 --port 5555 --frame-step 30 --max-frames 10 --calib-frames 5
~~~

New runs write to `video_experiment/output_videos/` and `video_experiment/logs/`. Reusing a filename can replace a previous local export. The historical CSV files live separately in [results/metrics](results/metrics). The CLI records timing and counts. Use the unified dashboard for box-level matching summaries.

## How inference works

![FP32 and hybrid evaluation branches on the same frame](docs/method.png)

1. **Prepare the reference.** Ultralytics loads and fuses YOLO11n. The PC runs FP32 inference, filters detections to the four vehicle classes and retains boxes for comparison.
2. **Calibrate the hybrid model.** Hooks sample the input, convolution output and activated output of eligible layers. The host tests candidate scales near the high end of the observed range and selects a low-error scale. Video mode reuses calibration across sampled frames.
3. **Select hardware operations.** The dashboard selects dense convolutions with one group, at most 252 input channels, a 1 × 1 or 3 × 3 kernel, equal stride of 1 or 2 on both axes and SiLU activation. The PC handles the remaining graph, decoding and non-maximum suppression.
4. **Tile the feature maps.** The PC quantizes data to signed bytes and packs four values per 32-bit word. Spatial tiles include the neighbouring pixels a kernel needs. The host crops the extra context when it assembles outputs. Each recorded frame generated 257 requests.

![Overlapping context columns at the seam of two 3 by 3 convolution tiles](docs/halo.png)

### What runs on each processor

![PC, Arm server, DMA and programmable logic connections](docs/arch.png)

The **Arm Cortex-A9** runs Linux and the TCP server. An eight-byte prefix gives the input and output word counts. The server allocates buffers, arms the DMA receive channel first, starts the send channel and waits for both. The reply includes the output and measured transfer interval. The PC submits one request at a time.

![Sequence for one request and response](docs/operation.png)

The **RV32I soft core** executes a [four-instruction ROM loop](firmware/yolo_conv_rom.sv). Three custom instructions use opcode `0x0B` to receive a packet, start convolution and send the result. A jump returns control to the first instruction. The [AXI stream core](rtl/axis_yolov8_core.sv) connects the processor, ROM and compute engine.

![Firmware command sequence and arithmetic stages](docs/firmware.png)

The [INT8 engine](rtl/accel/yolo_conv_accel.sv) multiplies four signed input and weight pairs in parallel. It accumulates the partial sums with bias in 32 bits, applies a per-channel multiplier, shifts right by 24 bits and saturates to a signed byte. A 256-entry lookup table implements SiLU. For example, a 3 × 3 kernel with 16 input channels needs 144 products per output value, or 36 groups of four. A group can take multiple cycles.

## Dashboard results

**Agreement on a motorway scene.** At 4.0 seconds in clip `1900-151662242`, both paths returned three cars. All three boxes matched by class and location with mean intersection over union (IoU) of 0.983. [Frame 200 data](results/metrics/1900-151662242_metrics.csv)

![Recorded dashboard comparison showing three matched cars](docs/dashboard-match.jpg)

**Extra detections on a second road scene.** At 1.0 second in `vehicles`, the hybrid run returned six boxes and the reference returned three. All three reference boxes matched. The other three hybrid boxes reduce reference-relative precision to 50%. An independent annotation would be needed to decide which vehicles were actually present. [Frame 25 data](results/metrics/vehicles_metrics.csv)

![Recorded dashboard comparison showing three reference boxes and six hybrid boxes](docs/dashboard-extra.jpg)

### Agreement across clips

| Recorded clip | Frames | FP32 boxes | Hybrid boxes | Mean seconds/frame | Matching data |
|---|---:|---:|---:|---:|---|
| [1900-151662242](results/metrics/1900-151662242_metrics.csv) | 10 | 57 | 53 | 8.436 | Yes |
| [27260-362770008](results/metrics/27260-362770008_metrics.csv) | 10 | 14 | 15 | 8.318 | Yes |
| [vehicles](results/metrics/vehicles_metrics.csv) | 4 | 13 | 16 | 8.353 | Yes |
| [car-detection](results/metrics/car-detection_metrics.csv) | 7 | 0 | 0 | 8.363 | Counts only |
| [person-bicycle-car-detection](results/metrics/person-bicycle-car-detection_metrics.csv) | 12 | 1 | 1 | 8.378 | Counts only |

![Counts and class matches per sampled frame in the three detailed logs](docs/pairs.png)

For the **24 frames with matching data**, the dashboard sorts candidate pairs by IoU, accepts a pair at IoU ≥ 0.50 if both boxes are unused, then compares labels. This matching threshold is separate from the NMS slider. Each path produced 84 detections. Of 74 spatial matches, 72 agreed on class and two changed class. Ten boxes on each side were unmatched.

The pooled same-class F1 against FP32 is `2 × 72 / (84 + 84) = 85.71%`. This quantifies how closely the hybrid implementation reproduces the reference model. The clips have no independent ground truth here, so these data cannot establish road-scene accuracy, mAP or driving safety.

### Latency

![Mean board, RPC and host times with individual frame measurements](docs/timing.png)

The five logs contain **43 timed predictions and 11,051 tile requests**. Mean hybrid prediction time was 8.373 s, equivalent to about 0.119 frames/s. The per-frame interval excludes calibration and video encoding. Rounded components may differ slightly from the total.

| Component | Mean/frame | Interpretation |
|---|---:|---|
| Programmable logic and DMA | 7.298 s | 87.2% of prediction time, about 28.40 ms per request |
| RPC overhead | 0.963 s | Request wall time outside the board timer, including communication |
| Remaining host work | 0.111 s | Prediction time outside the RPC calls |

The board timer includes both DMA waits. Separate hardware counters would help distinguish transfer stalls from arithmetic time. No CPU speedup or real-time operation is claimed.

## FPGA implementation

The [Vivado timing report](results/timing_summary.rpt) records a 10 ns clock period with **+0.019 ns setup slack**, **+0.012 ns hold slack** and zero failing setup or hold endpoints. The [utilization report](results/utilization.rpt) identifies the XC7Z020-CLG400-1 target. Block RAM consumed the largest fraction of the available fabric.

![FPGA utilization by resource type](docs/resources.png)

| Resource | Used | Available | Utilization |
|---|---:|---:|---:|
| Slice LUTs | 11,391 | 53,200 | 21.41% |
| Slice registers | 6,297 | 106,400 | 5.92% |
| Block RAM tiles | 75.5 | 140 | 53.93% |
| DSP slices | 7 | 220 | 3.18% |

### Rebuild the overlay

The [prebuilt pair](build_pynq_yolov8_int8/out) is sufficient for the demo. Rebuild in a separate checkout because the build script recreates the project and writes into the deployment directory. The archived reports came from Vivado 2026.1. Use a Vivado environment with Zynq-7000 device support.

~~~sh
vivado -mode batch -source scripts/build_pynq_yolov8_accel.tcl
~~~

The [build script](scripts/build_pynq_yolov8_accel.tcl) reads the [RV32I processor](rtl/core/rv32i_core.sv), ROM, accelerator, stream core and [top-level wrapper](rtl/axis_yolov8_top.v). It creates the Zynq processing system and AXI DMA design, synthesizes and routes the hardware, checks timing and exports the overlay. If a routed checkpoint exists but the run statistics still report negative slack, the [checkpoint export script](scripts/export_bit.tcl) can retry physical optimization and check live timing.

~~~sh
vivado -mode batch -source scripts/export_bit.tcl
~~~

Inspect the new timing report before deployment. Copy both output files from the same build. The saved checksums describe the distributed artifacts, so a new bitstream may produce a different hash.

## Troubleshooting

| Symptom | Check |
|---|---|
| The PC cannot connect | Confirm the board address, network route and listening message. On Windows run `Test-NetConnection 192.168.2.99 -Port 5555`. |
| Overlay load fails or DMA is missing | Verify both filenames and the board directory. The HWH must contain `axi_dma_0`. |
| Video preview fails | Check that OpenCV can decode the source. Install FFmpeg for H.264 output or inspect the downloaded MP4 locally. |
| Unexpected detections | Keep image size, weights, thresholds and calibration fixed. Use [the tile diagnostic](host/diag_pl_mismatch.py) to compare board arithmetic with the NumPy reference. |
| Need an image run without Streamlit | Run `python host/pynq_pc_pynq_rpc.py demo_test_images/04_1280x720_10car_bec66c97-a8a831f3.jpg 0.25 192.168.2.99 5555` on the PC with the server running. |

The repository includes the executable inference path, examples, recorded outputs and implementation reports. Source videos, model training experiments, alternate board designs, backup copies and generated Vivado project directories are excluded. The original input clips are needed to rerun the exact video experiments. A saved comparison video already contains annotations and should only be used for playback.
