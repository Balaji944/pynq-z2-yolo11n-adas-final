#!/usr/bin/env python3
"""Streamlit ADAS Dashboard for YOLOv11n on PYNQ-Z2 INT8 PL @ 100 MHz (Image + Video modes)."""
import csv
import json
import re
import shutil
import socket
import struct
import subprocess
import tempfile
import time
from pathlib import Path

import cv2
import numpy as np
import pandas as pd
import plotly.graph_objects as go
import streamlit as st
import torch
import torch.nn as nn
from ultralytics import YOLO

BOX_COLORS = {
    "Car": (60, 76, 231),
    "Truck": (34, 126, 230),
    "Bus": (18, 156, 243),
    "Motorcycle": (204, 113, 46),
    "Vehicle": (60, 76, 231),
}

ROOT = Path(__file__).resolve().parent.parent
META_PATH = ROOT / "runs" / "yolov8_int8_preview" / "pynq_int8_package" / "meta.json"
VIDEO_OUT_DIR = ROOT / "video_experiment" / "output_videos"
VIDEO_LOG_DIR = ROOT / "video_experiment" / "logs"


def recv_exact(conn: socket.socket, n: int) -> bytearray:
    buf = bytearray(n)
    view = memoryview(buf)
    got = 0
    while got < n:
        r = conn.recv_into(view[got:], min(65536, n - got))
        if not r:
            raise EOFError("PYNQ-Z2 server disconnected")
        got += r
    return buf


def find_peak_preserving_scale(t: torch.Tensor) -> float:
    flat = t.detach().float().abs().reshape(-1)
    if flat.numel() == 0:
        return 1e-4
    if flat.numel() > 150_000:
        flat = flat[:: max(1, flat.numel() // 150_000)]
    p9999 = float(torch.quantile(flat, 0.9999).item())
    amax = float(flat.max().item())
    base = max(p9999, amax * 0.92, 1e-5)
    best_sc, best_mse = base / 127.0, float("inf")
    for alpha in (0.95, 0.98, 1.00):
        sc = max((base * alpha) / 127.0, 1e-6)
        q = torch.round(flat / sc).clamp(-128, 127) * sc
        mse = float(((flat - q) ** 2).mean().item())
        if mse < best_mse:
            best_mse, best_sc = mse, sc
    return best_sc


class PynqRpcStats:
    def __init__(self, sock: socket.socket):
        self.sock = sock
        self.reset_frame()

    def reset_frame(self):
        self.tiles = 0
        self.pl_dma_us = 0
        self.rpc_wall_s = 0.0
        self.tx_bytes = 0
        self.rx_bytes = 0


class PLConvSiluRpcRunner(nn.Module):
    def __init__(
        self,
        orig_conv: nn.Conv2d,
        in_scale: float,
        conv_scale: float,
        out_scale: float,
        rpc: PynqRpcStats,
        layer_name: str,
    ):
        super().__init__()
        self.rpc = rpc
        self.layer_name = layer_name
        self.stride = orig_conv.stride[0]
        self.ksize = orig_conv.kernel_size[0]
        self.in_scale = float(in_scale)
        self.out_scale = float(out_scale)

        w = orig_conv.weight.detach().cpu().float()
        b = orig_conv.bias.detach().cpu().float() if orig_conv.bias is not None else torch.zeros(w.shape[0])
        o_ch, i_ch, kh, kw = w.shape
        w_scales = torch.empty(o_ch, dtype=torch.float32)
        qw = torch.empty_like(w, dtype=torch.int8)
        for oc in range(o_ch):
            wc = w[oc]
            cmax = max(float(wc.abs().max().item()), 1e-8)
            best_ws, best_err = cmax / 127.0, float("inf")
            for alpha in (0.94, 0.97, 1.00):
                ws = max((cmax * alpha) / 127.0, 1e-12)
                qc = torch.round(wc / ws).clamp(-127, 127)
                err = float(((wc - qc * ws) ** 2).mean().item())
                if err < best_err:
                    best_err, best_ws = err, ws
            w_scales[oc] = best_ws
            qw[oc] = torch.round(wc / best_ws).clamp(-127, 127).to(torch.int8)

        qb = torch.round(b / (self.in_scale * w_scales)).clamp(-(1 << 31), (1 << 31) - 1).to(torch.int32)
        qr = (
            torch.round((self.in_scale * w_scales / max(conv_scale, 1e-12)) * (1 << 24))
            .clamp(0, (1 << 31) - 1)
            .to(torch.uint32)
        )

        i_pad = ((i_ch + 3) // 4) * 4
        w_tmp = np.zeros((o_ch, kh, kw, i_pad), dtype=np.int8)
        w_tmp[:, :, :, :i_ch] = qw.permute(0, 2, 3, 1).numpy()
        # Match RTL w_rd_addr = ((oc * cin_groups + icg) * k_taps) + tap_idx -> (oc, icg, kh, kw, 4)
        self.w_nhwc = np.ascontiguousarray(w_tmp.reshape(o_ch, kh, kw, i_pad // 4, 4).transpose(0, 3, 1, 2, 4))
        self.b_u32 = np.ascontiguousarray(qb.numpy()).view(np.uint32)
        self.r_u32 = np.ascontiguousarray(qr.numpy()).view(np.uint32)

        lut = np.zeros(256, dtype=np.int8)
        for idx in range(256):
            q_in = idx if idx < 128 else idx - 256
            x = q_in * conv_scale
            y = x / (1.0 + np.exp(-np.clip(x, -20.0, 20.0)))
            lut[idx] = np.int8(np.clip(round(y / max(self.out_scale, 1e-12)), -128, 127))
        self.lut_u32 = np.ascontiguousarray(lut).view(np.uint32)

    def _run_pl_tile(self, q_nhwc_pad: np.ndarray, oc0: int, oc1: int) -> np.ndarray:
        h_in, w_in, c_pad = q_nhwc_pad.shape
        c_out = oc1 - oc0
        in_u32 = np.ascontiguousarray(q_nhwc_pad.reshape(-1)).view(np.uint32)
        w_u32 = np.ascontiguousarray(self.w_nhwc[oc0:oc1].reshape(-1)).view(np.uint32)

        hdr = np.array(
            [
                (h_in << 24) | (w_in << 16) | (c_pad << 8) | c_out,
                (1 << 15) | (int(self.ksize == 3) << 14) | (int(self.stride == 2) << 13),
                in_u32.size * 4,
                w_u32.size * 4,
            ],
            dtype=np.uint32,
        )

        pkt = np.concatenate(
            [hdr, in_u32, w_u32, self.b_u32[oc0:oc1], self.r_u32[oc0:oc1], self.lut_u32]
        ).astype("<u4", copy=False)
        out_h = (h_in // 2) if self.stride == 2 else h_in
        out_w = (w_in // 2) if self.stride == 2 else w_in
        c_out_pad = ((c_out + 3) // 4) * 4
        out_words = out_h * out_w * (c_out_pad // 4)

        req = struct.pack("<II", pkt.size, out_words) + pkt.tobytes()
        t0 = time.monotonic()
        self.rpc.sock.sendall(req)
        resp_hdr = recv_exact(self.rpc.sock, 12)
        status, body_len, dma_us = struct.unpack("<III", resp_hdr)
        body = recv_exact(self.rpc.sock, body_len)
        self.rpc.rpc_wall_s += time.monotonic() - t0
        self.rpc.tx_bytes += len(req)
        self.rpc.rx_bytes += 12 + body_len

        if status != 1:
            raise RuntimeError(f"PYNQ error on {self.layer_name}: {body.decode('utf-8', errors='replace')}")

        self.rpc.tiles += 1
        self.rpc.pl_dma_us += dma_us
        return np.frombuffer(body, dtype=np.int8).reshape(out_h, out_w, c_out_pad)[:, :, :c_out].copy()

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        _, c_in, h_in, w_in = x.shape
        q_in = torch.round(x / self.in_scale).clamp(-128, 127).to(torch.int8)
        c_pad = ((c_in + 3) // 4) * 4
        nhwc = np.zeros((h_in, w_in, c_pad), dtype=np.int8)
        nhwc[:, :, :c_in] = q_in[0].permute(1, 2, 0).cpu().numpy()

        total_oc = self.b_u32.size
        words_per_oc = (c_pad // 4) * (9 if self.ksize == 3 else 1)
        max_oc = max(4, min(252, (36000 // max(1, words_per_oc)) & ~3))

        oc_chunks = []
        for oc0 in range(0, total_oc, max_oc):
            oc1 = min(total_oc, oc0 + max_oc)
            c_out_pad = ((oc1 - oc0 + 3) // 4) * 4
            wpp = max(c_pad // 4, c_out_pad // 4)

            tile_w = min(w_in, 64)
            while tile_w > 2 and (tile_w + 2) * 4 * wpp > 7600:
                tile_w -= 2
            sub_w_max = tile_w if tile_w == w_in else (tile_w + 2)
            max_sub_h = min(128, 7600 // max(1, sub_w_max * wpp))
            tile_h = h_in if h_in <= max_sub_h else max(2, (max_sub_h - 2) & ~1)

            row_strips = []
            for y0 in range(0, h_in, tile_h):
                y1 = min(h_in, y0 + tile_h)
                if self.ksize == 3:
                    pad_t = (2 if self.stride == 2 else 1) if y0 > 0 else 0
                    pad_b = 0 if (self.stride == 2 or y1 >= h_in) else 1
                else:
                    pad_t, pad_b = 0, 0

                col_strips = []
                for x0 in range(0, w_in, tile_w):
                    x1 = min(w_in, x0 + tile_w)
                    if self.ksize == 3:
                        pad_l = (2 if self.stride == 2 else 1) if x0 > 0 else 0
                        pad_r = 0 if (self.stride == 2 or x1 >= w_in) else 1
                    else:
                        pad_l, pad_r = 0, 0

                    sub_in = nhwc[y0 - pad_t : y1 + pad_b, x0 - pad_l : x1 + pad_r]
                    sub_out = self._run_pl_tile(sub_in, oc0, oc1)

                    tt = (pad_t // self.stride) if self.stride == 2 else pad_t
                    tb = sub_out.shape[0] - ((pad_b // self.stride) if self.stride == 2 else pad_b)
                    tl = (pad_l // self.stride) if self.stride == 2 else pad_l
                    tr = sub_out.shape[1] - ((pad_r // self.stride) if self.stride == 2 else pad_r)
                    col_strips.append(sub_out[tt:tb, tl:tr])

                row_strips.append(np.concatenate(col_strips, axis=1) if len(col_strips) > 1 else col_strips[0])
            oc_chunks.append(np.concatenate(row_strips, axis=0) if len(row_strips) > 1 else row_strips[0])

        out_nhwc = np.concatenate(oc_chunks, axis=2) if len(oc_chunks) > 1 else oc_chunks[0]
        return torch.from_numpy(out_nhwc.transpose(2, 0, 1)).unsqueeze(0).float() * self.out_scale


def load_meta():
    meta = json.loads(META_PATH.read_text(encoding="utf-8-sig"))
    allowed = {int(k): v for k, v in meta["allowed_classes"].items()}
    imgsz = int(meta["imgsz"])
    weights = ROOT / Path(meta["base_weights"]).name
    return allowed, imgsz, weights


def extract_dets(res, allowed, conf_thr):
    dets = []
    if res.boxes is not None:
        for box in res.boxes:
            cid = int(box.cls[0].item())
            conf = float(box.conf[0].item())
            if conf < conf_thr or (allowed and cid not in allowed):
                continue
            lbl = allowed.get(cid, "Vehicle")
            x1, y1, x2, y2 = map(int, box.xyxy[0].tolist())
            dets.append({"Class": lbl, "Confidence": round(conf, 3), "BBox": [x1, y1, x2, y2]})
    return dets


def draw_detections(img_bgr, dets, title):
    vis = img_bgr.copy()
    for d in dets:
        lbl = d["Class"]
        conf = d["Confidence"]
        x1, y1, x2, y2 = d["BBox"]
        col = BOX_COLORS.get(lbl, (60, 76, 231))
        cv2.rectangle(vis, (x1, y1), (x2, y2), col, 2)
        tag = f"{lbl} {conf:.2f}"
        (tw, th), _ = cv2.getTextSize(tag, cv2.FONT_HERSHEY_SIMPLEX, 0.55, 2)
        ty1 = max(th + 6, y1)
        cv2.rectangle(vis, (x1, ty1 - th - 6), (x1 + tw + 6, ty1), col, -1)
        cv2.putText(vis, tag, (x1 + 3, ty1 - 4), cv2.FONT_HERSHEY_SIMPLEX, 0.55, (255, 255, 255), 2)
    bar = np.full((42, vis.shape[1], 3), 24, dtype=np.uint8)
    cv2.putText(bar, f"{title} ({len(dets)} vehicles)", (12, 28), cv2.FONT_HERSHEY_SIMPLEX, 0.72, (240, 240, 240), 2)
    return np.vstack([bar, vis])


def bbox_iou(a, b):
    ax1, ay1, ax2, ay2 = a
    bx1, by1, bx2, by2 = b
    ix1, iy1 = max(ax1, bx1), max(ay1, by1)
    ix2, iy2 = min(ax2, bx2), min(ay2, by2)
    inter = max(0, ix2 - ix1) * max(0, iy2 - iy1)
    if inter == 0:
        return 0.0
    area_a = max(0, ax2 - ax1) * max(0, ay2 - ay1)
    area_b = max(0, bx2 - bx1) * max(0, by2 - by1)
    denom = area_a + area_b - inter
    return float(inter / denom) if denom > 0 else 0.0


def match_detections(fp32_dets, pl_dets, match_iou=0.50):
    pairs = []
    for i, fd in enumerate(fp32_dets):
        for j, pd_ in enumerate(pl_dets):
            iou = bbox_iou(fd["BBox"], pd_["BBox"])
            if iou >= match_iou:
                pairs.append((iou, i, j))
    pairs.sort(key=lambda x: x[0], reverse=True)

    used_fp, used_pl = set(), set()
    tp_same, cls_flip = 0, 0
    ious = []
    for iou, i, j in pairs:
        if i in used_fp or j in used_pl:
            continue
        used_fp.add(i)
        used_pl.add(j)
        ious.append(iou)
        if fp32_dets[i]["Class"] == pl_dets[j]["Class"]:
            tp_same += 1
        else:
            cls_flip += 1

    matched = tp_same + cls_flip
    fp = len(pl_dets) - matched
    fn = len(fp32_dets) - matched
    return {
        "tp_same": tp_same,
        "cls_flip": cls_flip,
        "matched": matched,
        "fp": fp,
        "fn": fn,
        "mean_iou": float(np.mean(ious)) if ious else 0.0,
        "ious": ious,
    }


def collect_offload_hooks(nn_model, stride_sub):
    in_b, conv_b, act_b, hooks = {}, {}, {}, []
    total_conv_silu = 0
    for name, mod in nn_model.named_modules():
        if hasattr(mod, "conv") and isinstance(mod.conv, nn.Conv2d) and isinstance(getattr(mod, "act", None), nn.SiLU):
            total_conv_silu += 1
            if (
                mod.conv.groups == 1
                and mod.conv.in_channels <= 252
                and mod.conv.kernel_size in ((1, 1), (3, 3))
                and mod.conv.kernel_size[0] == mod.conv.kernel_size[1]
                and mod.conv.stride[0] in (1, 2)
                and mod.conv.stride[0] == mod.conv.stride[1]
            ):
                in_b[name], conv_b[name], act_b[name] = [], [], []

                def mk_c(nm):
                    def hk(m, i, o):
                        in_b[nm].append(i[0].detach().cpu().flatten()[::stride_sub])
                        conv_b[nm].append(o.detach().cpu().flatten()[::stride_sub])
                    return hk

                def mk_a(nm):
                    def hk(m, i, o):
                        act_b[nm].append(o.detach().cpu().flatten()[::stride_sub])
                    return hk

                hooks.append(mod.conv.register_forward_hook(mk_c(name)))
                hooks.append(mod.register_forward_hook(mk_a(name)))
    return in_b, conv_b, act_b, hooks, total_conv_silu


def replace_with_pl(nn_model, in_b, conv_b, act_b, rpc):
    offloaded = 0
    for pname, parent in list(nn_model.named_modules()):
        for cname, child in list(parent.named_children()):
            fname = f"{pname}.{cname}" if pname else cname
            if fname in act_b and act_b[fname]:
                child.conv = PLConvSiluRpcRunner(
                    child.conv,
                    find_peak_preserving_scale(torch.cat(in_b[fname])),
                    find_peak_preserving_scale(torch.cat(conv_b[fname])),
                    find_peak_preserving_scale(torch.cat(act_b[fname])),
                    rpc,
                    fname,
                )
                child.act = nn.Identity()
                offloaded += 1
    return offloaded


def run_image_inference(img_path: Path, board_ip: str, port: int, conf_thr: float, iou_thr: float, display_name: str = None):
    allowed, imgsz, weights = load_meta()
    bgr = cv2.imread(str(img_path))
    if bgr is None:
        raise RuntimeError(f"Could not decode image: {display_name or img_path.name}")

    sock = socket.create_connection((board_ip, port), timeout=10.0)
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    sock.settimeout(30.0)
    rpc = PynqRpcStats(sock)

    try:
        yolo = YOLO(str(weights))
        yolo.fuse()
        nn_model = yolo.model.eval()
        in_b, conv_b, act_b, hooks, total_conv_silu = collect_offload_hooks(nn_model, stride_sub=4)

        t_cal = time.monotonic()
        with torch.inference_mode():
            fp32_res = yolo.predict(bgr, imgsz=imgsz, conf=conf_thr, iou=iou_thr, verbose=False)[0]
        cal_s = time.monotonic() - t_cal
        for h in hooks:
            h.remove()

        offloaded = replace_with_pl(nn_model, in_b, conv_b, act_b, rpc)

        t0 = time.monotonic()
        with torch.inference_mode():
            pl_res = yolo.predict(bgr, imgsz=imgsz, conf=conf_thr, iou=iou_thr, verbose=False)[0]
        total_s = time.monotonic() - t0

        fp32_dets = extract_dets(fp32_res, allowed, conf_thr)
        pl_dets = extract_dets(pl_res, allowed, conf_thr)
        fp32_panel = draw_detections(bgr, fp32_dets, f"FP32 PC Baseline ({weights.name}, {imgsz}px)")
        pl_panel = draw_detections(bgr, pl_dets, f"PYNQ-Z2 INT8 PL @ 100MHz ({offloaded}/{total_conv_silu} Conv+SiLU)")

        pl_dma_s = rpc.pl_dma_us / 1e6
        net_oh_s = max(0.0, rpc.rpc_wall_s - pl_dma_s)
        cpu_rem_s = max(0.0, total_s - rpc.rpc_wall_s)

        return {
            "image": display_name or img_path.name,
            "imgsz": imgsz,
            "conf": conf_thr,
            "offloaded": f"{offloaded}/{total_conv_silu}",
            "fp32_rgb": cv2.cvtColor(fp32_panel, cv2.COLOR_BGR2RGB),
            "pl_rgb": cv2.cvtColor(pl_panel, cv2.COLOR_BGR2RGB),
            "fp32_dets": fp32_dets,
            "pl_dets": pl_dets,
            "cal_s": cal_s,
            "tiles": rpc.tiles,
            "pl_dma_s": pl_dma_s,
            "ms_per_tile": (pl_dma_s / max(1, rpc.tiles)) * 1000.0,
            "net_oh_s": net_oh_s,
            "tx_mb": rpc.tx_bytes / 1e6,
            "rx_mb": rpc.rx_bytes / 1e6,
            "cpu_rem_s": cpu_rem_s,
            "total_s": total_s,
        }
    finally:
        try:
            sock.sendall(struct.pack("<II", 0, 0))
        except Exception:
            pass
        sock.close()


def probe_video_bytes(data: bytes, suffix: str):
    tmp_path = None
    try:
        with tempfile.NamedTemporaryFile(delete=False, suffix=suffix) as tmp:
            tmp.write(data)
            tmp_path = Path(tmp.name)
        cap = cv2.VideoCapture(str(tmp_path))
        if not cap.isOpened():
            return None
        w = int(cap.get(cv2.CAP_PROP_FRAME_WIDTH))
        h = int(cap.get(cv2.CAP_PROP_FRAME_HEIGHT))
        fps = float(cap.get(cv2.CAP_PROP_FPS) or 0.0)
        nframes = int(cap.get(cv2.CAP_PROP_FRAME_COUNT) or 0)
        cap.release()
        if w <= 0 or h <= 0:
            return None
        dur_s = (nframes / fps) if (nframes > 0 and fps > 0) else 0.0
        return {"width": w, "height": h, "fps": fps, "frames": nframes, "duration_s": dur_s}
    finally:
        if tmp_path is not None:
            tmp_path.unlink(missing_ok=True)


def transcode_to_h264(src_mp4: Path, dst_mp4: Path) -> bool:
    ffmpeg_bin = shutil.which("ffmpeg")
    if not ffmpeg_bin:
        return False
    cmd = [
        ffmpeg_bin,
        "-y",
        "-i",
        str(src_mp4),
        "-c:v",
        "libx264",
        "-pix_fmt",
        "yuv420p",
        "-movflags",
        "+faststart",
        "-an",
        str(dst_mp4),
    ]
    try:
        proc = subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=180)
        return proc.returncode == 0 and dst_mp4.exists() and dst_mp4.stat().st_size > 0
    except Exception:
        return False


def encode_preview_jpeg(bgr_img: np.ndarray, max_w: int = 1440) -> bytes:
    h, w = bgr_img.shape[:2]
    if w > max_w:
        scale = max_w / float(w)
        bgr_img = cv2.resize(bgr_img, (max_w, max(1, int(round(h * scale)))), interpolation=cv2.INTER_AREA)
    ok, buf = cv2.imencode(".jpg", bgr_img, [cv2.IMWRITE_JPEG_QUALITY, 86])
    return buf.tobytes() if ok else b""


def run_video_inference(
    video_path: Path,
    display_name: str,
    board_ip: str,
    port: int,
    conf_thr: float,
    iou_thr: float,
    sample_fps: float,
    max_frames: int,
    calib_frames: int,
    out_fps: float,
    progress_cb=None,
):
    allowed, imgsz, weights = load_meta()
    VIDEO_OUT_DIR.mkdir(parents=True, exist_ok=True)
    VIDEO_LOG_DIR.mkdir(parents=True, exist_ok=True)

    safe_stem = re.sub(r"[^A-Za-z0-9._-]+", "_", Path(display_name).stem).strip("_") or "uploaded_video"
    raw_mp4 = VIDEO_OUT_DIR / f"{safe_stem}_pynq_compare.mp4"
    h264_mp4 = VIDEO_OUT_DIR / f"{safe_stem}_pynq_compare_h264.mp4"
    csv_path = VIDEO_LOG_DIR / f"{safe_stem}_metrics.csv"

    cap = cv2.VideoCapture(str(video_path))
    if not cap.isOpened():
        raise RuntimeError(f"Failed to open video: {display_name}")

    src_fps = float(cap.get(cv2.CAP_PROP_FPS) or 0.0)
    eff_fps = src_fps if src_fps > 0.1 else 30.0
    frame_step = max(1, int(round(eff_fps / max(0.1, sample_fps))))

    sampled = []
    cur_idx = 0
    try:
        while len(sampled) < max_frames:
            if not cap.grab():
                break
            if cur_idx % frame_step == 0:
                ok, bgr = cap.retrieve()
                if ok and bgr is not None:
                    ok_enc, jbuf = cv2.imencode(".jpg", bgr, [cv2.IMWRITE_JPEG_QUALITY, 95])
                    if ok_enc:
                        sampled.append((cur_idx, cur_idx / eff_fps, jbuf.tobytes()))
            cur_idx += 1
    finally:
        cap.release()

    if not sampled:
        raise RuntimeError("No readable video frames could be extracted from this file.")

    sock = socket.create_connection((board_ip, port), timeout=10.0)
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    sock.settimeout(30.0)
    rpc = PynqRpcStats(sock)
    writer = None

    try:
        yolo_fp32 = YOLO(str(weights))
        yolo_fp32.fuse()

        yolo_pl = YOLO(str(weights))
        yolo_pl.fuse()
        nn_model = yolo_pl.model.eval()
        in_b, conv_b, act_b, hooks, total_conv_silu = collect_offload_hooks(nn_model, stride_sub=16)

        n_cal = min(calib_frames, len(sampled))
        if progress_cb:
            progress_cb(0.0, f"Running one-time static PTQ calibration on {n_cal} frames...", None)

        t_cal = time.monotonic()
        with torch.inference_mode():
            for _, _, jbytes in sampled[:n_cal]:
                cf = cv2.imdecode(np.frombuffer(jbytes, dtype=np.uint8), cv2.IMREAD_COLOR)
                yolo_pl.predict(cf, imgsz=imgsz, conf=conf_thr, iou=iou_thr, verbose=False)
        for h in hooks:
            h.remove()
        offloaded = replace_with_pl(nn_model, in_b, conv_b, act_b, rpc)
        cal_s = time.monotonic() - t_cal

        rows = []
        preview_frames = []
        tot_fp32, tot_pl, tot_tp_same, tot_flip, tot_fp, tot_fn = 0, 0, 0, 0, 0, 0
        all_ious = []

        with csv_path.open("w", newline="", encoding="utf-8") as cf:
            cw = csv.writer(cf)
            cw.writerow(
                [
                    "frame_idx",
                    "timestamp_s",
                    "fp32_count",
                    "pl_count",
                    "tp_same_cls",
                    "cls_flip",
                    "fp_extra",
                    "fn_miss",
                    "mean_iou",
                    "tiles",
                    "pl_dma_s",
                    "ms_per_tile",
                    "rpc_net_s",
                    "cpu_rem_s",
                    "end_to_end_s",
                ]
            )

            for pos, (fidx, ts_s, jbytes) in enumerate(sampled, 1):
                bgr = cv2.imdecode(np.frombuffer(jbytes, dtype=np.uint8), cv2.IMREAD_COLOR)

                with torch.inference_mode():
                    fp32_res = yolo_fp32.predict(bgr, imgsz=imgsz, conf=conf_thr, iou=iou_thr, verbose=False)[0]

                rpc.reset_frame()
                t0 = time.monotonic()
                with torch.inference_mode():
                    pl_res = yolo_pl.predict(bgr, imgsz=imgsz, conf=conf_thr, iou=iou_thr, verbose=False)[0]
                total_s = time.monotonic() - t0

                fp32_dets = extract_dets(fp32_res, allowed, conf_thr)
                pl_dets = extract_dets(pl_res, allowed, conf_thr)
                m = match_detections(fp32_dets, pl_dets, match_iou=0.50)

                pl_dma_s = rpc.pl_dma_us / 1e6
                net_oh_s = max(0.0, rpc.rpc_wall_s - pl_dma_s)
                cpu_rem_s = max(0.0, total_s - rpc.rpc_wall_s)
                ms_tile = (pl_dma_s / max(1, rpc.tiles)) * 1000.0

                fp32_panel = draw_detections(bgr, fp32_dets, f"FP32 t={ts_s:.1f}s")
                pl_panel = draw_detections(
                    bgr, pl_dets, f"PYNQ-Z2 PL @100MHz ({offloaded}/{total_conv_silu}) t={ts_s:.1f}s"
                )
                combined = np.hstack([fp32_panel, pl_panel])

                if writer is None:
                    ho, wo = combined.shape[:2]
                    writer = cv2.VideoWriter(str(raw_mp4), cv2.VideoWriter_fourcc(*"mp4v"), float(out_fps), (wo, ho))
                writer.write(combined)

                prev_jpg = encode_preview_jpeg(combined)
                preview_frames.append(prev_jpg)

                row = {
                    "frame_idx": fidx,
                    "timestamp_s": round(ts_s, 2),
                    "fp32_count": len(fp32_dets),
                    "pl_count": len(pl_dets),
                    "tp_same_cls": m["tp_same"],
                    "cls_flip": m["cls_flip"],
                    "fp_extra": m["fp"],
                    "fn_miss": m["fn"],
                    "mean_iou": round(m["mean_iou"], 3),
                    "tiles": rpc.tiles,
                    "pl_dma_s": round(pl_dma_s, 3),
                    "ms_per_tile": round(ms_tile, 2),
                    "rpc_net_s": round(net_oh_s, 3),
                    "cpu_rem_s": round(cpu_rem_s, 3),
                    "end_to_end_s": round(total_s, 3),
                }
                rows.append(row)
                cw.writerow(list(row.values()))
                cf.flush()

                tot_fp32 += len(fp32_dets)
                tot_pl += len(pl_dets)
                tot_tp_same += m["tp_same"]
                tot_flip += m["cls_flip"]
                tot_fp += m["fp"]
                tot_fn += m["fn"]
                all_ious.extend(m["ious"])

                if progress_cb:
                    progress_cb(
                        pos / len(sampled),
                        f"Frame {pos}/{len(sampled)} (t={ts_s:.1f}s) · FP32={len(fp32_dets)} PL={len(pl_dets)} · "
                        f"PL+DMA={pl_dma_s:.2f}s · Total={total_s:.2f}s",
                        prev_jpg,
                    )

        if writer is not None:
            writer.release()
            writer = None

        is_h264 = transcode_to_h264(raw_mp4, h264_mp4)
        play_mp4 = h264_mp4 if is_h264 else raw_mp4

        tot_matched = tot_tp_same + tot_flip
        prec = (tot_matched / tot_pl) if tot_pl > 0 else (1.0 if tot_fp32 == 0 else 0.0)
        rec = (tot_matched / tot_fp32) if tot_fp32 > 0 else (1.0 if tot_pl == 0 else 0.0)
        f1 = (2 * prec * rec / (prec + rec)) if (prec + rec) > 0 else 0.0

        return {
            "video": display_name,
            "frames": len(rows),
            "frame_step": frame_step,
            "src_fps": round(eff_fps, 2),
            "sample_fps": round(eff_fps / frame_step, 2),
            "conf": conf_thr,
            "offloaded": f"{offloaded}/{total_conv_silu}",
            "cal_s": cal_s,
            "calib_frames": n_cal,
            "tot_fp32": tot_fp32,
            "tot_pl": tot_pl,
            "tot_tp_same": tot_tp_same,
            "tot_flip": tot_flip,
            "tot_fp": tot_fp,
            "tot_fn": tot_fn,
            "precision": prec,
            "recall": rec,
            "f1": f1,
            "mean_iou": float(np.mean(all_ious)) if all_ious else 0.0,
            "avg_dma_s": float(np.mean([r["pl_dma_s"] for r in rows])),
            "avg_net_s": float(np.mean([r["rpc_net_s"] for r in rows])),
            "avg_total_s": float(np.mean([r["end_to_end_s"] for r in rows])),
            "rows": rows,
            "preview_frames": preview_frames,
            "play_mp4": str(play_mp4),
            "raw_mp4": str(raw_mp4),
            "is_h264": is_h264,
            "csv_path": str(csv_path),
        }
    finally:
        if writer is not None:
            writer.release()
        try:
            sock.sendall(struct.pack("<II", 0, 0))
        except Exception:
            pass
        sock.close()


def render_image_results(res):
    c1, c2, c3, c4, c5 = st.columns(5)
    c1.metric("Vehicles (PL vs FP32)", f"{len(res['pl_dets'])} / {len(res['fp32_dets'])}")
    c2.metric("PL + DMA Time", f"{res['pl_dma_s']:.2f} s", f"{res['ms_per_tile']:.2f} ms/tile")
    c3.metric("End-to-End (excl. cal)", f"{res['total_s']:.2f} s", f"Cal: {res['cal_s']:.2f} s")
    c4.metric("RPC / Net Overhead", f"{res['net_oh_s']:.2f} s", f"{res['tx_mb'] + res['rx_mb']:.1f} MB")
    c5.metric("Offloaded Layers", res["offloaded"], f"{res['tiles']} tiles @ 100 MHz")

    img_l, img_r = st.columns(2)
    with img_l:
        st.image(res["fp32_rgb"], caption="FP32 Baseline (PC)", use_container_width=True)
    with img_r:
        st.image(res["pl_rgb"], caption="PYNQ-Z2 INT8 PL @ 100 MHz", use_container_width=True)

    det_col, time_col = st.columns([1.1, 1.0])
    with det_col:
        st.subheader("PYNQ-Z2 INT8 PL Detections")
        if res["pl_dets"]:
            st.dataframe(pd.DataFrame(res["pl_dets"]), use_container_width=True, hide_index=True)
        else:
            st.write("No vehicles above threshold.")

    with time_col:
        st.subheader("Latency Breakdown (excl. Calibration)")
        breakdown = pd.DataFrame(
            {
                "Stage": ["On-Board PL + DMA", "Ethernet + Server RPC", "PC Remaining (DFL/NMS)"],
                "Seconds": [res["pl_dma_s"], res["net_oh_s"], res["cpu_rem_s"]],
            }
        )
        fig = go.Figure(
            go.Bar(
                x=breakdown["Stage"],
                y=breakdown["Seconds"],
                text=[f"{v:.2f}s" for v in breakdown["Seconds"]],
                textposition="auto",
            )
        )
        fig.update_layout(height=260, margin=dict(l=10, r=10, t=20, b=10), yaxis_title="Seconds")
        st.plotly_chart(fig, use_container_width=True)

    if st.session_state.history:
        st.subheader("Image Session Run History")
        st.dataframe(pd.DataFrame(st.session_state.history), use_container_width=True, hide_index=True)


def render_video_results(vres):
    c1, c2, c3, c4, c5, c6 = st.columns(6)
    c1.metric("Frames Sampled", f"{vres['frames']}", f"~{vres['sample_fps']:.2f} FPS (step {vres['frame_step']})")
    c2.metric("Boxes (PL / FP32)", f"{vres['tot_pl']} / {vres['tot_fp32']}", f"{vres['tot_flip']} cls flips")
    c3.metric("Box-Match F1 (vs FP32)", f"{vres['f1']*100:.1f}%", f"IoU avg {vres['mean_iou']:.2f}")
    c4.metric("Avg PL + DMA", f"{vres['avg_dma_s']:.2f} s", f"{vres['offloaded']} layers")
    c5.metric("Avg End-to-End", f"{vres['avg_total_s']:.2f} s", f"Net avg {vres['avg_net_s']:.2f} s")
    c6.metric("Static Cal (1-time)", f"{vres['cal_s']:.2f} s", f"{vres['calib_frames']} frames")

    st.subheader("Side-by-Side Video Output")
    play_path = Path(vres["play_mp4"])
    if vres["is_h264"] and play_path.exists():
        vid_payload = play_path.read_bytes() if play_path.stat().st_size < 100 * 1024 * 1024 else str(play_path)
        st.video(vid_payload)
    else:
        st.info(
            "Comparison video saved using OpenCV `mp4v` (ffmpeg was not found on PATH for H.264 browser transcoding). "
            "Use the **Frame Scrubber** below for inline inspection, or download the `.mp4` and open it in VLC."
        )

    dl1, dl2 = st.columns(2)
    if play_path.exists():
        with dl1:
            st.download_button(
                label="Download Comparison Video (.mp4)",
                data=play_path.read_bytes(),
                file_name=play_path.name,
                mime="video/mp4",
                use_container_width=True,
            )
    csv_file = Path(vres["csv_path"])
    if csv_file.exists():
        with dl2:
            st.download_button(
                label="Download Frame Metrics (.csv)",
                data=csv_file.read_bytes(),
                file_name=csv_file.name,
                mime="text/csv",
                use_container_width=True,
            )
    st.caption(f"Saved video: `{vres['play_mp4']}` · Metrics CSV: `{vres['csv_path']}`")

    if vres["preview_frames"]:
        st.subheader("Frame Scrubber (FP32 vs. PYNQ-Z2 INT8 PL)")
        n_prev = len(vres["preview_frames"])
        idx = st.slider("Inspect Sampled Frame", min_value=1, max_value=n_prev, value=1, step=1) - 1 if n_prev > 1 else 0
        row = vres["rows"][idx]
        st.image(
            vres["preview_frames"][idx],
            caption=(
                f"Frame #{row['frame_idx']} (t={row['timestamp_s']}s) | "
                f"FP32={row['fp32_count']} PL={row['pl_count']} | "
                f"TP={row['tp_same_cls']} Flips={row['cls_flip']} FP={row['fp_extra']} FN={row['fn_miss']} | "
                f"PL+DMA={row['pl_dma_s']}s Total={row['end_to_end_s']}s"
            ),
            use_container_width=True,
        )

    df_rows = pd.DataFrame(vres["rows"])
    st.subheader("Per-Frame Latency Breakdown")
    fig = go.Figure()
    x_lbl = [f"F{r['frame_idx']} ({r['timestamp_s']}s)" for r in vres["rows"]]
    fig.add_trace(go.Bar(name="PL + DMA (s)", x=x_lbl, y=df_rows["pl_dma_s"]))
    fig.add_trace(go.Bar(name="Ethernet + RPC (s)", x=x_lbl, y=df_rows["rpc_net_s"]))
    fig.add_trace(go.Bar(name="PC Remaining (s)", x=x_lbl, y=df_rows["cpu_rem_s"]))
    fig.update_layout(barmode="stack", height=280, margin=dict(l=10, r=10, t=20, b=10), yaxis_title="Seconds")
    st.plotly_chart(fig, use_container_width=True)

    st.subheader("Per-Frame Detection Parity & Timing")
    st.dataframe(df_rows, use_container_width=True, hide_index=True)

    if st.session_state.video_history:
        st.subheader("Video Session Run History")
        st.dataframe(pd.DataFrame(st.session_state.video_history), use_container_width=True, hide_index=True)


def main():
    st.set_page_config(page_title="PYNQ-Z2 YOLOv11n ADAS Dashboard", layout="wide")
    st.title("PYNQ-Z2 YOLOv11n ADAS Hardware Acceleration Dashboard")
    st.caption(
        "Dense INT8 Conv2D+SiLU tiles executed on PYNQ-Z2 PL @ 100 MHz via AXI DMA RPC · "
        "Host calibration, DFL, and NMS on PC"
    )

    if "history" not in st.session_state:
        st.session_state.history = []
    if "last_run" not in st.session_state:
        st.session_state.last_run = None
    if "video_history" not in st.session_state:
        st.session_state.video_history = []
    if "last_video_run" not in st.session_state:
        st.session_state.last_video_run = None
    if "video_meta_cache" not in st.session_state:
        st.session_state.video_meta_cache = {}

    with st.sidebar:
        st.header("Target & Thresholds")
        board_ip = st.text_input("PYNQ-Z2 IP", value="192.168.2.99")
        port = st.number_input("Tile Server Port", min_value=1024, max_value=65535, value=5555, step=1)
        conf_thr = st.slider("Confidence Threshold", min_value=0.05, max_value=0.80, value=0.25, step=0.05)
        iou_thr = st.slider("NMS IoU Threshold", min_value=0.20, max_value=0.80, value=0.50, step=0.05)

        st.header("Input Mode")
        input_mode = st.radio("Select Mode", ["Image Upload", "Video Upload"], horizontal=True)

        uploaded_image = None
        uploaded_video = None
        run_image_btn = False
        run_video_btn = False
        sample_fps, max_frames, calib_frames, out_fps = 1.0, 10, 5, 2.0

        if input_mode == "Image Upload":
            st.header("Image Source")
            uploaded_image = st.file_uploader(
                "Upload Image from Laptop",
                type=["jpg", "jpeg", "png", "bmp", "webp"],
                key="image_uploader",
            )
            if uploaded_image is not None:
                st.image(uploaded_image.getvalue(), caption=uploaded_image.name, use_container_width=True)
            run_image_btn = st.button(
                "Run Image Inference on PYNQ-Z2", type="primary", disabled=(uploaded_image is None)
            )
        else:
            st.header("Video Source")
            uploaded_video = st.file_uploader(
                "Upload Video from Laptop",
                type=["mp4", "avi", "mov", "mkv", "m4v"],
                key="video_uploader",
            )
            vmeta = None
            if uploaded_video is not None:
                cache_key = (uploaded_video.name, len(uploaded_video.getvalue()))
                if cache_key not in st.session_state.video_meta_cache:
                    suf = Path(uploaded_video.name).suffix.lower() or ".mp4"
                    st.session_state.video_meta_cache[cache_key] = probe_video_bytes(uploaded_video.getvalue(), suf)
                vmeta = st.session_state.video_meta_cache[cache_key]
                if vmeta is not None:
                    dur_txt = f"{vmeta['duration_s']:.1f} s" if vmeta["duration_s"] > 0 else "unknown"
                    st.caption(
                        f"{vmeta['width']}x{vmeta['height']} · {vmeta['fps']:.1f} FPS · "
                        f"{vmeta['frames']} frames · {dur_txt}"
                    )
                else:
                    st.warning("Could not read video metadata — OpenCV will verify on run.")

            sample_fps = st.number_input("Target Sample Rate (FPS)", min_value=0.1, max_value=5.0, value=1.0, step=0.1)
            max_frames = st.slider("Max Sampled Frames", min_value=1, max_value=60, value=10, step=1)
            calib_frames = st.slider("Static PTQ Calibration Frames", min_value=1, max_value=15, value=5, step=1)
            out_fps = st.number_input("Output Playback FPS", min_value=0.5, max_value=15.0, value=2.0, step=0.5)

            est_frames = max_frames
            if vmeta and vmeta["duration_s"] > 0:
                est_frames = max(1, min(max_frames, int(np.ceil(vmeta["duration_s"] * sample_fps))))
            st.caption(f"Est. runtime: ~{(est_frames * 8.4) / 60.0:.1f} min ({est_frames} frames @ ~8.4 s/frame)")

            run_video_btn = st.button(
                "Run Video Inference on PYNQ-Z2", type="primary", disabled=(uploaded_video is None)
            )

    if input_mode == "Image Upload":
        if run_image_btn and uploaded_image is not None:
            suffix = Path(uploaded_image.name).suffix.lower() or ".jpg"
            tmp_path = None
            with st.spinner(f"Executing {uploaded_image.name} across PYNQ-Z2 PL @ 100 MHz..."):
                try:
                    with tempfile.NamedTemporaryFile(delete=False, suffix=suffix) as tmp:
                        tmp.write(uploaded_image.getvalue())
                        tmp_path = Path(tmp.name)
                    res = run_image_inference(
                        tmp_path,
                        board_ip.strip(),
                        int(port),
                        float(conf_thr),
                        float(iou_thr),
                        display_name=uploaded_image.name,
                    )
                    st.session_state.last_run = res
                    st.session_state.history.append(
                        {
                            "Image": res["image"],
                            "Conf": res["conf"],
                            "FP32 Count": len(res["fp32_dets"]),
                            "PL Count": len(res["pl_dets"]),
                            "Tiles": res["tiles"],
                            "PL+DMA (s)": round(res["pl_dma_s"], 3),
                            "ms/Tile": round(res["ms_per_tile"], 2),
                            "RPC/Net (s)": round(res["net_oh_s"], 3),
                            "End-to-End (s)": round(res["total_s"], 3),
                        }
                    )
                except Exception as exc:
                    st.error(f"Image inference failed: {exc}")
                finally:
                    if tmp_path is not None:
                        tmp_path.unlink(missing_ok=True)

        if st.session_state.last_run is None:
            st.info(
                "Upload an image from your laptop in the sidebar and click **Run Image Inference on PYNQ-Z2** "
                "to view live detection and timing telemetry."
            )
            return
        render_image_results(st.session_state.last_run)

    else:
        if run_video_btn and uploaded_video is not None:
            suffix = Path(uploaded_video.name).suffix.lower() or ".mp4"
            tmp_path = None
            prog_bar = st.progress(0.0)
            status_box = st.empty()
            live_img = st.empty()

            def on_progress(frac, msg, prev_jpg):
                prog_bar.progress(min(1.0, max(0.0, float(frac))))
                status_box.info(msg)
                if prev_jpg:
                    live_img.image(prev_jpg, caption="Live comparison frame", use_container_width=True)

            try:
                with tempfile.NamedTemporaryFile(delete=False, suffix=suffix) as tmp:
                    tmp.write(uploaded_video.getvalue())
                    tmp_path = Path(tmp.name)
                vres = run_video_inference(
                    tmp_path,
                    uploaded_video.name,
                    board_ip.strip(),
                    int(port),
                    float(conf_thr),
                    float(iou_thr),
                    float(sample_fps),
                    int(max_frames),
                    int(calib_frames),
                    float(out_fps),
                    progress_cb=on_progress,
                )
                prog_bar.empty()
                status_box.empty()
                live_img.empty()
                st.session_state.last_video_run = vres
                st.session_state.video_history.append(
                    {
                        "Video": vres["video"],
                        "Frames": vres["frames"],
                        "Conf": vres["conf"],
                        "FP32 Boxes": vres["tot_fp32"],
                        "PL Boxes": vres["tot_pl"],
                        "Cls Flips": vres["tot_flip"],
                        "Box F1 (%)": round(vres["f1"] * 100.0, 1),
                        "Mean IoU": round(vres["mean_iou"], 3),
                        "Avg PL+DMA (s)": round(vres["avg_dma_s"], 3),
                        "Avg Total (s)": round(vres["avg_total_s"], 3),
                    }
                )
            except Exception as exc:
                prog_bar.empty()
                status_box.empty()
                live_img.empty()
                st.error(f"Video inference failed: {exc}")
            finally:
                if tmp_path is not None:
                    tmp_path.unlink(missing_ok=True)

        if st.session_state.last_video_run is None:
            st.info(
                "Upload a video clip in the sidebar, pick **Target Sample Rate** and **Max Sampled Frames**, "
                "and click **Run Video Inference on PYNQ-Z2**."
            )
            return
        render_video_results(st.session_state.last_video_run)


if __name__ == "__main__":
    main()