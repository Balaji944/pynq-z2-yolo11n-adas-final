"""Validate deployment files and reproduce the recorded figures without a board."""
import csv
import hashlib
import json
import re
from pathlib import Path
from statistics import mean
from xml.etree import ElementTree

ROOT = Path(__file__).resolve().parents[1]
RESULTS = ROOT / "results"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def main():
    for line in (RESULTS / "SHA256SUMS").read_text().splitlines():
        expected, name = line.split("  ", 1)
        actual = hashlib.sha256((ROOT / name).read_bytes()).hexdigest()
        require(actual == expected, f"Checksum mismatch in {name}")
    config = json.loads((ROOT / "runs/yolov8_int8_preview/pynq_int8_package/meta.json").read_text(encoding="utf-8-sig"))
    require(config["imgsz"] == 320 and config["base_weights"] == "yolo11n.pt", "Unexpected demo configuration")
    handoff = ElementTree.parse(ROOT / "build_pynq_yolov8_int8/out/pynq_yolov8_int8.hwh")
    require(any(e.get("INSTANCE") == "axi_dma_0" for e in handoff.iter()), "Missing DMA in handoff")
    build = (ROOT / "scripts/build_pynq_yolov8_accel.tcl").read_text()
    sources = re.findall(r'"\./((?:rtl|firmware)/[^"]+)"', build)
    require(len(sources) == 5 and all((ROOT / f).is_file() for f in sources), "Check Vivado sources")
    for name in re.findall(r'\]\(([^)]+)\)', (ROOT / "README.md").read_text(encoding="utf8")):
        if not name.startswith(("https://", "#")):
            require((ROOT / name).exists(), f"Missing README target {name}")
    rows = []
    for f in sorted((RESULTS / "metrics").glob("*_metrics.csv")):
        with f.open(encoding="utf-8-sig", newline="") as stream:
            clip = list(csv.DictReader(stream))
        rows.extend(clip)
        print(f"{f.stem:<38} {len(clip):2} frames, {mean(float(x['end_to_end_s']) for x in clip):.3f} s/frame")
    paired = [r for r in rows if "tp_same_cls" in r]
    require((len(rows), len(paired)) == (43, 24), "Unexpected sample counts")
    require(all(int(r["tiles"]) == 257 for r in rows), "Unexpected tile count")
    for r in paired:
        pairs = int(r["tp_same_cls"]) + int(r["cls_flip"])
        require(pairs + int(r["fn_miss"]) == int(r["fp32_count"]), "FP32 count mismatch")
        require(pairs + int(r["fp_extra"]) == int(r["pl_count"]), "Hybrid count mismatch")
    fp, hy, same, flips = [sum(int(r[k]) for r in paired) for k in ("fp32_count", "pl_count", "tp_same_cls", "cls_flip")]
    print(f"{len(rows)} frames, {sum(int(r['tiles']) for r in rows)} tiles")
    for k in ("pl_dma_s", "rpc_net_s", "cpu_rem_s", "end_to_end_s"):
        print(f"{k} mean {mean(float(r[k]) for r in rows):.6f} s")
    print(f"{len(paired)} paired frames, FP32 {fp}, hybrid {hy}, same class {same}, class changes {flips}")
    print(f"Same-class F1 vs FP32 {2*same/(fp+hy):.2%}")


if __name__ == "__main__":
    main()
