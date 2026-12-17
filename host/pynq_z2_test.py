#!/usr/bin/env python3
"""PYNQ-Z2 AXI DMA Multi-Scale Vehicle Detector Test Script."""

import sys
import time
from pathlib import Path
import cv2
import numpy as np
from pynq import Overlay, allocate

TILE_SIZE = 160
TILE_STRIDE = 120


def tile_origins(length: int):
    if length <= TILE_SIZE:
        return [0]
    origins = list(range(0, length - TILE_SIZE + 1, TILE_STRIDE))
    if origins[-1] != length - TILE_SIZE:
        origins.append(length - TILE_SIZE)
    return origins


def merge_and_suppress(boxes, img_size=(1280, 720), min_score=0.40, iou_thresh=0.35):
    """Filter low-confidence noise first, then union-merge overlapping vehicle boxes."""
    img_w, img_h = img_size
    sky_cutoff = int(img_h * 0.32)

    filtered = []
    for cls_id, score, x1, y1, x2, y2 in boxes:
        if score < min_score:
            continue
        w, h = max(0, x2 - x1), max(0, y2 - y1)
        if w < 22 or h < 16:
            continue
        if 0.5 * (y1 + y2) < sky_cutoff:
            continue
        aspect = w / max(h, 1)
        if aspect > 3.2 or aspect < 0.45:
            continue
        filtered.append([cls_id, float(score), int(x1), int(y1), int(x2), int(y2)])

    changed = True
    while changed:
        changed = False
        filtered.sort(key=lambda b: b[1], reverse=True)
        next_boxes = []
        used = [False] * len(filtered)
        for i in range(len(filtered)):
            if used[i]:
                continue
            cur = filtered[i][:]
            used[i] = True
            for j in range(i + 1, len(filtered)):
                if used[j] or filtered[j][0] != cur[0]:
                    continue
                cand = filtered[j]
                ix1, iy1 = max(cur[2], cand[2]), max(cur[3], cand[3])
                ix2, iy2 = min(cur[4], cand[4]), min(cur[5], cand[5])
                inter = max(0, ix2 - ix1) * max(0, iy2 - iy1)
                area_a = max(1, (cur[4] - cur[2]) * (cur[5] - cur[3]))
                area_b = max(1, (cand[4] - cand[2]) * (cand[5] - cand[3]))
                iou = inter / max(area_a + area_b - inter, 1)
                iomin = inter / min(area_a, area_b)

                gap_x = max(0, max(cur[2], cand[2]) - min(cur[4], cand[4]))
                gap_y = max(0, max(cur[3], cand[3]) - min(cur[5], cand[5]))
                ux1, uy1 = min(cur[2], cand[2]), min(cur[3], cand[3])
                ux2, uy2 = max(cur[4], cand[4]), max(cur[5], cand[5])
                uw, uh = ux2 - ux1, uy2 - uy1

                same_car = (
                    gap_x <= 16
                    and gap_y <= 12
                    and uw <= 320
                    and uh <= 240
                    and 0.55 <= (uw / max(uh, 1)) <= 3.1
                )
                if iou > iou_thresh or iomin > 0.50 or same_car:
                    cur[1] = max(cur[1], cand[1])
                    cur[2], cur[3], cur[4], cur[5] = ux1, uy1, ux2, uy2
                    used[j] = True
                    changed = True
            next_boxes.append(cur)
        filtered = next_boxes

    return sorted(filtered, key=lambda b: b[1], reverse=True)


def main():
    base_dir = Path("/home/xilinx/jupyter_notebooks")
    bit_path = base_dir / "pynq_adas_detector.bit"
    img_path = Path(sys.argv[1]) if len(sys.argv) > 1 else (base_dir / "test_road.jpg")
    conf_thresh = float(sys.argv[2]) if len(sys.argv) > 2 else 0.40

    print(f"[1/4] Programming PYNQ-Z2 PL with {bit_path} ...")
    ol = Overlay(str(bit_path))
    print("      Loaded IPs:", list(ol.ip_dict.keys()))

    dma_send = ol.axi_dma_0.sendchannel
    dma_recv = ol.axi_dma_0.recvchannel
    in_buf = allocate(shape=(6400,), dtype=np.uint32)
    out_buf = allocate(shape=(32,), dtype=np.uint32)

    print("[2/4] Running AXI DMA single-tile hardware sanity check ...")
    in_buf[:] = 0
    out_buf[:] = 0xDEADBEEF
    t_dma0 = time.monotonic()
    dma_recv.transfer(out_buf)
    dma_send.transfer(in_buf)
    dma_send.wait()
    dma_recv.wait()
    t_dma_ms = (time.monotonic() - t_dma0) * 1000.0
    print(f"      Single-tile DMA + CNN round-trip OK in {t_dma_ms:.2f} ms")

    if not img_path.exists():
        print(f"[WARN] Test image not found at {img_path}. Upload a road image and pass its path.")
        return

    print(f"[3/4] Running 3-scale CLAHE + FPGA DMA inference on {img_path.name} ...")
    t_start = time.monotonic()
    bgr = cv2.imread(str(img_path))
    orig_h, orig_w = bgr.shape[:2]
    gray = cv2.cvtColor(bgr, cv2.COLOR_BGR2GRAY)
    clahe = cv2.createCLAHE(clipLimit=2.2, tileGridSize=(8, 8))
    gray_eq = clahe.apply(gray)

    raw_boxes = []
    tile_count = 0
    for scale in (1, 2, 3):
        sw, sh = orig_w // scale, orig_h // scale
        scaled = gray_eq if scale == 1 else cv2.resize(gray_eq, (sw, sh), interpolation=cv2.INTER_AREA)
        for ty in tile_origins(sh):
            for tx in tile_origins(sw):
                tile = np.ascontiguousarray(scaled[ty:ty + TILE_SIZE, tx:tx + TILE_SIZE])
                np.copyto(in_buf, np.frombuffer(tile.tobytes(), dtype=np.uint32))

                dma_recv.transfer(out_buf)
                dma_send.transfer(in_buf)
                dma_send.wait()
                dma_recv.wait()
                tile_count += 1

                det_bytes = np.array(out_buf, dtype=np.uint32).view(np.uint8).reshape(16, 8)
                for row in det_bytes:
                    score = float(row[4]) / 255.0
                    if score < conf_thresh:
                        continue
                    cls_id = int(row[5])
                    x1 = int((tx + int(row[0])) * scale)
                    y1 = int((ty + int(row[1])) * scale)
                    x2 = int((tx + int(row[2])) * scale)
                    y2 = int((ty + int(row[3])) * scale)
                    raw_boxes.append((cls_id, score, x1, y1, x2, y2))

    merged = merge_and_suppress(raw_boxes, img_size=(orig_w, orig_h), min_score=conf_thresh)
    elapsed = time.monotonic() - t_start

    print(f"[4/4] Done: {tile_count} multi-scale tiles in {elapsed:.3f} s ({elapsed/max(1,tile_count)*1000:.2f} ms/tile)")
    print(f"      Detected {len(merged)} vehicles (conf >= {conf_thresh:.2f}):")
    for idx, (cls_id, score, x1, y1, x2, y2) in enumerate(merged, 1):
        print(f"      #{idx}: vehicle  conf={score:.2f}  bbox=({x1}, {y1}, {x2}, {y2})")
        cv2.rectangle(bgr, (x1, y1), (x2, y2), (0, 230, 118), 2)
        cv2.putText(bgr, f"vehicle {score:.2f}", (x1, max(18, y1 - 6)),
                    cv2.FONT_HERSHEY_SIMPLEX, 0.55, (0, 230, 118), 2)

    out_img = base_dir / "pynq_result.jpg"
    cv2.imwrite(str(out_img), bgr)
    print(f"      Saved annotated output to {out_img}")


if __name__ == "__main__":
    main()