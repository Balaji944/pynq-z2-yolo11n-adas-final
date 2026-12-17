#!/usr/bin/env python3
"""Live Tk dashboard for the FPGA's one-line ADAS UART report.

Install:  python -m pip install pyserial
Run:      python host/adas_uart_dashboard.py --port COM5
          python host/adas_uart_dashboard.py --port /dev/ttyUSB0
"""

from __future__ import annotations

import argparse
import queue
import re
import threading
import tkinter as tk
from tkinter import ttk

try:
    import serial
except ImportError as exc:  # Friendly dependency message for Windows/Linux.
    raise SystemExit(
        "pyserial is required. Install it with: python -m pip install pyserial"
    ) from exc

REPORT_RE = re.compile(
    r"^ADAS,DEC=(?P<decision>[0-1]),REASON=(?P<reason>[0-7]),"
    r"MAX=(?P<max>[0-9A-Fa-f]{2}),SUM=(?P<sum>[0-9A-Fa-f]{8}),"
    r"ACTIVE=(?P<active>[0-9A-Fa-f]{8}),VECTORS=(?P<vectors>[0-9A-Fa-f]{2})$"
)
REASON_NAMES = (
    (0, "Global maximum threshold"),
    (1, "Activation sum threshold"),
    (2, "Active feature count threshold"),
)


def parse_report(line: str) -> dict[str, object] | None:
    match = REPORT_RE.match(line.strip())
    if not match:
        return None
    values = match.groupdict()
    reason = int(values["reason"], 16)
    active_reasons = [name for bit, name in REASON_NAMES if reason & (1 << bit)]
    return {
        "decision": "ALERT" if int(values["decision"], 16) else "NORMAL",
        "reason_hex": f"0x{reason:X}",
        "reasons": active_reasons or ["No threshold crossed"],
        "max": int(values["max"], 16),
        "sum": int(values["sum"], 16),
        "active": int(values["active"], 16),
        "vectors": int(values["vectors"], 16),
        "raw": line.strip(),
    }


class Dashboard:
    def __init__(self, root: tk.Tk, port: str, baud: int) -> None:
        self.root = root
        self.port = port
        self.baud = baud
        self.messages: queue.Queue[tuple[str, object]] = queue.Queue()
        self.stop_event = threading.Event()

        root.title("RISC-V CNN ADAS — FPGA Monitor")
        root.geometry("620x440")
        root.minsize(560, 400)

        outer = ttk.Frame(root, padding=18)
        outer.pack(fill="both", expand=True)
        ttk.Label(
            outer,
            text="RISC-V CNN ADAS SoC",
            font=("Segoe UI", 20, "bold"),
        ).pack(anchor="w")
        ttk.Label(
            outer,
            text=f"UART telemetry  •  {port}  •  {baud} baud",
            font=("Segoe UI", 10),
        ).pack(anchor="w", pady=(2, 14))

        self.status = tk.StringVar(value="Connecting to FPGA…")
        ttk.Label(outer, textvariable=self.status).pack(anchor="w", pady=(0, 12))

        self.decision = tk.StringVar(value="WAITING")
        self.decision_label = tk.Label(
            outer,
            textvariable=self.decision,
            font=("Segoe UI", 24, "bold"),
            fg="#555555",
            padx=16,
            pady=10,
            relief="groove",
        )
        self.decision_label.pack(fill="x", pady=(0, 14))

        grid = ttk.Frame(outer)
        grid.pack(fill="x")
        self.values: dict[str, tk.StringVar] = {}
        fields = (
            ("Output vectors", "vectors"),
            ("Global maximum", "max"),
            ("Activation sum", "sum"),
            ("Active features", "active"),
            ("Reason mask", "reason"),
        )
        for row, (label, key) in enumerate(fields):
            ttk.Label(grid, text=label, font=("Segoe UI", 10, "bold")).grid(
                row=row, column=0, sticky="w", padx=(0, 22), pady=5
            )
            var = tk.StringVar(value="—")
            self.values[key] = var
            ttk.Label(grid, textvariable=var, font=("Consolas", 11)).grid(
                row=row, column=1, sticky="w", pady=5
            )

        ttk.Label(outer, text="Thresholds crossed", font=("Segoe UI", 10, "bold")).pack(
            anchor="w", pady=(14, 4)
        )
        self.reasons = tk.StringVar(value="Waiting for a completed inference")
        ttk.Label(outer, textvariable=self.reasons, wraplength=570).pack(anchor="w")

        ttk.Label(outer, text="Last received frame", font=("Segoe UI", 10, "bold")).pack(
            anchor="w", pady=(14, 4)
        )
        self.raw = tk.StringVar(value="—")
        ttk.Label(outer, textvariable=self.raw, font=("Consolas", 8), wraplength=570).pack(
            anchor="w"
        )

        self.reader = threading.Thread(target=self._read_serial, daemon=True)
        self.reader.start()
        self.root.after(100, self._drain_messages)
        self.root.protocol("WM_DELETE_WINDOW", self.close)

    def _read_serial(self) -> None:
        try:
            with serial.Serial(self.port, self.baud, timeout=0.25) as connection:
                self.messages.put(("status", f"Connected — listening on {self.port}"))
                while not self.stop_event.is_set():
                    raw = connection.readline()
                    if not raw:
                        continue
                    line = raw.decode("ascii", errors="replace").strip()
                    if not line:
                        continue
                    report = parse_report(line)
                    if report is not None:
                        self.messages.put(("report", report))
                    else:
                        self.messages.put(("status", f"Received unrecognized line: {line[:90]}"))
        except Exception as exc:  # Serial errors should be visible in the UI.
            self.messages.put(("status", f"Serial connection error: {exc}"))

    def _drain_messages(self) -> None:
        try:
            while True:
                kind, payload = self.messages.get_nowait()
                if kind == "status":
                    self.status.set(str(payload))
                elif kind == "report":
                    self._show_report(payload)
        except queue.Empty:
            pass
        if not self.stop_event.is_set():
            self.root.after(100, self._drain_messages)

    def _show_report(self, report: object) -> None:
        assert isinstance(report, dict)
        decision = str(report["decision"])
        self.decision.set(decision)
        self.decision_label.configure(fg="#b42318" if decision == "ALERT" else "#16794b")
        self.values["vectors"].set(str(report["vectors"]))
        self.values["max"].set(str(report["max"]))
        self.values["sum"].set(f"{report['sum']:,}")
        self.values["active"].set(f"{report['active']:,}")
        self.values["reason"].set(str(report["reason_hex"]))
        self.reasons.set("; ".join(report["reasons"]))
        self.raw.set(str(report["raw"]))
        self.status.set("Inference report received")

    def close(self) -> None:
        self.stop_event.set()
        self.root.destroy()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", required=True, help="Serial port, e.g. COM5 or /dev/ttyUSB0")
    parser.add_argument("--baud", type=int, default=115200)
    args = parser.parse_args()

    root = tk.Tk()
    Dashboard(root, args.port, args.baud)
    root.mainloop()


if __name__ == "__main__":
    main()
