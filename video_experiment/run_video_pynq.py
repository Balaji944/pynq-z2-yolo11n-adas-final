#!/usr/bin/env python3
"""Offline keyframe video runner: calibrate once, run INT8 Conv2D+SiLU tiles on PYNQ-Z2 @ 100 MHz."""
import argparse
import csv
import json
import socket
import struct
import time
from pathlib import Path

import cv2
import numpy as np
import torch
import torch.nn as nn
from ultralytics import YOLO

ROOT = Path(__file__).resolve().parent.parent
META_PATH = ROOT / "runs" / "yolov8_int8_preview" / "pynq_int8_package" / "meta.json"
BOX_COLORS = {
    "Car": (60, 76, 231),
    "Truck": (34, 126, 230),
    "Bus": (18, 156, 243),
    "Motorcycle": (204, 113, 46),
    "Vehicle": (60, 76, 231),
}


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
    def __init__(self, orig_conv: nn.Conv2d, in_scale: float, conv_scale: float, out_scale: float, rpc: PynqRpcStats, layer_name: str):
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
        qr = torch.round((self.in_scale * w_scales / max(conv_scale, 1e-12)) * (1 << 24)).clamp(0, (1 << 31) - 1).to(torch.uint32)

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

        hdr = np.array([
            (h_in << 24) | (w_in << 16) | (c_pad << 8) | c_out,
            (1 << 15) | (int(self.ksize == 3) << 14) | (int(self.stride == 2) << 13),
            in_u32.size * 4,
            w_u32.size * 4,
        ], dtype=np.uint32)

        pkt = np.concatenate([hdr, in_u32, w_u32, self.b_u32[oc0:oc1], self.r_u32[oc0:oc1], self.lut_u32]).astype("<u4", copy=False)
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


def draw_detections(img_bgr, res, allowed, conf_thr, title):
    vis = img_bgr.copy()
    count = 0
    if res.boxes is not None:
        for box in res.boxes:
            cid = int(box.cls[0].item())
            conf = float(box.conf[0].item())
            if conf < conf_thr or (allowed and cid not in allowed):
                continue
            lbl = allowed.get(cid, "Vehicle")
            x1, y1, x2, y2 = map(int, box.xyxy[0].tolist())
            col = BOX_COLORS.get(lbl, (60, 76, 231))
            cv2.rectangle(vis, (x1, y1), (x2, y2), col, 2)
            tag = f"{lbl} {conf:.2f}"
            (tw, th), _ = cv2.getTextSize(tag, cv2.FONT_HERSHEY_SIMPLEX, 0.55, 2)
            ty1 = max(th + 6, y1)
            cv2.rectangle(vis, (x1, ty1 - th - 6), (x1 + tw + 6, ty1), col, -1)
            cv2.putText(vis, tag, (x1 + 3, ty1 - 4), cv2.FONT_HERSHEY_SIMPLEX, 0.55, (255, 255, 255), 2)
            count += 1
    bar = np.full((44, vis.shape[1], 3), 24, dtype=np.uint8)
    cv2.putText(bar, f"{title} ({count} vehicles)", (12, 29), cv2.FONT_HERSHEY_SIMPLEX, 0.72, (240, 240, 240), 2)
    return np.vstack([bar, vis]), count


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("video", help="Path to input video file (.mp4/.avi/.mov)")
    ap.add_argument("--ip", default="192.168.2.99")
    ap.add_argument("--port", type=int, default=5555)
    ap.add_argument("--conf", type=float, default=0.25)
    ap.add_argument("--iou", type=float, default=0.50)
    ap.add_argument("--frame-step", type=int, default=30, help="Process every Nth frame (30 ~ 1 FPS on 30 FPS video)")
    ap.add_argument("--max-frames", type=int, default=15, help="Max sampled frames to run (~2.1 min for 15 frames)")
    ap.add_argument("--calib-frames", type=int, default=5, help="Number of sampled frames for one-time static PTQ calibration")
    ap.add_argument("--out-fps", type=float, default=2.0, help="Playback FPS of output comparison video")
    args = ap.parse_args()

    video_path = Path(args.video)
    if not video_path.exists():
        raise FileNotFoundError(f"Video not found: {video_path}")

    exp_dir = Path(__file__).resolve().parent
    for folder in ("logs", "output_videos"):
        (exp_dir / folder).mkdir(parents=True, exist_ok=True)
    out_video = exp_dir / "output_videos" / f"{video_path.stem}_pynq_compare.mp4"
    csv_path = exp_dir / "logs" / f"{video_path.stem}_metrics.csv"

    meta = json.loads(META_PATH.read_text(encoding="utf-8-sig"))
    allowed = {int(k): v for k, v in meta["allowed_classes"].items()}
    imgsz = int(meta["imgsz"])
    weights = ROOT / Path(meta["base_weights"]).name

    cap = cv2.VideoCapture(str(video_path))
    if not cap.isOpened():
        raise RuntimeError(f"Failed to open video: {video_path}")

    src_fps = cap.get(cv2.CAP_PROP_FPS) or 30.0
    total_src = int(cap.get(cv2.CAP_PROP_FRAME_COUNT))
    frame_indices = list(range(0, max(1, total_src), max(1, args.frame_step)))[: args.max_frames]
    print(f"Video: {video_path.name} ({total_src} frames @ {src_fps:.1f} FPS) | Sampling {len(frame_indices)} frames (step={args.frame_step})", flush=True)

    # Load sampled frames for calibration + inference
    calib_idx = frame_indices[: min(args.calib_frames, len(frame_indices))]
    calib_bgrs = []
    for idx in calib_idx:
        cap.set(cv2.CAP_PROP_POS_FRAMES, idx)
        ok, f = cap.read()
        if ok:
            calib_bgrs.append(f)
    if not calib_bgrs:
        cap.release()
        raise RuntimeError("Could not read any calibration frames from video.")

    sock = socket.create_connection((args.ip, args.port), timeout=10.0)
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
                            in_b[nm].append(i[0].detach().cpu().flatten()[::16])
                            conv_b[nm].append(o.detach().cpu().flatten()[::16])
                        return hk
                    def mk_a(nm):
                        def hk(m, i, o):
                            act_b[nm].append(o.detach().cpu().flatten()[::16])
                        return hk
                    hooks.append(mod.conv.register_forward_hook(mk_c(name)))
                    hooks.append(mod.register_forward_hook(mk_a(name)))

        t_cal = time.monotonic()
        with torch.inference_mode():
            for cf in calib_bgrs:
                yolo_pl.predict(cf, imgsz=imgsz, conf=args.conf, iou=args.iou, verbose=False)
        for h in hooks:
            h.remove()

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
        cal_s = time.monotonic() - t_cal
        print(f"One-time static calibration ({len(calib_bgrs)} frames): {cal_s:.2f} s | Offloaded {offloaded}/{total_conv_silu} Conv+SiLU layers.", flush=True)

        with csv_path.open("w", newline="", encoding="utf-8") as cf:
            cw = csv.writer(cf)
            cw.writerow(["frame_idx", "timestamp_s", "fp32_count", "pl_count", "tiles", "pl_dma_s", "ms_per_tile", "rpc_net_s", "cpu_rem_s", "end_to_end_s"])

            for pos, fidx in enumerate(frame_indices, 1):
                cap.set(cv2.CAP_PROP_POS_FRAMES, fidx)
                ok, bgr = cap.read()
                if not ok:
                    break

                with torch.inference_mode():
                    fp32_res = yolo_fp32.predict(bgr, imgsz=imgsz, conf=args.conf, iou=args.iou, verbose=False)[0]

                rpc.reset_frame()
                t0 = time.monotonic()
                with torch.inference_mode():
                    pl_res = yolo_pl.predict(bgr, imgsz=imgsz, conf=args.conf, iou=args.iou, verbose=False)[0]
                total_s = time.monotonic() - t0

                pl_dma_s = rpc.pl_dma_us / 1e6
                net_oh_s = max(0.0, rpc.rpc_wall_s - pl_dma_s)
                cpu_rem_s = max(0.0, total_s - rpc.rpc_wall_s)
                ms_tile = (pl_dma_s / max(1, rpc.tiles)) * 1000.0
                ts_s = fidx / src_fps

                fp32_panel, fp32_cnt = draw_detections(bgr, fp32_res, allowed, args.conf, f"FP32 t={ts_s:.1f}s")
                pl_panel, pl_cnt = draw_detections(bgr, pl_res, allowed, args.conf, f"PYNQ-Z2 PL @100MHz ({offloaded}/{total_conv_silu}) t={ts_s:.1f}s")
                combined = np.hstack([fp32_panel, pl_panel])

                if writer is None:
                    h_o, w_o = combined.shape[:2]
                    writer = cv2.VideoWriter(str(out_video), cv2.VideoWriter_fourcc(*"mp4v"), args.out_fps, (w_o, h_o))
                writer.write(combined)

                cw.writerow([fidx, round(ts_s, 2), fp32_cnt, pl_cnt, rpc.tiles, round(pl_dma_s, 3), round(ms_tile, 2), round(net_oh_s, 3), round(cpu_rem_s, 3), round(total_s, 3)])
                cf.flush()
                print(f"[{pos:02d}/{len(frame_indices)}] frame={fidx} (t={ts_s:.1f}s) | FP32={fp32_cnt} PL={pl_cnt} | PL+DMA={pl_dma_s:.2f}s net={net_oh_s:.2f}s total={total_s:.2f}s", flush=True)

        print(f"\nSaved video   -> {out_video}")
        print(f"Saved metrics -> {csv_path}")
    finally:
        if writer is not None:
            writer.release()
        cap.release()
        try:
            sock.sendall(struct.pack("<II", 0, 0))
        except Exception:
            pass
        sock.close()


if __name__ == "__main__":
    main()