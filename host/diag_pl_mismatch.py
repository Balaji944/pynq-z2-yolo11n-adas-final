#!/usr/bin/env python3
"""Compare live PYNQ-Z2 PL tiles against NumPy INT8 golden math and FP32 layer outputs."""
import json
import socket
import struct
import sys
from pathlib import Path

import numpy as np
import torch
import torch.nn as nn
from ultralytics import YOLO

sys.path.insert(0, str(Path(__file__).resolve().parent))
from pynq_pc_pynq_rpc import PLConvSiluRpcRunner, PynqRpcStats, find_peak_preserving_scale


def cos_sim(a, b):
    a = np.asarray(a, dtype=np.float64).ravel()
    b = np.asarray(b, dtype=np.float64).ravel()
    na, nb = np.linalg.norm(a), np.linalg.norm(b)
    if na == 0.0 or nb == 0.0:
        return 0.0
    return float(np.dot(a, b) / (na * nb))


def gold_check(name, runner, x_sample):
    _, c_in, h, w = x_sample.shape
    q_in = torch.round(x_sample / runner.in_scale).clamp(-128, 127).to(torch.int8)
    c_pad = ((c_in + 3) // 4) * 4
    nhwc = np.zeros((h, w, c_pad), dtype=np.int8)
    nhwc[:, :, :c_in] = q_in[0].permute(1, 2, 0).numpy()
    o_ch = min(runner.b_u32.size, 64)
    pl = runner._run_pl_tile(nhwc, 0, o_ch)

    b_i32 = runner.b_u32[:o_ch].view(np.int32).astype(np.int64)
    r_u32 = runner.r_u32[:o_ch].astype(np.int64)
    lut_i8 = runner.lut_u32.view(np.int8)
    w_blk = runner.w_nhwc[:o_ch].astype(np.int64)

    if runner.ksize == 3:
        oh, ow = (h // 2, w // 2) if runner.stride == 2 else (h, w)
        padded = np.pad(nhwc.astype(np.int64), ((1, 1), (1, 1), (0, 0)), mode="constant")
        acc = np.zeros((oh, ow, o_ch), dtype=np.int64)
        for oy in range(oh):
            for ox in range(ow):
                ys, xs = oy * runner.stride, ox * runner.stride
                patch = padded[ys : ys + 3, xs : xs + 3, :]
                acc[oy, ox, :] = (patch[None, ...] * w_blk).sum(axis=(1, 2, 3)) + b_i32
    else:
        oh, ow = h, w
        acc = np.einsum("hwc,oc->hwo", nhwc.astype(np.int64), w_blk[:, 0, 0, :]) + b_i32

    req_r = np.clip((acc * r_u32[None, None, :] + (1 << 23)) >> 24, -128, 127).astype(np.int64)
    req_t = np.clip((acc * r_u32[None, None, :]) >> 24, -128, 127).astype(np.int64)
    g_twos = lut_i8[req_r & 0xFF]
    g_trunc = lut_i8[req_t & 0xFF]
    g_offs = lut_i8[(req_r + 128) & 0xFF]
    g_nolut = req_r.astype(np.int8)

    print(f"\n=== GOLDEN CHECK: {name} (k={runner.ksize} s={runner.stride} cin={c_in} cout={o_ch}) ===")
    print(f"  scales: in={runner.in_scale:.6f} out={runner.out_scale:.6f} r0={int(r_u32[0])} b0={int(b_i32[0])}")
    print(f"  PL    : min={int(pl.min())} max={int(pl.max())} std={pl.std():.2f} nonzero={(pl != 0).mean()*100:.1f}% sample={pl.ravel()[:10].tolist()}")
    for lbl, g in [("LUT[q&0xFF] round>>24", g_twos), ("LUT[q&0xFF] trunc>>24", g_trunc), ("LUT[(q+128)&0xFF]", g_offs), ("NO-LUT round>>24", g_nolut)]:
        exact = (pl == g).mean() * 100.0
        print(f"  vs {lbl:22s}: cos={cos_sim(pl, g):.4f}  exact={exact:.1f}%  max_abs={int(np.abs(pl.astype(int)-g.astype(int)).max())}  sample={g.ravel()[:10].tolist()}")


def main():
    root = Path(__file__).resolve().parent.parent
    meta = json.loads((root / "runs" / "yolov8_int8_preview" / "pynq_int8_package" / "meta.json").read_text(encoding="utf-8-sig"))
    allowed = {int(k): v for k, v in meta["allowed_classes"].items()}
    imgsz = int(meta["imgsz"])
    weights = root / Path(meta["base_weights"]).name
    img_path = Path(sys.argv[1]) if len(sys.argv) > 1 else (root / "demo_test_images" / "01_1280x720_2car_c593756a-4d6ae1d1.jpg")
    board_ip = sys.argv[2] if len(sys.argv) > 2 else "192.168.2.99"

    sock = socket.create_connection((board_ip, 5555), timeout=10.0)
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    sock.settimeout(30.0)
    rpc = PynqRpcStats(sock)

    try:
        yolo = YOLO(str(weights))
        yolo.fuse()
        nn_model = yolo.model.eval()

        in_b, conv_b, act_b, fp32_out, sample_in, hooks = {}, {}, {}, {}, {}, []
        first_1x1 = None
        for name, mod in nn_model.named_modules():
            if (
                hasattr(mod, "conv")
                and isinstance(mod.conv, nn.Conv2d)
                and isinstance(getattr(mod, "act", None), nn.SiLU)
                and mod.conv.groups == 1
                and mod.conv.in_channels <= 252
                and mod.conv.kernel_size in ((1, 1), (3, 3))
                and mod.conv.stride[0] in (1, 2)
                and mod.conv.stride[0] == mod.conv.stride[1]
            ):
                if first_1x1 is None and mod.conv.kernel_size == (1, 1) and mod.conv.stride == (1, 1):
                    first_1x1 = name
                in_b[name], conv_b[name], act_b[name] = [], [], []
                def mk_c(nm):
                    def hk(m, i, o):
                        x = i[0].detach().cpu()
                        in_b[nm].append(x.flatten()[::4])
                        conv_b[nm].append(o.detach().cpu().flatten()[::4])
                        if nm in ("model.0", first_1x1) and nm not in sample_in:
                            sz = 16 if nm == "model.0" else 8
                            sample_in[nm] = x[:, :, :sz, :sz].float().clone()
                    return hk
                def mk_a(nm):
                    def hk(m, i, o):
                        act_b[nm].append(o.detach().cpu().flatten()[::4])
                        if nm not in fp32_out:
                            fp32_out[nm] = o.detach().cpu().float().clone()
                    return hk
                hooks.append(mod.conv.register_forward_hook(mk_c(name)))
                hooks.append(mod.register_forward_hook(mk_a(name)))

        with torch.inference_mode():
            fp32_res = yolo.predict(str(img_path), imgsz=imgsz, conf=0.05, iou=0.50, verbose=False)[0]
        for h in hooks:
            h.remove()

        runners = {}
        for pname, parent in list(nn_model.named_modules()):
            for cname, child in list(parent.named_children()):
                fname = f"{pname}.{cname}" if pname else cname
                if fname in act_b and act_b[fname]:
                    r = PLConvSiluRpcRunner(
                        child.conv,
                        find_peak_preserving_scale(torch.cat(in_b[fname])),
                        find_peak_preserving_scale(torch.cat(conv_b[fname])),
                        find_peak_preserving_scale(torch.cat(act_b[fname])),
                        rpc,
                        fname,
                    )
                    child.conv = r
                    child.act = nn.Identity()
                    runners[fname] = r

        for nm in ("model.0", first_1x1):
            if nm and nm in runners and nm in sample_in:
                gold_check(nm, runners[nm], sample_in[nm])

        pl_stats = []
        chk_hooks = []
        for name, mod in nn_model.named_modules():
            if name in fp32_out:
                def mk_p(nm):
                    def hk(m, i, o):
                        po = o.detach().cpu().float().numpy()
                        fo = fp32_out[nm].numpy()
                        pl_stats.append((nm, cos_sim(po, fo), float(np.abs(fo).max()), float(np.abs(po).max()), float((po == 0).mean() * 100.0)))
                    return hk
                chk_hooks.append(mod.register_forward_hook(mk_p(name)))

        with torch.inference_mode():
            pl_res = yolo.predict(str(img_path), imgsz=imgsz, conf=0.05, iou=0.50, verbose=False)[0]
        for h in chk_hooks:
            h.remove()

        print("\n=== LAYER-BY-LAYER FP32 vs PL (first 12, any cos<0.85, last 5) ===")
        shown = set()
        for idx, (nm, cs, fm, pm, zp) in enumerate(pl_stats):
            if idx < 12 or cs < 0.85 or idx >= len(pl_stats) - 5:
                if idx not in shown:
                    shown.add(idx)
                    print(f"  [{idx:02d}] {nm:28s} cos={cs:.4f}  fp32_max={fm:6.2f}  pl_max={pm:6.2f}  pl_zero={zp:5.1f}%")

        print("\n=== LOW-CONF DETECTIONS (conf >= 0.05) ===")
        for tag, res in [("FP32", fp32_res), ("PYNQ_PL", pl_res)]:
            all_n = 0 if res.boxes is None else len(res.boxes)
            vehs = []
            if res.boxes is not None:
                for b in res.boxes:
                    cid = int(b.cls[0].item())
                    cf = float(b.conf[0].item())
                    if cid in allowed:
                        vehs.append(f"{allowed[cid]} {cf:.2f}")
            print(f"  {tag:8s}: all_classes={all_n}, vehicles={len(vehs)} -> {', '.join(vehs[:8]) or 'none'}")
    finally:
        try:
            sock.sendall(struct.pack("<II", 0, 0))
        except Exception:
            pass
        sock.close()


if __name__ == "__main__":
    main()