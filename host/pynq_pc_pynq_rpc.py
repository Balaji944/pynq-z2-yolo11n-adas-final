#!/usr/bin/env python3
"""Run yolo11n.pt on PC with dense (<=252-ch) INT8 Conv2D+SiLU tiles executed on PYNQ-Z2 @ 100 MHz."""
import json
import socket
import struct
import sys
import time
from pathlib import Path

import cv2
import numpy as np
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


def recv_exact(conn: socket.socket, n: int) -> bytearray:
    buf = bytearray(n)
    view = memoryview(buf)
    got = 0
    while got < n:
        r = conn.recv_into(view[got:], min(65536, n - got))
        if not r:
            raise EOFError("PYNQ server disconnected")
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

        payload = pkt.tobytes()
        req = struct.pack("<II", pkt.size, out_words) + payload
        t0 = time.monotonic()
        try:
            self.rpc.sock.sendall(req)
            resp_hdr = recv_exact(self.rpc.sock, 12)
            status, body_len, dma_us = struct.unpack("<III", resp_hdr)
            body = recv_exact(self.rpc.sock, body_len)
        except Exception as exc:
            raise RuntimeError(
                f"RPC failed on {self.layer_name} (tile {self.rpc.tiles + 1}, h={h_in} w={w_in} cin={c_pad} cout={c_out} k={self.ksize} s={self.stride}): {exc}"
            ) from exc
        self.rpc.rpc_wall_s += time.monotonic() - t0
        self.rpc.tx_bytes += len(req)
        self.rpc.rx_bytes += 12 + body_len

        if status != 1:
            raise RuntimeError(f"PYNQ error on {self.layer_name}: {body.decode('utf-8', errors='replace')}")

        self.rpc.tiles += 1
        self.rpc.pl_dma_us += dma_us
        if self.rpc.tiles == 1 or self.rpc.tiles % 50 == 0:
            print(
                f"  [PL tile #{self.rpc.tiles}] {self.layer_name} "
                f"h={h_in} w={w_in} cin={c_pad} cout={c_out} k={self.ksize} s={self.stride} "
                f"dma={dma_us/1000:.2f} ms",
                flush=True,
            )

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
    dets = []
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
            dets.append((lbl, conf, (x1, y1, x2, y2)))
    bar = np.full((44, vis.shape[1], 3), 24, dtype=np.uint8)
    cv2.putText(bar, f"{title}  ({len(dets)} vehicles)", (14, 29), cv2.FONT_HERSHEY_SIMPLEX, 0.75, (240, 240, 240), 2)
    return np.vstack([bar, vis]), dets


def main():
    root = Path(__file__).resolve().parent.parent
    meta_path = root / "runs" / "yolov8_int8_preview" / "pynq_int8_package" / "meta.json"
    meta = json.loads(meta_path.read_text(encoding="utf-8-sig"))
    allowed = {int(k): v for k, v in meta["allowed_classes"].items()}
    imgsz = int(meta["imgsz"])
    weights = root / Path(meta["base_weights"]).name

    img_path = Path(sys.argv[1]) if len(sys.argv) > 1 else (root / "demo_test_images" / "04_1280x720_10car_bec66c97-a8a831f3.jpg")
    conf_thr = float(sys.argv[2]) if len(sys.argv) > 2 else 0.30
    board_ip = sys.argv[3] if len(sys.argv) > 3 else "192.168.2.99"
    port = int(sys.argv[4]) if len(sys.argv) > 4 else 5555

    print(f"Model: {weights.name} | imgsz={imgsz} | conf={conf_thr} | Image: {img_path.name}", flush=True)
    print(f"Connecting to PYNQ-Z2 PL server at {board_ip}:{port}...", flush=True)
    sock = socket.create_connection((board_ip, port), timeout=10.0)
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    sock.settimeout(30.0)
    rpc = PynqRpcStats(sock)

    try:
        yolo = YOLO(str(weights))
        yolo.fuse()
        nn_model = yolo.model.eval()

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
                            in_b[nm].append(i[0].detach().cpu().flatten()[::4])
                            conv_b[nm].append(o.detach().cpu().flatten()[::4])
                        return hk
                    def mk_a(nm):
                        def hk(m, i, o):
                            act_b[nm].append(o.detach().cpu().flatten()[::4])
                        return hk
                    hooks.append(mod.conv.register_forward_hook(mk_c(name)))
                    hooks.append(mod.register_forward_hook(mk_a(name)))

        t_cal = time.monotonic()
        with torch.inference_mode():
            fp32_res = yolo.predict(str(img_path), imgsz=imgsz, conf=conf_thr, iou=0.50, verbose=False)[0]
        cal_s = time.monotonic() - t_cal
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

        print(f"Offloaded {offloaded}/{total_conv_silu} Conv+SiLU layers (in_ch<=252, k=1x1/3x3) to PYNQ-Z2 PL @ 100 MHz.", flush=True)
        cal_bgr = cv2.imread(str(img_path))

        t0 = time.monotonic()
        with torch.inference_mode():
            pl_res = yolo.predict(str(img_path), imgsz=imgsz, conf=conf_thr, iou=0.50, verbose=False)[0]
        total_s = time.monotonic() - t0

        fp32_panel, fp32_dets = draw_detections(cal_bgr, fp32_res, allowed, conf_thr, f"FP32 PC Baseline ({weights.name}, {imgsz}px)")
        pl_panel, pl_dets = draw_detections(cal_bgr, pl_res, allowed, conf_thr, f"PYNQ-Z2 INT8 PL @ 100MHz ({offloaded}/{total_conv_silu} Conv+SiLU)")

        out_pl = root / "pynq_yolov8_result.jpg"
        out_fp32 = root / "fp32_baseline_result.jpg"
        out_cmp = root / "pynq_vs_fp32_compare.jpg"
        cv2.imwrite(str(out_pl), pl_panel)
        cv2.imwrite(str(out_fp32), fp32_panel)
        cv2.imwrite(str(out_cmp), np.hstack([fp32_panel, pl_panel]))

        pl_dma_s = rpc.pl_dma_us / 1e6
        net_oh_s = max(0.0, rpc.rpc_wall_s - pl_dma_s)
        cpu_rem_s = max(0.0, total_s - rpc.rpc_wall_s)

        print("\n=== DETECTIONS (PYNQ-Z2 INT8 PL) ===")
        for idx, (lbl, conf, bb) in enumerate(pl_dets, 1):
            print(f"  #{idx}: {lbl:10s} conf={conf:.2f} bbox={bb}")
        print(f"FP32 baseline detections : {len(fp32_dets)}")
        print(f"PYNQ-Z2 INT8 detections  : {len(pl_dets)}")

        print("\n=== MEASURED TIMING ===")
        print(f"CPU FP32 calibration pass     : {cal_s:.2f} s (one-time per image)")
        print(f"Total PL tiles executed       : {rpc.tiles}")
        print(f"Measured on-board PL+DMA time : {pl_dma_s:.2f} s  ({(pl_dma_s/max(1,rpc.tiles))*1000:.2f} ms/tile)")
        print(f"Ethernet + server alloc/copy  : {net_oh_s:.2f} s  (TX {rpc.tx_bytes/1e6:.2f} MB, RX {rpc.rx_bytes/1e6:.2f} MB)")
        print(f"PC remaining ops (>252ch/NMS) : {cpu_rem_s:.2f} s")
        print(f"End-to-end inference (excl cal): {total_s:.2f} s")
        print(f"Saved comparison -> {out_cmp}")
    finally:
        try:
            sock.sendall(struct.pack("<II", 0, 0))
        except Exception:
            pass
        sock.close()


if __name__ == "__main__":
    main()