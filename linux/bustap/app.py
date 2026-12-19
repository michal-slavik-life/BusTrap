"""BusTap for Linux: CAN monitor (receive) and transmitter (cyclic in the kernel via CAN_BCM, one-shot) for
vcan0..3 (Vector VN1640A CH1..CH4 via vn1640d) and vcan4 (PEAK PCAN-USB via pcand). Qt (PySide6) user interface."""
from __future__ import annotations

import json
import os
import sys
import time
import uuid

from PySide6.QtCore import QAbstractTableModel, QModelIndex, QSettings, Qt, QTimer
from PySide6.QtGui import QAction, QBrush, QColor, QFont, QFontDatabase, QIcon, QKeySequence
from PySide6.QtWidgets import (QAbstractItemView, QApplication, QCheckBox, QComboBox, QDialog, QDialogButtonBox,
                               QFileDialog, QGridLayout, QHBoxLayout, QHeaderView, QLabel, QLineEdit, QListWidget,
                               QMainWindow, QMessageBox, QPushButton, QSpinBox, QSplitter, QTableView, QTableWidget,
                               QToolButton, QVBoxLayout, QWidget)

from . import bridge, canio, dbc, trace
from .version import VERSION

CAPACITY = 500_000
TX_COLOR = QColor("#1f6fd1")
OFF_COLOR = QColor("#d12f1f")       # Tx on a channel no daemon bridges: never reached a bus
ERR_COLOR = QColor("#c27c0e")
CONFIG_DIR = os.path.join(os.environ.get("XDG_CONFIG_HOME", os.path.expanduser("~/.config")), "bustap")
TX_ROWS_FILE = os.path.join(CONFIG_DIR, "tx-rows.json")


def parse_hex_bytes(s: str):
    """'11 22 3' / '0x11,0x22' / '1122' -> bytes, or raises ValueError."""
    s = s.replace("0x", " ").replace("0X", " ").replace(",", " ")
    out = b""
    for tok in s.split():
        if len(tok) % 2:
            tok = "0" + tok
        out += bytes.fromhex(tok)
    if len(out) > 8:
        raise ValueError(f"More than 8 data bytes ({len(out)})")
    return out


def format_hex(s: str) -> str:
    digits = "".join(c for c in s.upper().replace("0X", "") if c in "0123456789ABCDEF")[:16]
    return " ".join(digits[i:i + 2] for i in range(0, len(digits), 2))


def parse_row(row):
    """(id, ext, data) of a transmit row, or raises ValueError with a readable text."""
    s = row["canID"].strip().upper()
    if s.startswith("0X"):
        s = s[2:]
    try:
        cid = int(s, 16)
    except ValueError:
        raise ValueError(f"Invalid CAN ID “{row['canID']}”") from None
    if cid > (0x1FFFFFFF if row["ext"] else 0x7FF):
        raise ValueError(f"CAN ID 0x{cid:X} exceeds {29 if row['ext'] else 11} bits")
    try:
        data = parse_hex_bytes(row["data"])
    except ValueError as e:
        raise ValueError(str(e) if "bytes" in str(e) else f"Invalid data “{row['data']}”") from None
    return cid, row["ext"], data


class Job:
    __slots__ = ("channel", "id", "ext", "datas")

    def __init__(self, channel, cid, ext, datas):
        self.channel, self.id, self.ext, self.datas = channel, cid, ext, set(datas)

    def matches(self, f):
        return f.channel == self.channel and f.id == self.id and f.ext == self.ext and f.data in self.datas


# --- receive table ---------------------------------------------------------------------------------

COLUMNS = ["Ch", "Dir", "Time", "Δt", "Count", "ID", "Type", "DLC", "Data", "Message", "Signals"]


class RxModel(QAbstractTableModel):
    def __init__(self, win):
        super().__init__()
        self.win = win
        self.rows = []                 # frames shown (references into win.frames)
        self.mono = QFontDatabase.systemFont(QFontDatabase.FixedFont)

    def rowCount(self, parent=QModelIndex()):
        return 0 if parent.isValid() else len(self.rows)

    def columnCount(self, parent=QModelIndex()):
        return len(COLUMNS)

    def headerData(self, section, orientation, role=Qt.DisplayRole):
        if role == Qt.DisplayRole and orientation == Qt.Horizontal:
            return COLUMNS[section]
        return None

    def data(self, index, role=Qt.DisplayRole):
        f = self.rows[index.row()]
        c = index.column()
        w = self.win
        if role == Qt.DisplayRole:
            if c == 0:
                return bridge.channel_name(f.channel)
            if c == 1:
                return "Tx" if f.tx else "Rx"
            if c == 2:
                return f"{f.time - (w.t0 or f.time):.6f}"
            if c == 3:
                return f"{f.dt * 1000:.3f} ms" if f.dt else ""
            if c == 4:
                return str(f.count)
            if c == 5:
                if f.error:
                    return ""
                return f"{f.id:08X}" if f.ext else f"{f.id:03X}"
            if c == 6:
                return "ERR" if f.error else ("RTR" if f.rtr else ("EXT" if f.ext else "STD"))
            if c == 7:
                return str(len(f.data))
            if c == 8:
                return " ".join(f"{b:02X}" for b in f.data) if w.hex else " ".join(str(b) for b in f.data)
            if c == 9:
                return w.message_name(f)
            if c == 10:
                return w.signals_text(f)
        elif role == Qt.ForegroundRole:
            if f.error:
                return QBrush(ERR_COLOR)
            if f.tx:
                return QBrush(OFF_COLOR if f.not_on_bus else TX_COLOR)
        elif role == Qt.FontRole and c in (2, 3, 5, 8):
            return self.mono
        elif role == Qt.ToolTipRole:
            if c in (9, 10):
                return w.signals_tooltip(f)
            if f.not_on_bus:
                return "Sent to a channel no bridge daemon is running on: it did not reach a bus"
        elif role == Qt.TextAlignmentRole and c in (2, 3, 4, 7):
            return int(Qt.AlignRight | Qt.AlignVCenter)
        return None


# --- transmit table --------------------------------------------------------------------------------

TX_COLUMNS = ["∞", "Channel", "Interval ms", "ID", "EXT", "Data", "Name", ""]


class TxTable(QTableWidget):
    def __init__(self, win):
        super().__init__(0, len(TX_COLUMNS))
        self.win = win
        self.setHorizontalHeaderLabels(TX_COLUMNS)
        self.verticalHeader().setVisible(False)
        self.setSelectionBehavior(QAbstractItemView.SelectRows)
        h = self.horizontalHeader()
        for i, w in enumerate([34, 80, 90, 110, 44, 210, 0, 90]):
            if w:
                self.setColumnWidth(i, w)
        h.setSectionResizeMode(6, QHeaderView.Stretch)

    def rebuild(self):
        self.setRowCount(0)
        for row in self.win.tx_rows:
            self.add_widgets(row)

    def add_widgets(self, row):
        r = self.rowCount()
        self.insertRow(r)
        uid = row["uid"]
        win = self.win

        cyc = QCheckBox()
        cyc.setChecked(uid in win.active_jobs)
        cyc.setToolTip("Cyclic: sent by the kernel (CAN_BCM) every interval")
        cyc.toggled.connect(lambda on, u=uid: win.set_cyclic(u, on))
        self._center(r, 0, cyc)

        ch = QComboBox()
        for i in range(bridge.CHANNEL_COUNT):
            ch.addItem(bridge.channel_name(i), i)
        ch.setCurrentIndex(max(0, min(row["channel"], bridge.CHANNEL_COUNT - 1)))
        ch.currentIndexChanged.connect(lambda i, u=uid: win.edit_row(u, channel=i))
        self.setCellWidget(r, 1, ch)

        iv = QSpinBox()
        iv.setRange(1, 3_600_000)
        iv.setValue(int(row["intervalMs"]))
        iv.setSuffix(" ms")
        iv.editingFinished.connect(lambda u=uid, w=iv: win.edit_row(u, intervalMs=w.value()))
        self.setCellWidget(r, 2, iv)

        cid = QLineEdit(row["canID"])
        cid.setFont(QFontDatabase.systemFont(QFontDatabase.FixedFont))
        cid.editingFinished.connect(lambda u=uid, w=cid: win.edit_row(u, canID=w.text().strip().upper()))
        self.setCellWidget(r, 3, cid)

        ext = QCheckBox()
        ext.setChecked(bool(row["ext"]))
        ext.toggled.connect(lambda on, u=uid: win.edit_row(u, ext=on))
        self._center(r, 4, ext)

        data = QLineEdit(row["data"])
        data.setFont(QFontDatabase.systemFont(QFontDatabase.FixedFont))
        data.editingFinished.connect(lambda u=uid, w=data: (w.setText(format_hex(w.text())), win.edit_row(u, data=w.text())))
        self.setCellWidget(r, 5, data)

        name = QLineEdit(row["name"])
        name.editingFinished.connect(lambda u=uid, w=name: win.edit_row(u, name=w.text()))
        self.setCellWidget(r, 6, name)

        send = QPushButton("Send now")
        send.clicked.connect(lambda _=False, u=uid: win.send_once(u))
        self.setCellWidget(r, 7, send)

    def _center(self, r, c, w):
        box = QWidget()
        lay = QHBoxLayout(box)
        lay.setContentsMargins(0, 0, 0, 0)
        lay.setAlignment(Qt.AlignCenter)
        lay.addWidget(w)
        self.setCellWidget(r, c, box)

    def checkbox(self, r, c):
        box = self.cellWidget(r, c)
        return box.findChild(QCheckBox) if box else None

    def set_cyclic_mark(self, uid, on):
        for r, row in enumerate(self.win.tx_rows):
            if row["uid"] == uid:
                cb = self.checkbox(r, 0)
                if cb and cb.isChecked() != on:
                    cb.blockSignals(True)
                    cb.setChecked(on)
                    cb.blockSignals(False)

    def selected_uids(self):
        rows = sorted({i.row() for i in self.selectionModel().selectedRows()})
        return [self.win.tx_rows[r]["uid"] for r in rows if r < len(self.win.tx_rows)]


# --- dialogs -------------------------------------------------------------------------------------

class BitrateDialog(QDialog):
    def __init__(self, win):
        super().__init__(win)
        self.win = win
        self.setWindowTitle(f"Bitrate – BusTap {VERSION}")
        st = bridge.read_state()
        cfg = st.configured()
        lay = QVBoxLayout(self)
        g = QGridLayout()
        for c, t in enumerate(["Channel", "Running", "Bitrate", "Listen-only"]):
            lab = QLabel(f"<b>{t}</b>")
            g.addWidget(lab, 0, c)
        self.rate, self.listen = {}, {}
        for ch in range(bridge.CHANNEL_COUNT):
            r = ch + 1
            daemon = "pcand" if ch == bridge.PEAK_CHANNEL else bridge.READ_ONLY[ch][1] if ch in bridge.READ_ONLY else "vn1640d"
            g.addWidget(QLabel(f"{bridge.channel_name(ch)}  (vcan{ch}, {daemon})"), r, 0)
            run = st.running.get(ch)
            g.addWidget(QLabel(bridge.label(run.bitrate) + (" LO" if run.listen_only else "") if run else "off"), r, 1)
            combo = QComboBox()
            for b in bridge.BITRATES:
                combo.addItem(bridge.label(b), b)
            want = cfg[ch].bitrate
            if want not in bridge.BITRATES:
                combo.addItem(bridge.label(want), want)
            combo.setCurrentIndex(combo.findData(want))
            g.addWidget(combo, r, 2)
            lo = QCheckBox()
            lo.setChecked(cfg[ch].listen_only)
            g.addWidget(lo, r, 3)
            self.rate[ch], self.listen[ch] = combo, lo
            if ch in bridge.READ_ONLY:           # restarting vn7610d / vn5620d / vn7600d needs a USB replug of the device: not from here
                for wdg in (combo, lo):
                    wdg.setEnabled(False)
                    wdg.setToolTip(f"Set in {bridge.READ_ONLY[ch][2]}; a restart of {daemon} needs the {bridge.READ_ONLY[ch][0]} replugged")
        lay.addLayout(g)
        lay.addWidget(QLabel("vn1640d: " + ("running" if st.vn_active else "not running") +
                             f"   args: {st.vn_args or '–'}\npcand: " + ("running" if st.peak_active else "not running") +
                             f"   args: {st.peak_args or '–'}" + "".join(
                                 f"\n{r[1]}: " + ("running" if st.ro_active.get(c) else "not running") +
                                 f"   args: {st.ro_args.get(c) or '–'}  (not changed here)" for c, r in {r[1]: (c, r) for c, r in bridge.READ_ONLY.items()}.values())))
        dev = QListWidget()
        dev.addItems(st.devices or ["No Vector or PEAK USB device attached to this machine"])
        dev.setMaximumHeight(90)
        lay.addWidget(QLabel("USB devices:"))
        lay.addWidget(dev)
        note = QLabel("Applying restarts the daemon: all its channels drop for a few seconds. Cyclic jobs keep running.")
        note.setWordWrap(True)
        lay.addWidget(note)
        bb = QDialogButtonBox()
        self.apply_btn = bb.addButton("Apply && Restart", QDialogButtonBox.AcceptRole)
        bb.addButton(QDialogButtonBox.Close)
        bb.accepted.connect(self.apply)
        bb.rejected.connect(self.reject)
        lay.addWidget(bb)
        self.state = st

    def apply(self):
        cfg = {ch: bridge.Setting(self.rate[ch].currentData(), self.listen[ch].isChecked()) for ch in range(bridge.CHANNEL_COUNT)}
        vn = bridge.build_vn_args({ch: cfg[ch] for ch in range(bridge.VECTOR_CHANNELS)})
        pk = bridge.build_peak_args(cfg[bridge.PEAK_CHANNEL])
        vn = None if bridge.parse_vn_args(vn) == bridge.parse_vn_args(self.state.vn_args) else vn
        pk = None if bridge.parse_peak_args(pk) == bridge.parse_peak_args(self.state.peak_args) else pk
        if vn is None and pk is None:
            self.accept()
            return
        what = " and ".join(x for x, a in (("vn1640d (CH1–CH4)", vn), ("pcand (PEAK)", pk)) if a is not None)
        if QMessageBox.question(self, "Restart", f"Restart {what}? Its channels drop for a few seconds.") != QMessageBox.Yes:
            return
        QApplication.setOverrideCursor(Qt.WaitCursor)
        try:
            err = bridge.apply(vn, pk)
        finally:
            QApplication.restoreOverrideCursor()
        if err:
            QMessageBox.warning(self, "Bitrate", err)
            return
        self.win.status(f"Applied: {what} restarted")
        QTimer.singleShot(4000, self.win.refresh_bridge)
        self.accept()


class DBCDialog(QDialog):
    def __init__(self, win):
        super().__init__(win)
        self.win = win
        self.setWindowTitle(f"DBC files – BusTap {VERSION}")
        self.resize(520, 300)
        lay = QVBoxLayout(self)
        self.list = QListWidget()
        lay.addWidget(self.list)
        row = QHBoxLayout()
        add = QPushButton("Add…")
        rem = QPushButton("Remove")
        add.clicked.connect(self.add)
        rem.clicked.connect(self.remove)
        row.addWidget(add)
        row.addWidget(rem)
        row.addStretch()
        close = QPushButton("Close")
        close.clicked.connect(self.accept)
        row.addWidget(close)
        lay.addLayout(row)
        self.fill()

    def fill(self):
        self.list.clear()
        for f in self.win.dbcs:
            self.list.addItem(f"{f.file_name} – {len(f.messages)} messages   ({f.path})")

    def add(self):
        paths, _ = QFileDialog.getOpenFileNames(self, "Add DBC files", "", "CAN database (*.dbc);;All files (*)")
        for p in paths:
            self.win.add_dbc(p)
        self.fill()

    def remove(self):
        r = self.list.currentRow()
        if 0 <= r < len(self.win.dbcs):
            del self.win.dbcs[r]
            self.win.save_dbc_list()
            self.win.dbc_changed()
        self.fill()


# --- main window -----------------------------------------------------------------------------------

class MainWindow(QMainWindow):
    def __init__(self, args):
        super().__init__()
        self.settings = QSettings("slavik", "BusTap")
        self.setWindowTitle(f"BusTap {VERSION}")
        self.resize(1280, 820)

        # data
        self.frames = []
        self.t0 = None
        self.seq = 0
        self.last_time = {}
        self.id_count = {}
        self.by_id_slot = {}
        self.receiver = None
        self.transmitter = None
        self.connected_channels = []
        self.active_jobs = {}              # row uid -> Job
        self.pending_once = []             # (Job, deadline)
        self.retired = []                  # (Job, stopped at)
        self.once_names = {}
        self.rate_count = 0
        self.rate_stamp = time.time()
        self.bridge = bridge.State()
        self.dbcs = []
        self.dbc_cache = {}
        self.hex = self.settings.value("hex", True, type=bool)
        self.tx_rows = self.load_rows()

        self.build_ui()
        for p in self.settings.value("dbcFiles", [], type=list) or []:
            self.add_dbc(p, quiet=True)
        self.refresh_bridge()

        self.timer = QTimer(self)
        self.timer.timeout.connect(self.drain)
        self.timer.start(100)
        self.bridge_timer = QTimer(self)
        self.bridge_timer.timeout.connect(self.refresh_bridge)
        self.bridge_timer.start(3000)
        if "--connect" in args:
            QTimer.singleShot(0, self.toggle_connection)

    # ---- UI
    def build_ui(self):
        central = QWidget()
        root = QVBoxLayout(central)
        root.setContentsMargins(6, 6, 6, 6)

        top = QHBoxLayout()
        self.ch_boxes = {}
        saved = [int(x) for x in (self.settings.value("channels", [0], type=list) or [0])]
        for ch in range(bridge.CHANNEL_COUNT):
            cb = QCheckBox(bridge.channel_name(ch))
            cb.setChecked(ch in saved)
            cb.toggled.connect(self.save_channels)
            self.ch_boxes[ch] = cb
            top.addWidget(cb)
        top.addStretch()
        root.addLayout(top)
        top = QHBoxLayout()               # second row: connection, settings, status (10 channels need the width)
        self.connect_btn = QPushButton("Connect")
        self.connect_btn.clicked.connect(self.toggle_connection)
        top.addWidget(self.connect_btn)
        br = QPushButton("Bitrate…")
        br.clicked.connect(lambda: BitrateDialog(self).exec())
        top.addWidget(br)
        self.dbc_btn = QPushButton("DBC…")
        self.dbc_btn.setToolTip("Load DBC files: message names and decoded signals in the receive table")
        self.dbc_btn.clicked.connect(lambda: DBCDialog(self).exec())
        top.addWidget(self.dbc_btn)
        top.addSpacing(12)
        self.status_label = QLabel("Disconnected")
        top.addWidget(self.status_label, 1)
        self.rate_label = QLabel("")
        top.addWidget(self.rate_label)
        root.addLayout(top)

        bar = QHBoxLayout()
        self.dir_combo = QComboBox()
        self.dir_combo.addItems(["Rx + Tx", "Rx", "Tx"])
        self.dir_combo.currentIndexChanged.connect(self.refilter)
        bar.addWidget(self.dir_combo)
        self.search = QLineEdit()
        self.search.setPlaceholderText("Search ID, data, message, name…")
        self.search.setClearButtonEnabled(True)
        self.search.textChanged.connect(self.refilter)
        bar.addWidget(self.search, 1)
        self.hex_box = QCheckBox("HEX")
        self.hex_box.setChecked(self.hex)
        self.hex_box.toggled.connect(self.set_hex)
        bar.addWidget(self.hex_box)
        self.byid_box = QCheckBox("By ID")
        self.byid_box.setToolTip("One row per channel + ID + direction, updated in place")
        self.byid_box.toggled.connect(self.refilter)
        bar.addWidget(self.byid_box)
        self.auto_box = QCheckBox("Autoscroll")
        self.auto_box.setChecked(True)
        bar.addWidget(self.auto_box)
        clear = QPushButton("Clear")
        clear.clicked.connect(self.clear)
        bar.addWidget(clear)
        save = QPushButton("Save…")
        save.clicked.connect(self.save_trace)
        bar.addWidget(save)
        root.addLayout(bar)

        split = QSplitter(Qt.Vertical)
        self.model = RxModel(self)
        self.table = QTableView()
        self.table.setModel(self.model)
        self.table.verticalHeader().setVisible(False)
        self.table.verticalHeader().setDefaultSectionSize(20)
        self.table.setSelectionBehavior(QAbstractItemView.SelectRows)
        self.table.setAlternatingRowColors(True)
        self.table.setWordWrap(False)
        for i, w in enumerate([50, 36, 110, 90, 60, 80, 44, 38, 190, 160]):
            self.table.setColumnWidth(i, w)
        self.table.horizontalHeader().setStretchLastSection(True)
        self.table.verticalScrollBar().valueChanged.connect(self.scrolled)
        split.addWidget(self.table)

        txw = QWidget()
        txl = QVBoxLayout(txw)
        txl.setContentsMargins(0, 0, 0, 0)
        txbar = QHBoxLayout()
        txbar.addWidget(QLabel("<b>Transmit</b>"))
        for text, fn in (("Add", self.add_row), ("Duplicate", self.duplicate_rows), ("Remove", self.remove_rows),
                         ("Stop All", self.stop_all), ("Open…", lambda: self.open_tx_list(False)), ("Save…", self.save_tx_list)):
            b = QPushButton(text)
            b.clicked.connect(fn)
            txbar.addWidget(b)
        txbar.addStretch()
        txl.addLayout(txbar)
        self.tx_table = TxTable(self)
        self.tx_table.rebuild()
        txl.addWidget(self.tx_table)
        split.addWidget(txw)
        split.setSizes([560, 240])
        root.addWidget(split, 1)
        self.setCentralWidget(central)

        m = self.menuBar().addMenu("&File")
        self._act(m, "Open Trace…", self.open_trace, "Ctrl+Alt+O")
        self._act(m, "Save Trace as Vector ASC…", lambda: self.save_trace("asc"), "Ctrl+S")
        self._act(m, "Save Trace as candump Log…", lambda: self.save_trace("log"))
        m.addSeparator()
        self._act(m, "Open Transmit List…", lambda: self.open_tx_list(False), "Ctrl+O")
        self._act(m, "Append Transmit List…", lambda: self.open_tx_list(True))
        self._act(m, "Save Transmit List…", self.save_tx_list, "Ctrl+Shift+S")
        m.addSeparator()
        self._act(m, "Quit", self.close, "Ctrl+Q")
        m = self.menuBar().addMenu("&CAN")
        self.connect_act = self._act(m, "Connect", self.toggle_connection, "Ctrl+K")
        self._act(m, "Clear Receive Table", self.clear, "Ctrl+L")
        self._act(m, "Stop All Cyclic Transmissions", self.stop_all, "Ctrl+.")
        m.addSeparator()
        self._act(m, "DBC Files…", lambda: DBCDialog(self).exec(), "Ctrl+Shift+D")
        self._act(m, "Bitrate…", lambda: BitrateDialog(self).exec(), "Ctrl+B")
        m = self.menuBar().addMenu("&Help")
        self._act(m, "About BusTap", self.about)

    def _act(self, menu, text, fn, shortcut=None):
        a = QAction(text, self)
        if shortcut:
            a.setShortcut(QKeySequence(shortcut))
        a.triggered.connect(fn)
        menu.addAction(a)
        return a

    def about(self):
        QMessageBox.about(self, "About BusTap",
                          f"<h3>BusTap {VERSION}</h3><p>CAN monitor and transmitter for Linux.</p>"
                          "<p>Vector VN1640A CH1–CH4 via vn1640d (vcan0–3), PEAK PCAN-USB via pcand (vcan4), Vector VN7610 CAN via vn7610d (vcan5), Vector VN5620 CAN via vn5620d (vcan6), Vector VN7600 CAN1–3 via vn7600d (vcan7–9).</p>"
                          "<p>michal@slavik.life</p>")

    def status(self, text, error=False):
        self.status_label.setText(text)
        self.status_label.setStyleSheet("color: #d12f1f" if error else "")

    def save_channels(self):
        self.settings.setValue("channels", [ch for ch, cb in self.ch_boxes.items() if cb.isChecked()])

    def set_hex(self, on):
        self.hex = on
        self.settings.setValue("hex", on)
        self.model.layoutChanged.emit()

    # ---- bridge state
    def refresh_bridge(self):
        self.bridge = bridge.read_state()
        for ch, cb in self.ch_boxes.items():
            run = self.bridge.running.get(ch)
            name = bridge.channel_name(ch)
            if run:
                cb.setText(f"{name} {bridge.label(run.bitrate)}" + (" LO" if run.listen_only else ""))
                cb.setStyleSheet("")
                cb.setToolTip(f"vcan{ch}: bridged, {run.bitrate} bit/s" + (", listen-only" if run.listen_only else ""))
            else:
                cb.setText(f"{name} (off)")
                cb.setStyleSheet("color: gray")
                cb.setToolTip(f"vcan{ch}: no bridge daemon running for this channel; frames sent here do not reach a bus")

    # ---- connection
    def toggle_connection(self):
        if self.receiver:
            self.disconnect_bus()
        else:
            self.connect_bus()

    def connect_bus(self):
        chans = [ch for ch, cb in self.ch_boxes.items() if cb.isChecked()]
        if not chans:
            self.status("Select at least one channel", True)
            return
        missing = [f"vcan{ch}" for ch in chans if not canio.interface_exists(f"vcan{ch}")]
        if missing:
            self.status(f"{', '.join(missing)} missing (is socketcand / vn1640d installed?)", True)
            return
        try:
            self.receiver = canio.Receiver(chans)
            self.transmitter = canio.Transmitter(chans)
        except OSError as e:
            self.disconnect_bus()
            self.status(f"Connect failed: {e}", True)
            return
        self.connected_channels = chans
        for cb in self.ch_boxes.values():
            cb.setEnabled(False)
        self.connect_btn.setText("Disconnect")
        self.connect_act.setText("Disconnect")
        self.status("Connected: " + ", ".join(bridge.channel_name(c) for c in chans))

    def disconnect_bus(self):
        if self.transmitter:
            self.transmitter.close()          # closing the BCM sockets ends all cycles in the kernel
        if self.receiver:
            self.receiver.close()
        self.transmitter = self.receiver = None
        for uid in list(self.active_jobs):
            self.tx_table.set_cyclic_mark(uid, False)
        self.active_jobs.clear()
        self.pending_once.clear()
        self.connected_channels = []
        for cb in self.ch_boxes.values():
            cb.setEnabled(True)
        self.connect_btn.setText("Connect")
        self.connect_act.setText("Connect")
        self.status("Disconnected")

    def closeEvent(self, e):
        self.disconnect_bus()
        self.save_rows()
        super().closeEvent(e)

    # ---- receive
    def tx_match(self, f):
        """Name of the own transmit row that sent this frame ('' when unnamed), or None for Rx."""
        for uid, job in self.active_jobs.items():
            if job.matches(f):
                return self.row_name(uid)
        for i, (job, _deadline, name) in enumerate(self.pending_once):
            if job.matches(f):
                del self.pending_once[i]
                return name
        for job, stopped, name in self.retired:
            if job.matches(f) and f.time <= stopped + 0.5:
                return name
        return None

    def row_name(self, uid):
        r = self.row(uid)
        return r["name"] if r else ""

    def drain(self):
        now = time.time()
        if self.pending_once:
            self.pending_once = [p for p in self.pending_once if p[1] > now]
        if self.retired:
            self.retired = [r for r in self.retired if now - r[1] < 2]
        if now - self.rate_stamp >= 1:
            self.rate_label.setText(f"{self.rate_count / (now - self.rate_stamp):.0f} fps   {len(self.frames)} frames")
            self.rate_count, self.rate_stamp = 0, now
        if not self.receiver or not self.receiver.inbox:
            return
        inbox = self.receiver.inbox
        new = []
        while inbox:
            new.append(inbox.popleft())
        self.rate_count += len(new)
        for f in new:
            name = None if f.error else self.tx_match(f)
            f.tx = name is not None
            f.note = name or ""
            f.not_on_bus = f.tx and not self.bridge.bridged(f.channel)
        self.append_frames(new)

    def append_frames(self, new):
        if self.t0 is None and new:
            self.t0 = new[0].time
        for f in new:
            self.seq += 1
            f.seq = self.seq
            k = (f.ch_key, f.error)
            last = self.last_time.get(k)
            f.dt = f.time - last if last is not None else 0.0
            self.last_time[k] = f.time
            self.id_count[k] = self.id_count.get(k, 0) + 1
            f.count = self.id_count[k]
        self.frames.extend(new)
        if len(self.frames) > CAPACITY:
            del self.frames[:len(self.frames) - CAPACITY + CAPACITY // 10]
            self.refilter()
            return
        shown = [f for f in new if self.passes(f)]
        if not shown:
            return
        m = self.model
        if self.byid_box.isChecked():
            appended = []
            for f in shown:
                key = (f.ch_key, f.tx, f.error)
                r = self.by_id_slot.get(key)
                if r is None:
                    self.by_id_slot[key] = len(m.rows) + len(appended)
                    appended.append(f)
                elif r >= len(m.rows):
                    appended[r - len(m.rows)] = f
                else:
                    m.rows[r] = f
                    m.dataChanged.emit(m.index(r, 0), m.index(r, len(COLUMNS) - 1))
            if appended:
                m.beginInsertRows(QModelIndex(), len(m.rows), len(m.rows) + len(appended) - 1)
                m.rows.extend(appended)
                m.endInsertRows()
        else:
            m.beginInsertRows(QModelIndex(), len(m.rows), len(m.rows) + len(shown) - 1)
            m.rows.extend(shown)
            m.endInsertRows()
            if self.auto_box.isChecked():
                self.table.scrollToBottom()

    def scrolled(self, value):
        sb = self.table.verticalScrollBar()
        if value < sb.maximum() - 2 and self.auto_box.isChecked() and not self.byid_box.isChecked():
            if QApplication.mouseButtons() != Qt.NoButton:
                self.auto_box.setChecked(False)

    def passes(self, f):
        d = self.dir_combo.currentIndex()
        if d == 1 and f.tx or d == 2 and not f.tx:
            return False
        q = self.search.text().strip().lower()
        if not q:
            return True
        ids = f"{f.id:08x}" if f.ext else f"{f.id:03x}"
        if q in ids or q.lstrip("0x") and q.removeprefix("0x") in ids:
            return True
        if q.replace(" ", "") in f.data.hex():
            return True
        return q in self.message_name(f).lower()

    def refilter(self):
        m = self.model
        m.beginResetModel()
        self.by_id_slot = {}
        if self.byid_box.isChecked():
            rows = []
            for f in self.frames:
                if not self.passes(f):
                    continue
                key = (f.ch_key, f.tx, f.error)
                r = self.by_id_slot.get(key)
                if r is None:
                    self.by_id_slot[key] = len(rows)
                    rows.append(f)
                else:
                    rows[r] = f
            m.rows = rows
        else:
            m.rows = [f for f in self.frames if self.passes(f)]
        m.endResetModel()
        if self.auto_box.isChecked():
            self.table.scrollToBottom()

    def clear(self):
        self.frames = []
        self.t0 = None
        self.last_time.clear()
        self.id_count.clear()
        self.refilter()

    # ---- DBC
    def add_dbc(self, path, quiet=False):
        try:
            f = dbc.load(path)
        except OSError as e:
            if not quiet:
                QMessageBox.warning(self, "DBC", f"{path}: {e}")
            return
        self.dbcs = [d for d in self.dbcs if d.path != path] + [f]
        self.save_dbc_list()
        self.dbc_changed()
        self.status(f"DBC {f.file_name}: {len(f.messages)} messages")

    def save_dbc_list(self):
        self.settings.setValue("dbcFiles", [d.path for d in self.dbcs])

    def dbc_changed(self):
        self.dbc_cache.clear()
        self.dbc_btn.setText(f"DBC ({len(self.dbcs)})…" if self.dbcs else "DBC…")
        self.model.layoutChanged.emit()

    def dbc_message(self, f):
        if f.error or not self.dbcs:
            return None
        k = f.key
        if k not in self.dbc_cache:
            self.dbc_cache[k] = next((m for d in self.dbcs if (m := d.message(f.id, f.ext))), None)
        return self.dbc_cache[k]

    def message_name(self, f):
        if f.error:
            return "Error frame"
        m = self.dbc_message(f)
        n = f.note
        if m and n:
            return f"{m.name} ({n})"
        return m.name if m else n

    def signals_text(self, f):
        m = self.dbc_message(f)
        if not m:
            return ""
        return "  ".join(f"{s.name}={s.text(r)}" for s, r in m.decode(f.data))

    def signals_tooltip(self, f):
        m = self.dbc_message(f)
        if not m:
            return None
        lines = [f"<b>{m.name}</b> 0x{f.id:X}" + (f" – {m.comment}" if m.comment else "")]
        for s, r in m.decode(f.data):
            lines.append(f"{s.name} = {s.text(r)}" + (f"  <i>{s.comment}</i>" if s.comment else ""))
        return "<br>".join(lines)

    # ---- transmit rows
    @staticmethod
    def new_row(**kw):
        row = {"uid": str(uuid.uuid4()), "channel": 0, "intervalMs": 100, "canID": "100", "ext": False,
               "data": "00 00 00 00 00 00 00 00", "name": ""}
        row.update(kw)
        return row

    def load_rows(self):
        try:
            rows = trace.parse_tx_list(open(TX_ROWS_FILE).read())
        except (OSError, ValueError):
            rows = []
        return [self.new_row(**{k: v for k, v in r.items() if k != "cyclic"}) for r in rows]

    def save_rows(self):
        os.makedirs(CONFIG_DIR, exist_ok=True)
        with open(TX_ROWS_FILE, "w") as fh:
            fh.write(trace.tx_list_json([{k: v for k, v in r.items() if k != "uid"} for r in self.tx_rows]))

    def row(self, uid):
        return next((r for r in self.tx_rows if r["uid"] == uid), None)

    def add_row(self):
        sel = self.tx_table.selected_uids()
        base = self.row(sel[-1]) if sel else (self.tx_rows[-1] if self.tx_rows else None)
        row = self.new_row(channel=base["channel"] if base else (self.connected_channels or [0])[0])
        self.tx_rows.append(row)
        self.tx_table.add_widgets(row)
        self.save_rows()

    def duplicate_rows(self):
        for uid in self.tx_table.selected_uids():
            r = self.row(uid)
            row = self.new_row(**{k: v for k, v in r.items() if k != "uid"})
            self.tx_rows.append(row)
            self.tx_table.add_widgets(row)
        self.save_rows()

    def remove_rows(self):
        uids = self.tx_table.selected_uids()
        for uid in uids:
            self.stop_job(uid)
        self.tx_rows = [r for r in self.tx_rows if r["uid"] not in uids]
        self.tx_table.rebuild()
        self.save_rows()

    def edit_row(self, uid, **kw):
        row = self.row(uid)
        if row is None:
            return
        changed = any(row.get(k) != v for k, v in kw.items())
        row.update(kw)
        self.save_rows()
        if changed and uid in self.active_jobs and set(kw) - {"name"}:
            self.stop_job(uid)
            if not self.start_job(uid):
                self.tx_table.set_cyclic_mark(uid, False)

    def set_cyclic(self, uid, on):
        if on:
            if not self.start_job(uid):
                self.tx_table.set_cyclic_mark(uid, False)
        else:
            self.stop_job(uid)

    def check_row(self, row):
        """(id, ext, data) or None with a status message."""
        if not self.transmitter:
            self.status("Connect first", True)
            return None
        if row["channel"] not in self.connected_channels:
            self.status(f"{bridge.channel_name(row['channel'])} is not connected", True)
            return None
        try:
            return parse_row(row)
        except ValueError as e:
            self.status(str(e), True)
            return None

    def start_job(self, uid):
        row = self.row(uid)
        p = self.check_row(row)
        if not p:
            return False
        cid, ext, data = p
        ch = row["channel"]
        for other, job in self.active_jobs.items():
            if other != uid and job.channel == ch and job.id == cid and job.ext == ext:
                self.status(f"0x{cid:X} already runs cyclically on {bridge.channel_name(ch)}", True)
                return False
        try:
            self.transmitter.start_cyclic(ch, cid, ext, [data], row["intervalMs"])
        except OSError as e:
            self.status(f"Cyclic send failed: {e}", True)
            return False
        self.active_jobs[uid] = Job(ch, cid, ext, [data])
        note = "" if self.bridge.bridged(ch) else " – channel not bridged, frames do not reach a bus"
        self.status(f"Cyclic 0x{cid:X} every {row['intervalMs']} ms on {bridge.channel_name(ch)}{note}", bool(note))
        return True

    def stop_job(self, uid):
        job = self.active_jobs.pop(uid, None)
        if job and self.transmitter:
            self.transmitter.stop_cyclic(job.channel, job.id, job.ext)
            self.retired.append((job, time.time(), self.row_name(uid)))

    def stop_all(self):
        for uid in list(self.active_jobs):
            self.stop_job(uid)
            self.tx_table.set_cyclic_mark(uid, False)
        self.status("All cyclic transmissions stopped")

    def send_once(self, uid):
        row = self.row(uid)
        p = self.check_row(row)
        if not p:
            return
        cid, ext, data = p
        try:
            self.transmitter.send_once(row["channel"], cid, ext, data)
        except OSError as e:
            self.status(f"Send failed: {e}", True)
            return
        self.pending_once.append((Job(row["channel"], cid, ext, [data]), time.time() + 2, row["name"]))
        self.status(f"Sent 0x{cid:X} on {bridge.channel_name(row['channel'])}")

    # ---- files
    def save_trace(self, kind=None):
        if not self.frames:
            self.status("Nothing to save", True)
            return
        name = time.strftime("bustap-%Y%m%d-%H%M%S")
        filters = "Vector ASC (*.asc);;candump log (*.log)"
        path, flt = QFileDialog.getSaveFileName(self, "Save trace", name + (".log" if kind == "log" else ".asc"), filters,
                                                "candump log (*.log)" if kind == "log" else "Vector ASC (*.asc)")
        if not path:
            return
        frames = list(self.frames)
        log = path.endswith(".log") or (kind == "log") or flt.startswith("candump")
        text = trace.render_candump(frames) if log else trace.render_asc(frames)
        with open(path, "w") as fh:
            fh.write(text)
        self.status(f"Saved {len(frames)} frames to {path}")

    def open_trace(self):
        if self.receiver:
            self.status("Disconnect before opening a trace", True)
            return
        path, _ = QFileDialog.getOpenFileName(self, "Open trace", "", "Traces (*.asc *.log *.txt);;All files (*)")
        if not path:
            return
        try:
            frames, fmt, notes = trace.load_trace(path)
        except (OSError, ValueError) as e:
            QMessageBox.warning(self, "Open trace", str(e))
            return
        self.clear()
        self.append_frames(frames)
        self.refilter()
        self.status(f"{os.path.basename(path)}: {len(frames)} frames ({fmt})" + ("; " + "; ".join(notes) if notes else ""))

    def open_tx_list(self, append):
        path, _ = QFileDialog.getOpenFileName(self, "Open transmit list", "", "Transmit list (*.json);;All files (*)")
        if not path:
            return
        try:
            rows = trace.parse_tx_list(open(path).read())
        except (OSError, ValueError) as e:
            QMessageBox.warning(self, "Transmit list", str(e))
            return
        if not append:
            for uid in list(self.active_jobs):
                self.stop_job(uid)
            self.tx_rows = []
        self.tx_rows += [self.new_row(**{k: v for k, v in r.items() if k != "cyclic"}) for r in rows]
        self.tx_table.rebuild()
        self.save_rows()
        self.status(f"{len(rows)} transmit rows loaded (cycles are started by hand)")

    def save_tx_list(self):
        path, _ = QFileDialog.getSaveFileName(self, "Save transmit list", "bustap-tx.json", "Transmit list (*.json)")
        if not path:
            return
        with open(path, "w") as fh:
            fh.write(trace.tx_list_json([{k: v for k, v in r.items() if k != "uid"} for r in self.tx_rows]))
        self.status(f"Saved {len(self.tx_rows)} rows to {path}")


def main(argv=None):
    argv = list(sys.argv if argv is None else argv)
    if "--version" in argv:
        print(f"BusTap {VERSION}")
        return 0
    app = QApplication(argv)
    app.setApplicationName("BusTap")
    app.setApplicationVersion(VERSION)
    app.setDesktopFileName("bustap")
    icon = os.path.join(os.path.dirname(__file__), "bustap.png")
    if os.path.exists(icon):
        app.setWindowIcon(QIcon(icon))
    w = MainWindow(argv)
    w.show()
    return app.exec()
