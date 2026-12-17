"""Host-side tiling and binary protocol for the Basys 3 window detector."""

from __future__ import annotations

import struct
from pathlib import Path

TILE_SIZE = 160
TILE_STRIDE = 120
DEFAULT_BAUD = 3_000_000
CLASS_NAMES = ("vehicle",)
TILE_HEADER = struct.Struct("<4s7H")  # magic, seq, image W/H, index/count, x/y
RESULT_HEADER = struct.Struct("<4sHHB")  # magic, seq, index, detection count
DETECTION = struct.Struct("<BBHHHH")  # class, score, global x1/y1/x2/y2


def crc16_ccitt_false(data: bytes) -> int:
    crc = 0xFFFF
    for value in data:
        crc ^= value << 8
        for _ in range(8):
            crc = ((crc << 1) ^ 0x1021) & 0xFFFF if crc & 0x8000 else (crc << 1) & 0xFFFF
    return crc


def tile_origins(length: int, tile: int = TILE_SIZE, stride: int = TILE_STRIDE) -> list[int]:
    if length <= tile:
        return [0]
    origins = list(range(0, length - tile + 1, stride))
    edge = length - tile
    if origins[-1] != edge:
        origins.append(edge)
    return origins


def image_tiles(image_path: Path):
    """Yield original-resolution grayscale tiles; the whole image is never resized."""
    from PIL import Image

    with Image.open(image_path) as source:
        image = source.convert("L")
    width, height = image.size
    xs, ys = tile_origins(width), tile_origins(height)
    coordinates = [(x, y) for y in ys for x in xs]
    for index, (x, y) in enumerate(coordinates):
        tile = image.crop((x, y, x + TILE_SIZE, y + TILE_SIZE))
        yield index, len(coordinates), width, height, x, y, tile.tobytes()


def make_tile_packet(sequence: int, index: int, count: int, width: int, height: int,
                     x: int, y: int, pixels: bytes) -> bytes:
    if len(pixels) != TILE_SIZE * TILE_SIZE:
        raise ValueError(f"Expected {TILE_SIZE*TILE_SIZE} pixel bytes, got {len(pixels)}")
    header = TILE_HEADER.pack(b"TIL1", sequence, width, height, index, count, x, y)
    body = header[4:] + pixels
    return header + pixels + struct.pack("<H", crc16_ccitt_false(body))


def read_exact(connection, size: int) -> bytes:
    data = bytearray()
    while len(data) < size:
        block = connection.read(size-len(data))
        if not block:
            raise TimeoutError(f"Timed out waiting for FPGA response ({len(data)}/{size} bytes)")
        data.extend(block)
    return bytes(data)


def read_tile_result(connection, sequence: int, expected_index: int):
    header = read_exact(connection, RESULT_HEADER.size)
    magic, got_sequence, tile_index, count = RESULT_HEADER.unpack(header)
    if magic != b"TRES":
        raise ValueError(f"Unexpected FPGA response: {header!r}")
    if got_sequence != sequence or tile_index != expected_index:
        raise ValueError(f"Out-of-order tile result: sequence={got_sequence}, tile={tile_index}")
    if count > 16:
        raise ValueError(f"Invalid detection count {count}")
    tail = read_exact(connection, count * DETECTION.size + 2)
    body = header[4:] + tail[:-2]
    received_crc = struct.unpack("<H", tail[-2:])[0]
    expected_crc = crc16_ccitt_false(body)
    if received_crc != expected_crc:
        raise ValueError(f"Result CRC mismatch: received {received_crc:04X}, expected {expected_crc:04X}")
    records = [DETECTION.unpack_from(tail, i*DETECTION.size) for i in range(count)]
    for record in records:
        cls=record[0]
        if cls >= len(CLASS_NAMES):
            raise ValueError(f"Invalid FPGA detection record: {record}")
    return [record for record in records if record[2] < record[4] and record[3] < record[5]]


def suppress_overlaps(boxes, iou_threshold: float = 0.35, img_size=None, min_pre_score: float = 0.35):
    """Filter low-confidence hardware cells first, then merge overlapping vehicle boxes."""
    img_w, img_h = img_size if img_size is not None else (1280, 720)
    sky_cutoff = int(img_h * 0.33)

    filtered = []
    for cls, score, x1, y1, x2, y2 in boxes:
        score = float(score)
        if score < min_pre_score:
            continue
        w = max(0, x2 - x1)
        h = max(0, y2 - y1)
        if w < 22 or h < 16:
            continue
        if 0.5 * (y1 + y2) < sky_cutoff:
            continue
        aspect = w / max(h, 1)
        if aspect > 3.2 or aspect < 0.45:
            continue
        filtered.append((cls, score, int(x1), int(y1), int(x2), int(y2)))

    merged_all = []
    for cls in range(len(CLASS_NAMES)):
        clusters = [list(b) for b in filtered if b[0] == cls]
        changed = True
        while changed:
            changed = False
            clusters.sort(key=lambda b: b[1], reverse=True)
            next_clusters = []
            used = [False] * len(clusters)
            for i in range(len(clusters)):
                if used[i]:
                    continue
                cur = clusters[i][:]
                used[i] = True
                for j in range(i + 1, len(clusters)):
                    if used[j]:
                        continue
                    cand = clusters[j]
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
                        and uw <= 280
                        and uh <= 210
                        and 0.60 <= (uw / max(uh, 1)) <= 3.0
                    )

                    if iou > iou_threshold or iomin > 0.50 or same_car:
                        cur[1] = max(cur[1], cand[1])
                        cur[2], cur[3], cur[4], cur[5] = ux1, uy1, ux2, uy2
                        used[j] = True
                        changed = True
                next_clusters.append(cur)
            clusters = next_clusters
        merged_all.extend(tuple(c) for c in clusters)

    return sorted(merged_all, key=lambda b: b[1], reverse=True)
