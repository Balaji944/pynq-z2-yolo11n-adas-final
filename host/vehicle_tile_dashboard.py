"""Presentation-grade dark telemetry dashboard for the Basys 3 FPGA tile vehicle detector."""

from __future__ import annotations

import threading
import time
import tkinter as tk
from pathlib import Path
from tkinter import filedialog, messagebox, ttk

import serial
from PIL import Image, ImageDraw, ImageFont, ImageTk
from serial.tools import list_ports

try:
    from .vehicle_tile_protocol import (
        CLASS_NAMES,
        DEFAULT_BAUD,
        TILE_SIZE,
        TILE_STRIDE,
        image_tiles,
        make_tile_packet,
        read_tile_result,
        suppress_overlaps,
        tile_origins,
    )
except ImportError:
    from vehicle_tile_protocol import (
        CLASS_NAMES,
        DEFAULT_BAUD,
        TILE_SIZE,
        TILE_STRIDE,
        image_tiles,
        make_tile_packet,
        read_tile_result,
        suppress_overlaps,
        tile_origins,
    )


# Color palette (Dark Hardware Telemetry)
BG_ROOT = "#0B0F17"
BG_PANEL = "#111827"
BG_CARD = "#161F30"
BG_CANVAS = "#080B11"
BORDER = "#243044"
TEXT_PRIMARY = "#F3F4F6"
TEXT_MUTED = "#9CA3AF"
ACCENT_PRIMARY = "#00E5A8"
ACCENT_PRIMARY_DARK = "#06131A"
ACCENT_INFO = "#38BDF8"
ACCENT_WARN = "#F59E0B"
ACCENT_ERR = "#EF4444"
ACCENT_HIGHLIGHT = "#FFD166"

CLASS_COLORS = ("#00E5A8", "#38BDF8", "#F59E0B", "#C084FC", "#FB7185")


def _load_font(size: int):
    for font_name in ("segoeui.ttf", "arial.ttf", "DejaVuSans.ttf"):
        try:
            return ImageFont.truetype(font_name, size=size)
        except OSError:
            continue
    return ImageFont.load_default()


class VehicleTileDashboard:
    def __init__(self, root: tk.Tk):
        self.root = root
        self.root.title("RISC-V + CNN ADAS SoC  |  Basys 3 FPGA Real-Time Tile Vehicle Detector")
        self.root.geometry("1340x860")
        self.root.minsize(1100, 720)
        self.root.configure(bg=BG_ROOT)

        self.image_path: Path | None = None
        self.original: Image.Image | None = None
        self.preview: ImageTk.PhotoImage | None = None
        self.raw_detections: list[tuple[int, int, int, int, int, int]] = []
        self.filtered_detections: list[tuple[int, int, int, int, int, int]] = []
        self.selected_det_idx: int | None = None
        self.port_map: dict[str, str] = {}

        # State variables
        self.port_display = tk.StringVar()
        self.baud_var = tk.StringVar(value=str(DEFAULT_BAUD))
        self.status_var = tk.StringVar(value="Ready — Load a road image and select the Basys 3 USB-UART port.")
        self.badge_var = tk.StringVar(value="IDLE")

        self.kpi_vehicles_var = tk.StringVar(value="0")
        self.kpi_vehicles_sub = tk.StringVar(value="Awaiting FPGA inference")
        self.kpi_tiles_var = tk.StringVar(value="0 / 0")
        self.kpi_tiles_sub = tk.StringVar(value=f"{TILE_SIZE}x{TILE_SIZE} px • stride {TILE_STRIDE}")
        self.kpi_latency_var = tk.StringVar(value="0.00 s")
        self.kpi_latency_sub = tk.StringVar(value="TX: 0.00s • FPGA+RX: 0.00s")
        self.kpi_throughput_var = tk.StringVar(value="—")
        self.kpi_throughput_sub = tk.StringVar(value=f"{DEFAULT_BAUD:,} baud (8-N-1)")

        self.conf_threshold = tk.DoubleVar(value=0.00)
        self.conf_label_var = tk.StringVar(value="0.00")
        self.show_grid = tk.BooleanVar(value=False)
        self.show_labels = tk.BooleanVar(value=True)
        self.progress_var = tk.DoubleVar(value=0.0)

        self._configure_styles()
        self._build_ui()
        self.refresh_ports()

    def _configure_styles(self):
        style = ttk.Style(self.root)
        style.theme_use("clam")

        style.configure(".", background=BG_PANEL, foreground=TEXT_PRIMARY, font=("Segoe UI", 10))
        style.configure("Root.TFrame", background=BG_ROOT)
        style.configure("Panel.TFrame", background=BG_PANEL)
        style.configure("Card.TFrame", background=BG_CARD)

        style.configure("HeaderTitle.TLabel", background=BG_PANEL, foreground=TEXT_PRIMARY, font=("Segoe UI", 17, "bold"))
        style.configure("HeaderSub.TLabel", background=BG_PANEL, foreground=TEXT_MUTED, font=("Segoe UI", 9))
        style.configure("Field.TLabel", background=BG_PANEL, foreground=TEXT_MUTED, font=("Segoe UI", 9, "bold"))
        style.configure("Status.TLabel", background=BG_PANEL, foreground=ACCENT_INFO, font=("Segoe UI", 9))

        style.configure("KpiTitle.TLabel", background=BG_CARD, foreground=TEXT_MUTED, font=("Segoe UI", 8, "bold"))
        style.configure("KpiValue.TLabel", background=BG_CARD, foreground=TEXT_PRIMARY, font=("Segoe UI", 18, "bold"))
        style.configure("KpiAccent.TLabel", background=BG_CARD, foreground=ACCENT_PRIMARY, font=("Segoe UI", 18, "bold"))
        style.configure("KpiSub.TLabel", background=BG_CARD, foreground=TEXT_MUTED, font=("Segoe UI", 8))

        style.configure(
            "Secondary.TButton",
            background=BG_CARD,
            foreground=TEXT_PRIMARY,
            bordercolor=BORDER,
            focuscolor=BG_CARD,
            padding=(12, 6),
            font=("Segoe UI", 9, "bold"),
        )
        style.map(
            "Secondary.TButton",
            background=[("active", "#22304A"), ("disabled", "#111827")],
            foreground=[("disabled", "#4B5563")],
        )

        style.configure(
            "Primary.TButton",
            background=ACCENT_PRIMARY,
            foreground=ACCENT_PRIMARY_DARK,
            bordercolor=ACCENT_PRIMARY,
            focuscolor=ACCENT_PRIMARY,
            padding=(16, 6),
            font=("Segoe UI", 9, "bold"),
        )
        style.map(
            "Primary.TButton",
            background=[("active", "#34F5C1"), ("disabled", "#1E3A3A")],
            foreground=[("disabled", "#6B7280")],
        )

        style.configure(
            "Dark.TCombobox",
            fieldbackground=BG_CARD,
            background=BG_CARD,
            foreground=TEXT_PRIMARY,
            arrowcolor=ACCENT_PRIMARY,
            bordercolor=BORDER,
            padding=4,
        )
        style.map("Dark.TCombobox", fieldbackground=[("readonly", BG_CARD)], foreground=[("readonly", TEXT_PRIMARY)])

        style.configure(
            "Dark.TEntry",
            fieldbackground=BG_CARD,
            foreground=TEXT_PRIMARY,
            insertcolor=TEXT_PRIMARY,
            bordercolor=BORDER,
            padding=4,
        )

        style.configure(
            "Dark.TCheckbutton",
            background=BG_PANEL,
            foreground=TEXT_PRIMARY,
            focuscolor=BG_PANEL,
            font=("Segoe UI", 9),
        )
        style.map("Dark.TCheckbutton", background=[("active", BG_PANEL)])

        style.configure(
            "Dark.Horizontal.TScale",
            background=BG_PANEL,
            troughcolor=BG_CARD,
            bordercolor=BORDER,
        )

        style.configure(
            "Telemetry.Horizontal.TProgressbar",
            troughcolor=BG_CARD,
            background=ACCENT_PRIMARY,
            bordercolor=BORDER,
            lightcolor=ACCENT_PRIMARY,
            darkcolor=ACCENT_PRIMARY,
            thickness=6,
        )

        style.configure(
            "Det.Treeview",
            background=BG_CARD,
            fieldbackground=BG_CARD,
            foreground=TEXT_PRIMARY,
            bordercolor=BORDER,
            rowheight=26,
            font=("Consolas", 9),
        )
        style.configure(
            "Det.Treeview.Heading",
            background=BG_PANEL,
            foreground=TEXT_MUTED,
            bordercolor=BORDER,
            font=("Segoe UI", 8, "bold"),
        )
        style.map("Det.Treeview", background=[("selected", "#1E3A5F")], foreground=[("selected", ACCENT_PRIMARY)])

    def _build_ui(self):
        # 1. Top Header Bar
        header = tk.Frame(self.root, bg=BG_PANEL, highlightbackground=BORDER, highlightthickness=1)
        header.pack(fill="x", padx=12, pady=(12, 6))

        title_col = ttk.Frame(header, style="Panel.TFrame", padding=(14, 10))
        title_col.pack(side="left", fill="y")
        ttk.Label(title_col, text="RISC-V + CNN ADAS SoC", style="HeaderTitle.TLabel").pack(anchor="w")
        ttk.Label(
            title_col,
            text="Basys 3 Artix-7 FPGA Hardware Accelerator  •  160×160 INT8 Sliding-Window Vehicle Detector",
            style="HeaderSub.TLabel",
        ).pack(anchor="w", pady=(2, 0))

        badge_wrap = ttk.Frame(header, style="Panel.TFrame", padding=(14, 12))
        badge_wrap.pack(side="right")
        self.badge_label = tk.Label(
            badge_wrap,
            textvariable=self.badge_var,
            bg="#1E293B",
            fg=ACCENT_INFO,
            font=("Segoe UI", 9, "bold"),
            padx=12,
            pady=4,
        )
        self.badge_label.pack()

        # 2. Control Toolbar
        toolbar = tk.Frame(self.root, bg=BG_PANEL, highlightbackground=BORDER, highlightthickness=1)
        toolbar.pack(fill="x", padx=12, pady=(0, 8))

        row1 = ttk.Frame(toolbar, style="Panel.TFrame", padding=(12, 8))
        row1.pack(fill="x")

        self.choose_button = ttk.Button(row1, text="Choose Road Image", style="Secondary.TButton", command=self.choose_image)
        self.choose_button.pack(side="left")

        ttk.Label(row1, text="COM PORT", style="Field.TLabel").pack(side="left", padx=(16, 6))
        self.ports_combo = ttk.Combobox(row1, textvariable=self.port_display, width=28, state="readonly", style="Dark.TCombobox")
        self.ports_combo.pack(side="left")
        ttk.Button(row1, text="Refresh", style="Secondary.TButton", command=self.refresh_ports).pack(side="left", padx=(6, 0))

        ttk.Label(row1, text="BAUD", style="Field.TLabel").pack(side="left", padx=(16, 6))
        ttk.Entry(row1, textvariable=self.baud_var, width=11, style="Dark.TEntry", font=("Consolas", 10)).pack(side="left")

        self.save_button = ttk.Button(
            row1, text="Save Annotated", style="Secondary.TButton", command=self.save_overlay, state="disabled"
        )
        self.save_button.pack(side="right")

        self.run_button = ttk.Button(
            row1, text="▶  Upload & Detect on FPGA", style="Primary.TButton", command=self.start_detection
        )
        self.run_button.pack(side="right", padx=(0, 8))

        # Filter & Overlay Controls Sub-bar
        row2 = ttk.Frame(toolbar, style="Panel.TFrame", padding=(12, 4, 12, 8))
        row2.pack(fill="x")

        ttk.Label(row2, text="MIN CONFIDENCE", style="Field.TLabel").pack(side="left")
        self.conf_slider = ttk.Scale(
            row2,
            from_=0.0,
            to=0.95,
            variable=self.conf_threshold,
            orient="horizontal",
            length=150,
            style="Dark.Horizontal.TScale",
            command=self._on_filter_change,
        )
        self.conf_slider.pack(side="left", padx=(8, 6))
        ttk.Label(row2, textvariable=self.conf_label_var, style="Status.TLabel", width=5).pack(side="left")

        ttk.Checkbutton(
            row2,
            text="Show 160×160 Tile Grid",
            variable=self.show_grid,
            style="Dark.TCheckbutton",
            command=self.draw_preview,
        ).pack(side="left", padx=(18, 0))

        ttk.Checkbutton(
            row2,
            text="Show Score Tags",
            variable=self.show_labels,
            style="Dark.TCheckbutton",
            command=self.draw_preview,
        ).pack(side="left", padx=(14, 0))

        ttk.Label(row2, textvariable=self.status_var, style="Status.TLabel").pack(side="right")

        self.progress_bar = ttk.Progressbar(
            toolbar, variable=self.progress_var, maximum=100.0, mode="determinate", style="Telemetry.Horizontal.TProgressbar"
        )
        self.progress_bar.pack(fill="x", padx=12, pady=(0, 8))

        # 3. KPI Telemetry Cards Row
        kpi_row = ttk.Frame(self.root, style="Root.TFrame")
        kpi_row.pack(fill="x", padx=12, pady=(0, 8))
        for col_idx in range(4):
            kpi_row.columnconfigure(col_idx, weight=1, uniform="kpi")

        self._make_kpi_card(kpi_row, 0, "DETECTED VEHICLES", self.kpi_vehicles_var, self.kpi_vehicles_sub, accent=True)
        self._make_kpi_card(kpi_row, 1, "TILE PIPELINE", self.kpi_tiles_var, self.kpi_tiles_sub)
        self._make_kpi_card(kpi_row, 2, "END-TO-END LATENCY", self.kpi_latency_var, self.kpi_latency_sub)
        self._make_kpi_card(kpi_row, 3, "UART LINK THROUGHPUT", self.kpi_throughput_var, self.kpi_throughput_sub)

        # 4. Main Content Area (Image Viewport + Detection Inspector)
        workspace = ttk.Frame(self.root, style="Root.TFrame")
        workspace.pack(fill="both", expand=True, padx=12, pady=(0, 12))

        # Left Viewport Frame
        viewport_outer = tk.Frame(workspace, bg=BG_PANEL, highlightbackground=BORDER, highlightthickness=1)
        viewport_outer.pack(side="left", fill="both", expand=True, padx=(0, 8))

        vp_header = ttk.Frame(viewport_outer, style="Panel.TFrame", padding=(10, 6))
        vp_header.pack(fill="x")
        ttk.Label(vp_header, text="LIVE ROAD FRAME & HARDWARE OVERLAY", style="Field.TLabel").pack(side="left")
        self.image_meta_var = tk.StringVar(value="No image loaded")
        ttk.Label(vp_header, textvariable=self.image_meta_var, style="HeaderSub.TLabel").pack(side="right")

        self.canvas = tk.Canvas(viewport_outer, background=BG_CANVAS, highlightthickness=0)
        self.canvas.pack(fill="both", expand=True, padx=8, pady=(0, 8))
        self.canvas.bind("<Configure>", lambda _event: self.draw_preview())

        # Right Inspector Sidebar
        sidebar = tk.Frame(workspace, bg=BG_PANEL, width=320, highlightbackground=BORDER, highlightthickness=1)
        sidebar.pack(side="right", fill="y")
        sidebar.pack_propagate(False)

        sb_header = ttk.Frame(sidebar, style="Panel.TFrame", padding=(10, 8))
        sb_header.pack(fill="x")
        ttk.Label(sb_header, text="FPGA DETECTION LOG", style="Field.TLabel").pack(side="left")
        ttk.Label(sb_header, text="Click row to highlight", style="HeaderSub.TLabel").pack(side="right")

        tree_wrap = ttk.Frame(sidebar, style="Panel.TFrame", padding=(8, 0, 8, 8))
        tree_wrap.pack(fill="both", expand=True)

        columns = ("id", "cls", "score", "box")
        self.det_tree = ttk.Treeview(tree_wrap, columns=columns, show="headings", style="Det.Treeview", selectmode="browse")
        self.det_tree.heading("id", text="#")
        self.det_tree.heading("cls", text="Class")
        self.det_tree.heading("score", text="Conf")
        self.det_tree.heading("box", text="BBox (x1,y1,x2,y2)")
        self.det_tree.column("id", width=32, anchor="center")
        self.det_tree.column("cls", width=66, anchor="w")
        self.det_tree.column("score", width=52, anchor="center")
        self.det_tree.column("box", width=140, anchor="w")
        self.det_tree.pack(side="left", fill="both", expand=True)

        scroll = ttk.Scrollbar(tree_wrap, orient="vertical", command=self.det_tree.yview)
        self.det_tree.configure(yscrollcommand=scroll.set)
        scroll.pack(side="right", fill="y")
        self.det_tree.bind("<<TreeviewSelect>>", self._on_tree_select)

        # Hardware Spec Summary Card at bottom of sidebar
        spec_card = tk.Frame(sidebar, bg=BG_CARD, highlightbackground=BORDER, highlightthickness=1)
        spec_card.pack(fill="x", padx=8, pady=(0, 8))
        spec_inner = ttk.Frame(spec_card, style="Card.TFrame", padding=10)
        spec_inner.pack(fill="x")
        ttk.Label(spec_inner, text="BASYS 3 HARDWARE PIPELINE", style="KpiTitle.TLabel").pack(anchor="w", pady=(0, 4))
        specs = [
            "Device: Xilinx Artix-7 XC7A35T",
            "Clock: 100 MHz (Timing Closed)",
            "Tile Input: 160×160 Grayscale (25.6 KB)",
            "Ingress: Dual Ping-Pong BRAM Banks",
            "Compute: Quantized INT8 CNN + Box Dec",
        ]
        for line in specs:
            ttk.Label(spec_inner, text=f"• {line}", style="KpiSub.TLabel").pack(anchor="w", pady=1)

    def _make_kpi_card(self, parent, col: int, title: str, val_var: tk.StringVar, sub_var: tk.StringVar, accent: bool = False):
        pad = (0, 6) if col < 3 else (0, 0)
        outer = tk.Frame(parent, bg=BG_CARD, highlightbackground=BORDER, highlightthickness=1)
        outer.grid(row=0, column=col, sticky="nsew", padx=pad)
        inner = ttk.Frame(outer, style="Card.TFrame", padding=(12, 8))
        inner.pack(fill="both", expand=True)
        ttk.Label(inner, text=title, style="KpiTitle.TLabel").pack(anchor="w")
        ttk.Label(inner, textvariable=val_var, style="KpiAccent.TLabel" if accent else "KpiValue.TLabel").pack(anchor="w", pady=(2, 1))
        ttk.Label(inner, textvariable=sub_var, style="KpiSub.TLabel").pack(anchor="w")

    def _set_badge(self, text: str, fg: str, bg: str):
        self.badge_var.set(text)
        self.badge_label.configure(fg=fg, bg=bg)

    def refresh_ports(self):
        ports = list(list_ports.comports())
        self.port_map.clear()
        display_items = []
        preferred_item = None

        for p in ports:
            desc = (p.description or "").strip()
            if desc and p.device not in desc:
                label = f"{p.device} — {desc}"
            else:
                label = desc or p.device
            self.port_map[label] = p.device
            display_items.append(label)

            upper_info = f"{desc} {p.hwid or ''}".upper()
            if preferred_item is None and any(tag in upper_info for tag in ("USB", "FTDI", "UART", "SERIAL")):
                if "BLUETOOTH" not in upper_info:
                    preferred_item = label

        self.ports_combo["values"] = display_items
        if display_items:
            if self.port_display.get() not in self.port_map:
                self.port_display.set(preferred_item or display_items[0])
        else:
            self.port_display.set("")
            self.status_var.set("No serial port detected — Connect the Basys 3 PROG/UART cable and click Refresh.")

    def _selected_port_device(self) -> str:
        chosen = self.port_display.get()
        return self.port_map.get(chosen, chosen.split(" ")[0] if chosen else "")

    def choose_image(self):
        default_dir = Path("demo_test_images")
        if not default_dir.exists():
            default_dir = Path("data") if Path("data").exists() else Path(".")
        name = filedialog.askopenfilename(
            initialdir=str(default_dir.resolve()),
            filetypes=[("Road images", "*.png *.jpg *.jpeg *.bmp *.webp"), ("All files", "*.*")],
        )
        if not name:
            return
        try:
            with Image.open(name) as source:
                self.original = source.convert("RGB")
            if self.original.width < TILE_SIZE or self.original.height < TILE_SIZE:
                raise ValueError(f"Image must be at least {TILE_SIZE}x{TILE_SIZE} pixels.")
            self.image_path = Path(name)
            self.raw_detections = []
            self.filtered_detections = []
            self.selected_det_idx = None
            self._refresh_detection_table()
            self.save_button.configure(state="disabled")
            self.progress_var.set(0.0)

            t_count = len(tile_origins(self.original.width)) * len(tile_origins(self.original.height))
            self.image_meta_var.set(f"{self.image_path.name}  ({self.original.width}×{self.original.height})")
            self.kpi_vehicles_var.set("0")
            self.kpi_vehicles_sub.set("Ready to stream to FPGA")
            self.kpi_tiles_var.set(f"0 / {t_count}")
            self.kpi_tiles_sub.set(f"{t_count * 25.6:.1f} KB total grayscale payload")
            self.kpi_latency_var.set("0.00 s")
            self.kpi_latency_sub.set("TX: 0.00s • FPGA+RX: 0.00s")
            self.status_var.set(f"Loaded {self.image_path.name} ({t_count} tiles). Click 'Upload & Detect on FPGA'.")
            self._set_badge("READY", ACCENT_INFO, "#172554")
            self.draw_preview()
        except Exception as exc:
            messagebox.showerror("Image Error", str(exc))

    def start_detection(self):
        if self.image_path is None:
            messagebox.showinfo("Choose an Image", "Select a road image first.")
            return
        port = self._selected_port_device()
        if not port:
            messagebox.showinfo("Select a COM Port", "Connect the Basys 3 board and select its COM port.")
            return
        try:
            baud = int(self.baud_var.get())
        except ValueError:
            messagebox.showerror("Invalid Baud Rate", "Enter a numeric baud rate matching the FPGA bitstream (e.g. 3000000).")
            return

        self.run_button.configure(state="disabled")
        self.choose_button.configure(state="disabled")
        self.save_button.configure(state="disabled")
        self.raw_detections = []
        self.filtered_detections = []
        self.selected_det_idx = None
        self._refresh_detection_table()
        self.progress_var.set(0.0)
        self._set_badge("STREAMING", ACCENT_WARN, "#451A03")
        self.kpi_throughput_sub.set(f"{baud:,} baud (8-N-1)")
        self.draw_preview()

        threading.Thread(target=self.run_inference, args=(self.image_path, port, baud), daemon=True).start()

    def _update_stream_progress(self, next_send: int, next_recv: int, tile_total: int, baud: int):
        pct = (next_recv / max(1, tile_total)) * 100.0
        self.progress_var.set(pct)
        self.kpi_tiles_var.set(f"{next_recv} / {tile_total}")
        self.status_var.set(
            f"Streaming & inferring tiles: sent {next_send}/{tile_total}, received {next_recv}/{tile_total} @ {baud:,} baud"
        )

    def run_inference(self, image_path: Path, port: str, baud: int):
        total_started = time.monotonic()
        tx_seconds = 0.0
        rx_wait_seconds = 0.0
        bytes_sent = 0
        try:
            tiles = list(image_tiles(image_path))
            tile_total = len(tiles)
            detections = []

            with serial.Serial(port, baud, timeout=15.0, write_timeout=15.0) as connection:
                orig_w, orig_h = self.original.width, self.original.height
                work_items = [(1, *t) for t in tiles]
                if orig_w >= 800 and orig_h >= 480:
                    import tempfile
                    with tempfile.NamedTemporaryFile(suffix=".png", delete=False) as tf:
                        tmp_coarse = Path(tf.name)
                    try:
                        self.original.resize((orig_w // 2, orig_h // 2)).save(tmp_coarse)
                        work_items.extend((2, *t) for t in image_tiles(tmp_coarse))
                    finally:
                        tmp_coarse.unlink(missing_ok=True)
                tile_total = len(work_items)
                time.sleep(0.15)
                connection.reset_input_buffer()
                sequence = int(time.time() * 1000) & 0xFFFF
                next_send = 0
                next_recv = 0

                while next_recv < tile_total:
                    while next_send < tile_total and (next_send - next_recv) < 1:
                        scale, index, count, width, height, x, y, pixels = work_items[next_send]
                        packet = make_tile_packet(sequence, index, count, width, height, x, y, pixels)
                        t0 = time.monotonic()
                        written = connection.write(packet)
                        connection.flush()
                        tx_seconds += time.monotonic() - t0
                        if written != len(packet):
                            raise IOError(f"Short UART write: {written}/{len(packet)} bytes")
                        bytes_sent += written
                        next_send += 1
                        if next_send == 1 or next_send % 5 == 0 or next_send == tile_total:
                            self.root.after(0, self._update_stream_progress, next_send, next_recv, tile_total, baud)

                    t1 = time.monotonic()
                    scale_rx, expected_idx, _, _, _, _, _, _ = work_items[next_recv]
                    tile_dets = read_tile_result(connection, sequence, expected_idx)
                    if scale_rx > 1:
                        tile_dets = [
                            (c, s, min(orig_w, x1 * scale_rx), min(orig_h, y1 * scale_rx),
                             min(orig_w, x2 * scale_rx), min(orig_h, y2 * scale_rx))
                            for (c, s, x1, y1, x2, y2) in tile_dets
                        ]
                    rx_wait_seconds += time.monotonic() - t1
                    detections.extend(tile_dets)
                    next_recv += 1
                    if next_recv % 5 == 0 or next_recv == tile_total:
                        self.root.after(0, self._update_stream_progress, next_send, next_recv, tile_total, baud)

            raw_count = len(detections)
            merged = suppress_overlaps(detections, img_size=(orig_w, orig_h))
            total_elapsed = time.monotonic() - total_started
            self.root.after(
                0,
                self.finish,
                merged,
                raw_count,
                total_elapsed,
                tx_seconds,
                rx_wait_seconds,
                tile_total,
                bytes_sent,
            )
        except Exception as exc:
            self.root.after(0, self.fail, str(exc))

    def finish(self, detections, raw_count: int, total_elapsed: float, tx_seconds: float, rx_wait_seconds: float, tile_total: int, bytes_sent: int):
        self.run_button.configure(state="normal")
        self.choose_button.configure(state="normal")
        self.save_button.configure(state="normal")
        self.progress_var.set(100.0)
        self._set_badge("COMPLETE", ACCENT_PRIMARY, "#064E3B")

        self.raw_detections = detections
        self._apply_filter(raw_count=raw_count)

        self.kpi_tiles_var.set(f"{tile_total} / {tile_total}")
        self.kpi_tiles_sub.set("100% tiles verified (CRC-16 OK)")
        self.kpi_latency_var.set(f"{total_elapsed:.2f} s")
        self.kpi_latency_sub.set(f"TX: {tx_seconds:.2f}s • FPGA+RX: {rx_wait_seconds:.2f}s")

        mb_per_sec = (bytes_sent / (1024 * 1024)) / max(tx_seconds, 1e-6)
        tiles_per_sec = tile_total / max(total_elapsed, 1e-6)
        self.kpi_throughput_var.set(f"{mb_per_sec:.2f} MB/s")
        self.kpi_throughput_sub.set(f"{tiles_per_sec:.1f} tiles/s effective throughput")
        self.status_var.set("Inference complete — All bounding boxes and scores were computed on the Basys 3 FPGA.")

    def fail(self, error: str):
        self.run_button.configure(state="normal")
        self.choose_button.configure(state="normal")
        self._set_badge("ERROR", ACCENT_ERR, "#450A0A")
        self.status_var.set(f"Communication error: {error}")
        messagebox.showerror("FPGA Communication Error", error)

    def _on_filter_change(self, _value=None):
        thresh = float(self.conf_threshold.get())
        self.conf_label_var.set(f"{thresh:.2f}")
        self._apply_filter()

    def _apply_filter(self, raw_count: int | None = None):
        thresh = float(self.conf_threshold.get())
        self.filtered_detections = [d for d in self.raw_detections if (d[1] / 255.0) >= thresh]
        self.selected_det_idx = None

        total_post_nms = len(self.raw_detections)
        shown = len(self.filtered_detections)
        self.kpi_vehicles_var.set(str(shown))
        if raw_count is not None:
            self.kpi_vehicles_sub.set(f"{total_post_nms} post-NMS ({raw_count} raw candidates)")
        else:
            self.kpi_vehicles_sub.set(f"{shown} of {total_post_nms} post-NMS boxes shown")

        self._refresh_detection_table()
        self.draw_preview()

    def _refresh_detection_table(self):
        for item in self.det_tree.get_children():
            self.det_tree.delete(item)
        for idx, (cls, score, x1, y1, x2, y2) in enumerate(self.filtered_detections, 1):
            cname = CLASS_NAMES[cls] if cls < len(CLASS_NAMES) else f"cls_{cls}"
            self.det_tree.insert("", "end", iid=str(idx - 1), values=(idx, cname, f"{score / 255.0:.2f}", f"{x1},{y1},{x2},{y2}"))

    def _on_tree_select(self, _event=None):
        sel = self.det_tree.selection()
        if not sel:
            self.selected_det_idx = None
        else:
            try:
                self.selected_det_idx = int(sel[0])
            except ValueError:
                self.selected_det_idx = None
        self.draw_preview()

    def draw_preview(self):
        cw = max(100, self.canvas.winfo_width())
        ch = max(100, self.canvas.winfo_height())

        if self.original is None:
            self.canvas.delete("all")
            self.canvas.create_rectangle(24, 24, cw - 24, ch - 24, outline=BORDER, dash=(6, 4), width=1)
            self.canvas.create_text(
                cw // 2,
                ch // 2 - 14,
                text="NO ROAD FRAME LOADED",
                fill=TEXT_PRIMARY,
                font=("Segoe UI", 13, "bold"),
            )
            self.canvas.create_text(
                cw // 2,
                ch // 2 + 14,
                text="Click 'Choose Road Image' to load a 720p / 1080p frame for Basys 3 FPGA inference",
                fill=TEXT_MUTED,
                font=("Segoe UI", 10),
            )
            return

        image = self.render_overlay(include_grid=self.show_grid.get())
        max_w = max(100, cw - 24)
        max_h = max(100, ch - 24)
        image.thumbnail((max_w, max_h), Image.Resampling.LANCZOS)
        self.preview = ImageTk.PhotoImage(image)
        self.canvas.delete("all")
        self.canvas.create_image(cw // 2, ch // 2, image=self.preview, anchor="center")

    def render_overlay(self, include_grid: bool = False) -> Image.Image:
        assert self.original is not None
        image = self.original.copy()
        draw = ImageDraw.Draw(image)

        # Optional 160x160 sliding window grid overlay
        if include_grid:
            xs = tile_origins(image.width)
            ys = tile_origins(image.height)
            for y in ys:
                for x in xs:
                    draw.rectangle((x, y, x + TILE_SIZE - 1, y + TILE_SIZE - 1), outline="#2563EB", width=1)

        line_w = max(2, image.width // 420)
        bracket_len = max(10, image.width // 75)
        font = _load_font(max(13, image.width // 75))
        draw_tags = self.show_labels.get()

        for idx, (cls, score, x1, y1, x2, y2) in enumerate(self.filtered_detections):
            is_selected = idx == self.selected_det_idx
            color = ACCENT_HIGHLIGHT if is_selected else CLASS_COLORS[cls % len(CLASS_COLORS)]
            box_w = line_w + 2 if is_selected else line_w

            # Main bounding box
            draw.rectangle((x1, y1, x2, y2), outline=color, width=box_w)

            # Crisp corner brackets
            bx = min(bracket_len, max(4, (x2 - x1) // 3))
            by = min(bracket_len, max(4, (y2 - y1) // 3))
            cw = box_w + 2
            # Top-left
            draw.line([(x1, y1), (x1 + bx, y1)], fill=color, width=cw)
            draw.line([(x1, y1), (x1, y1 + by)], fill=color, width=cw)
            # Top-right
            draw.line([(x2 - bx, y1), (x2, y1)], fill=color, width=cw)
            draw.line([(x2, y1), (x2, y1 + by)], fill=color, width=cw)
            # Bottom-left
            draw.line([(x1, y2 - by), (x1, y2)], fill=color, width=cw)
            draw.line([(x1, y2), (x1 + bx, y2)], fill=color, width=cw)
            # Bottom-right
            draw.line([(x2 - bx, y2), (x2, y2)], fill=color, width=cw)
            draw.line([(x2, y2 - by), (x2, y2)], fill=color, width=cw)

            if draw_tags:
                cname = CLASS_NAMES[cls] if cls < len(CLASS_NAMES) else f"cls_{cls}"
                label = f"#{idx + 1} {cname} {score / 255.0:.2f}"
                sample_bbox = draw.textbbox((0, 0), label, font=font)
                tw = sample_bbox[2] - sample_bbox[0]
                th = sample_bbox[3] - sample_bbox[1]
                pad_x, pad_y = 6, 3
                tag_y1 = max(0, y1 - th - pad_y * 2 - 2)
                tag_y2 = tag_y1 + th + pad_y * 2
                tag_x1 = max(0, min(x1, image.width - tw - pad_x * 2))
                tag_x2 = tag_x1 + tw + pad_x * 2

                draw.rectangle((tag_x1, tag_y1, tag_x2, tag_y2), fill=color)
                draw.text((tag_x1 + pad_x, tag_y1 + pad_y - 1), label, fill=ACCENT_PRIMARY_DARK, font=font)

        return image

    def save_overlay(self):
        if self.original is None or self.image_path is None:
            return
        name = filedialog.asksaveasfilename(
            defaultextension=".png",
            initialfile=f"{self.image_path.stem}_fpga_detections.png",
            filetypes=[("PNG image", "*.png"), ("JPEG image", "*.jpg")],
        )
        if name:
            self.render_overlay(include_grid=self.show_grid.get()).save(name)
            self.status_var.set(f"Saved annotated output to {name}")


def main():
    root = tk.Tk()
    VehicleTileDashboard(root)
    root.mainloop()


if __name__ == "__main__":
    main()
