#!/usr/bin/env python3
"""Isolate why model.1 drops from cos=0.9992 -> 0.3895."""
import json, socket, struct, sys
from pathlib import Path
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
from ultralytics import YOLO

sys.path.insert(0, str(Path(__file__).resolve().parent))
from pynq_pc_pynq_rpc import PLConvSiluRpcRunner, PynqRpcStats, find_peak_preserving_scale


def cos_sim(a, b):
    a = np.asarray(a, dtype=np.float64).ravel()
    b = np.asarray(b, dtype=np.float64).ravel()
    na, nb = np.linalg.norm(a), np.linalg.norm(b)
    return 0.0 if (na == 0.0 or nb == 0.0) else float(np.dot(a, b) / (na * nb))


def gold_layer(runner, nhwc, o_ch, rounded=False):
    h, w, _ = nhwc.shape
    b_i64 = runner.b_u32[:o_ch].view(np.int32).astype(np.int64)
    r_i64 = runner.r_u32[:o_ch].astype(np.int64)
    lut_i8 = runner.lut_u32.view(np.int8)
    w_raw = runner.w_nhwc[:o_ch].astype(np.float64)
    if w_raw.ndim == 5:  # (O, icg, kh, kw, 4) -> (O, kh, kw, C)
        w_blk = w_raw.transpose(0, 2, 3, 1, 4).reshape(o_ch, w_raw.shape[2], w_raw.shape[3], -1)
    else:
        w_blk = w_raw

    if runner.ksize == 3:
        oh, ow = (h // 2, w // 2) if runner.stride == 2 else (h, w)
        xt = torch.from_numpy(nhwc.astype(np.float64)).permute(2, 0, 1).unsqueeze(0)
        patches = F.unfold(xt, kernel_size=3, padding=1, stride=runner.stride)[0].numpy()
        wf = w_blk.transpose(0, 3, 1, 2).reshape(o_ch, -1)
        acc = np.rint(wf @ patches).astype(np.int64).T.reshape(oh, ow, o_ch) + b_i64
    else:
        oh, ow = h, w
        acc = np.rint(np.einsum("hwc,oc->hwo", nhwc.astype(np.float64), w_blk[:, 0, 0, :])).astype(np.int64) + b_i64

    max_prod = float(np.max(np.abs(acc.astype(np.float64)) * r_i64[None, None, :].astype(np.float64)))
    prod = acc * r_i64[None, None, :]
    if rounded:
        prod = prod + (1 << 23)
    q = np.clip(prod >> 24, -128, 127)
    return lut_i8[q & 0xFF], acc, max_prod


def check_tile(label, runner, x_t, o_ch=None):
    _, c_in, h, w = x_t.shape
    q_in = torch.round(x_t / runner.in_scale).clamp(-128, 127).to(torch.int8)
    c_pad = ((c_in + 3) // 4) * 4
    nhwc = np.zeros((h, w, c_pad), dtype=np.int8)
    nhwc[:, :, :c_in] = q_in[0].permute(1, 2, 0).numpy()
    o_ch = runner.b_u32.size if o_ch is None else min(o_ch, runner.b_u32.size)

    pl = runner._run_pl_tile(nhwc, 0, o_ch)
    gt, acc, max_prod = gold_layer(runner, nhwc, o_ch, rounded=False)
    gr, _, _ = gold_layer(runner, nhwc, o_ch, rounded=True)
    print(f"\n[{label}] h={h} w={w} cin={c_pad} cout={o_ch} k={runner.ksize} s={runner.stride}")
    print(f"  acc range=[{int(acc.min())}, {int(acc.max())}]  max|acc*r|={max_prod:.3e}  (2^63={2**63:.3e})")
    print(f"  PL vs trunc>>24 : cos={cos_sim(pl, gt):.4f}  exact={(pl == gt).mean()*100:.1f}%  max_abs={int(np.abs(pl.astype(int)-gt.astype(int)).max())}")
    print(f"  PL vs round>>24 : cos={cos_sim(pl, gr):.4f}  exact={(pl == gr).mean()*100:.1f}%  max_abs={int(np.abs(pl.astype(int)-gr.astype(int)).max())}")
    print(f"  PL sample={pl.ravel()[:10].tolist()} | trunc={gt.ravel()[:10].tolist()}")
    # Check per-output-channel mismatch if not exact
    if (pl == gt).mean() < 0.999:
        oc_err = [(oc, float((pl[:, :, oc] == gt[:, :, oc]).mean()*100)) for oc in range(o_ch)]
        bad = [x for x in oc_err if x[1] < 99.0]
        print(f"  bad output channels ({len(bad)}/{o_ch}): {bad[:8]}")


def main():
    root = Path(__file__).resolve().parent.parent
    meta = json.loads((root / "runs" / "yolov8_int8_preview" / "pynq_int8_package" / "meta.json").read_text(encoding="utf-8-sig"))
    imgsz = int(meta["imgsz"])
    weights = root / Path(meta["base_weights"]).name
    img_path = root / "demo_test_images" / "01_1280x720_2car_c593756a-4d6ae1d1.jpg"

    yolo = YOLO(str(weights))
    yolo.fuse()
    m = yolo.model.eval()

    cap = {}
    hooks = []
    for nm in ("model.0", "model.1"):
        mod = dict(m.named_modules())[nm]
        cap[nm] = {}
        def mk_c(k):
            def hk(md, i, o):
                cap[k]["x"] = i[0].detach().cpu().float().clone()
                cap[k]["conv"] = o.detach().cpu().float().clone()
            return hk
        def mk_a(k):
            def hk(md, i, o):
                cap[k]["act"] = o.detach().cpu().float().clone()
            return hk
        hooks.append(mod.conv.register_forward_hook(mk_c(nm)))
        hooks.append(mod.register_forward_hook(mk_a(nm)))

    with torch.inference_mode():
        yolo.predict(str(img_path), imgsz=imgsz, verbose=False)
    for h in hooks:
        h.remove()

    sock = socket.create_connection(("192.168.2.99", 5555), timeout=10.0)
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    sock.settimeout(30.0)
    rpc = PynqRpcStats(sock)
    try:
        mod1 = dict(m.named_modules())["model.1"]
        x1 = cap["model.1"]["x"]
        in_s = find_peak_preserving_scale(x1)
        c_s = find_peak_preserving_scale(cap["model.1"]["conv"])
        o_s = find_peak_preserving_scale(cap["model.1"]["act"])
        r1 = PLConvSiluRpcRunner(mod1.conv, in_s, c_s, o_s, rpc, "model.1")
        print(f"model.1 shape={tuple(x1.shape)} in_s={in_s:.5f} c_s={c_s:.5f} o_s={o_s:.5f} r=[{int(r1.r_u32.min())},{int(r1.r_u32.max())}] b=[{int(r1.b_u32.view(np.int32).min())},{int(r1.b_u32.view(np.int32).max())}]")

        check_tile("model.1 small 16x16", r1, x1[:, :, :16, :16])
        check_tile("model.1 real tile 14x66", r1, x1[:, :, 10:24, 62:128])

        # Full model.1 layer on clean FP32 input: PL vs Gold(trunc) vs FP32
        with torch.inference_mode():
            pl_full = r1(x1).numpy()[0].transpose(1, 2, 0)
        fp32_full = cap["model.1"]["act"].numpy()[0].transpose(1, 2, 0)
        _, c_in, h, w = x1.shape
        q_in = torch.round(x1 / r1.in_scale).clamp(-128, 127).to(torch.int8)
        nhwc = q_in[0].permute(1, 2, 0).numpy()
        gt_full, _, _ = gold_layer(r1, nhwc, r1.b_u32.size, rounded=False)
        gt_full_f = gt_full.astype(np.float32) * r1.out_scale
        gr_full, _, _ = gold_layer(r1, nhwc, r1.b_u32.size, rounded=True)
        gr_full_f = gr_full.astype(np.float32) * r1.out_scale

        print("\n=== FULL model.1 ON CLEAN FP32 INPUT ===")
        print(f"  PL    vs trunc_gold : cos={cos_sim(pl_full, gt_full_f):.4f}  exact={(np.isclose(pl_full, gt_full_f)).mean()*100:.1f}%")
        print(f"  trunc vs FP32       : cos={cos_sim(gt_full_f, fp32_full):.4f}")
        print(f"  round vs FP32       : cos={cos_sim(gr_full_f, fp32_full):.4f}")
        print(f"  PL    vs FP32       : cos={cos_sim(pl_full, fp32_full):.4f}")
    finally:
        try:
            sock.sendall(struct.pack("<II", 0, 0))
        except Exception:
            pass
        sock.close()


if __name__ == "__main__":
    main()