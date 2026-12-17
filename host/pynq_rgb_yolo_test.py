#!/usr/bin/env python3
"""Run Full-Frame 256x256 RGB YOLO + Custom-ISA RISC-V Inference on PYNQ-Z2."""

import sys
import time
from pathlib import Path
import cv2
import numpy as np
from pynq import Overlay, allocate

IMG_SIZE = 256


def letterbox_bgr(bgr: np.ndarray, size: int = IMG_SIZE):
    h, w = bgr.shape[:2]
    scale = min(size / w, size / h)
    nw, nh = int(round(w * scale)), int(round(h * scale))
    resized = cv2.resize(bgr, (nw, nh), interpolation=cv2.INTER_AREA)
    canvas = np.full((size, size, 3), 114, dtype=np.uint8)
    pad_x = (size - nw) // 2
    pad_y = (size - nh) // 2
    canvas[pad_y:pad_y + nh, pad_x:pad_x + nw] = resized
    return canvas, scale, pad_x, pad_y


def nms_boxes(boxes, iou_thresh: float = 0.45):
    boxes = sorted(boxes, key=lambda b: b[0], reverse=True)
    kept = []
    while boxes:
        best = boxes.pop(0)
        kept.append(best)
        remain = []
        for cand in boxes:
            ix1, iy1 = max(best[1], cand[1]), max(best[2], cand[2])
            ix2, iy2 = min(best[3], cand[3]), min(best[4], cand[4])
            inter = max(0, ix2 - ix1) * max(0, iy2 - iy1)
            area_a = max(1, (best[3] - best[1]) * (best[4] - best[2]))
            area_b = max(1, (cand[3] - cand[1]) * (cand[4] - cand[2]))
            iou = inter / max(area_a + area_b - inter, 1)
            iomin = inter / min(area_a, area_b)
            if iou <= iou_thresh and iomin <= 0.60:
                remain.append(cand)
        boxes = remain
    return kept


def main():
    base = Path("/home/xilinx/jupyter_notebooks")
    bit_path = base / "pynq_rgb_yolo.bit"
    img_path = Path(sys.argv[1]) if len(sys.argv) > 1 else (base / "test_road.jpg")
    conf_thresh = float(sys.argv[2]) if len(sys.argv) > 2 else 0.42

    ol = Overlay(str(bit_path))
    dma_send = ol.axi_dma_0.sendchannel
    dma_recv = ol.axi_dma_0.recvchannel

    in_buf = allocate(shape=(IMG_SIZE * IMG_SIZE,), dtype=np.uint32)
    out_buf = allocate(shape=(64,), dtype=np.uint32)

    bgr = cv2.imread(str(img_path))
    orig_h, orig_w = bgr.shape[:2]

    t0 = time.monotonic()
    canvas_bgr, scale, pad_x, pad_y = letterbox_bgr(bgr, IMG_SIZE)
    rgb = cv2.cvtColor(canvas_bgr, cv2.COLOR_BGR2RGB)
    packed = (rgb[:, :, 0].astype(np.uint32)
              | (rgb[:, :, 1].astype(np.uint32) << 8)
              | (rgb[:, :, 2].astype(np.uint32) << 16))
    np.copyto(in_buf, packed.reshape(-1))

    dma_recv.transfer(out_buf)
    dma_send.transfer(in_buf)
    dma_send.wait()
    dma_recv.wait()
    elapsed_ms = (time.monotonic() - t0) * 1000.0

    raw = np.array(out_buf, dtype=np.uint32).view(np.uint8).reshape(32, 8)
    dets = []
    for row in raw:
        score = float(row[4]) / 255.0
        if score < conf_thresh:
            continue
        x1 = int(np.clip((float(row[0]) - pad_x) / scale, 0, orig_w - 1))
        y1 = int(np.clip((float(row[1]) - pad_y) / scale, 0, orig_h - 1))
        x2 = int(np.clip((float(row[2]) - pad_x) / scale, 0, orig_w - 1))
        y2 = int(np.clip((float(row[3]) - pad_y) / scale, 0, orig_h - 1))
        if (x2 - x1) >= 18 and (y2 - y1) >= 14:
            dets.append((score, x1, y1, x2, y2))

    final_boxes = nms_boxes(dets)
    print(f"Frame inference (ARM + AXI DMA + RISC-V 0x0B + RGB CNN): {elapsed_ms:.2f} ms")
    print(f"Detected {len(final_boxes)} vehicles:")
    for idx, (score, x1, y1, x2, y2) in enumerate(final_boxes, 1):
        print(f"  #{idx}: vehicle  conf={score:.2f}  bbox=({x1}, {y1}, {x2}, {y2})")
        cv2.rectangle(bgr, (x1, y1), (x2, y2), (0, 230, 118), 2)
        cv2.putText(bgr, f"vehicle {score:.2f}", (x1, max(18, y1 - 6)),
                    cv2.FONT_HERSHEY_SIMPLEX, 0.55, (0, 230, 118), 2)

    out_path = base / "pynq_rgb_yolo_result.jpg"
    cv2.imwrite(str(out_path), bgr)
    print(f"Saved result image to {out_path}")


if __name__ == "__main__":
    main()
