#!/usr/bin/env python3
"""Minimal TCP tile server for PYNQ 2.5 (Python 3.6 / NumPy 1.13) -> axi_dma_0 @ 100 MHz."""
import socket
import struct
import time
import numpy as np
from pynq import Overlay, Clocks, allocate

BIT_PATH = "/home/xilinx/jupyter_notebooks/pynq_yolov8_int8.bit"
HOST, PORT = "0.0.0.0", 5555


def recv_exact(conn, n):
    buf = bytearray(n)
    view = memoryview(buf)
    got = 0
    while got < n:
        r = conn.recv_into(view[got:], min(65536, n - got))
        if not r:
            raise EOFError("Client disconnected")
        got += r
    return buf


def run_tile(dma_send, dma_recv, pkt_arr, n_in, n_out):
    hdr0 = int(pkt_arr[0])
    h_in = (hdr0 >> 24) & 0xFF
    w_in = (hdr0 >> 16) & 0xFF
    c_pad = (hdr0 >> 8) & 0xFF
    c_out = hdr0 & 0xFF
    if not (h_in > 0 and w_in > 0 and 0 < c_pad <= 252 and 0 < c_out <= 252):
        raise ValueError("Invalid tile header: h={} w={} c_pad={} c_out={}".format(h_in, w_in, c_pad, c_out))
    if n_out <= 0 or n_out > 65536:
        raise ValueError("Invalid output word count: {}".format(n_out))

    in_buf = None
    out_buf = None
    try:
        in_buf = allocate(shape=(n_in,), dtype=np.uint32)
        out_buf = allocate(shape=(n_out,), dtype=np.uint32)
        np.copyto(in_buf, pkt_arr)
        t0 = time.monotonic()
        dma_recv.transfer(out_buf)
        dma_send.transfer(in_buf)
        dma_send.wait()
        dma_recv.wait()
        dma_us = int((time.monotonic() - t0) * 1000000)
        out_bytes = np.array(out_buf, dtype=np.uint32).tobytes()
        return out_bytes, dma_us
    finally:
        if in_buf is not None and hasattr(in_buf, "freebuffer"):
            in_buf.freebuffer()
        if out_buf is not None and hasattr(out_buf, "freebuffer"):
            out_buf.freebuffer()


def main():
    print("Loading overlay...", flush=True)
    ol = Overlay(BIT_PATH)
    Clocks.fclk0_mhz = 100.0
    dma_send = ol.axi_dma_0.sendchannel
    dma_recv = ol.axi_dma_0.recvchannel
    print("OVERLAY_READY FCLK0={:.2f}MHz".format(Clocks.fclk0_mhz), flush=True)

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((HOST, PORT))
    srv.listen(1)
    print("LISTENING {}:{}".format(HOST, PORT), flush=True)

    while True:
        conn, addr = srv.accept()
        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        tiles = 0
        total_us = 0
        print("CLIENT_CONNECTED {}".format(addr), flush=True)
        try:
            while True:
                meta = recv_exact(conn, 8)
                n_in, n_out = struct.unpack("<II", meta)
                if n_in == 0:
                    print("CLIENT_DONE tiles={} pl_dma_s={:.3f}".format(tiles, total_us / 1e6), flush=True)
                    break
                if n_in < 4 or n_in > 131072:
                    msg = "Invalid n_in={}".format(n_in).encode("utf-8")
                    conn.sendall(struct.pack("<III", 0, len(msg), 0) + msg)
                    break
                raw = recv_exact(conn, n_in * 4)
                pkt_arr = np.frombuffer(raw, dtype=np.uint32)
                try:
                    out_bytes, dma_us = run_tile(dma_send, dma_recv, pkt_arr, n_in, n_out)
                    tiles += 1
                    total_us += dma_us
                    conn.sendall(struct.pack("<III", 1, len(out_bytes), dma_us) + out_bytes)
                except Exception as exc:
                    msg = str(exc).encode("utf-8")
                    print("TILE_ERR tiles={} err={}".format(tiles, exc), flush=True)
                    conn.sendall(struct.pack("<III", 0, len(msg), 0) + msg)
                    break
        except (EOFError, ConnectionResetError):
            print("CLIENT_CLOSED tiles={} pl_dma_s={:.3f}".format(tiles, total_us / 1e6), flush=True)
        finally:
            conn.close()


if __name__ == "__main__":
    main()