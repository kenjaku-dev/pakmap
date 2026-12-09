#!/usr/bin/env python3
"""GUI wrapper around export.sh: shows a progress bar while exporting the deck to MP4."""
import os
import sys
import re
import time
import subprocess
from PyQt6.QtWidgets import (
    QApplication, QWidget, QVBoxLayout, QHBoxLayout, QLabel, QLineEdit,
    QPushButton, QProgressBar, QFileDialog, QComboBox, QSpinBox, QFormLayout,
    QMessageBox,
)
from PyQt6.QtCore import QThread, pyqtSignal, Qt, QTimer

HERE = os.path.dirname(os.path.abspath(__file__))
EXPORT_SH = os.path.join(HERE, "export.sh")


class ExportWorker(QThread):
    progress = pyqtSignal(int)       # 0..100
    status = pyqtSignal(str)
    duration_ready = pyqtSignal(float)
    finished_ok = pyqtSignal(str)     # output path
    failed = pyqtSignal(str)

    def __init__(self, args):
        super().__init__()
        self.args = args
        self._stop = False

    def run(self):
        try:
            cmd = [EXPORT_SH] + self.args
            self.status.emit("Starting export...")
            proc = subprocess.Popen(
                cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                text=True, bufsize=1, cwd=HERE,
            )
            duration = 0.0
            start = time.time()

            # read output
            assert proc.stdout is not None
            for line in proc.stdout:
                line = line.rstrip()
                if not line:
                    continue
                m = re.search(r"duration=([\d.]+)s", line)
                if m:
                    duration = float(m.group(1))
                    start = time.time()
                    self.duration_ready.emit(duration)
                    self.status.emit(f"Recording... (duration {duration:.1f}s)")
                if line.startswith("Done:"):
                    self.status.emit(line)
                if "Encoding" in line:
                    self.progress.emit(96)
                    self.status.emit("Encoding MP4...")

            proc.wait()
            if proc.returncode != 0:
                self.failed.emit(f"Export failed (exit {proc.returncode})")
                return
            self.progress.emit(100)
            self.status.emit("Done")
            # find output path from args
            out = "pakmap-deck.mp4"
            for i, a in enumerate(self.args):
                if a == "--output" and i + 1 < len(self.args):
                    out = self.args[i + 1]
            self.finished_ok.emit(os.path.abspath(os.path.join(HERE, out)))
        except Exception as e:
            self.failed.emit(str(e))


class ExportWindow(QWidget):
    def __init__(self):
        super().__init__()
        self.setWindowTitle("pakmap deck → MP4")
        self.resize(520, 360)
        self.worker = None
        self.timer = QTimer(self)
        self.timer.timeout.connect(self._tick)
        self._duration = 0.0
        self._start = 0.0

        form = QFormLayout()
        self.in_edit = QLineEdit(os.path.join(HERE, "pakmap-deck.html"))
        b_in = QPushButton("Browse")
        b_in.clicked.connect(lambda: self._browse(self.in_edit, "HTML files (*.html)"))
        row_in = QHBoxLayout(); row_in.addWidget(self.in_edit); row_in.addWidget(b_in)
        form.addRow("Input HTML:", row_in)

        self.out_edit = QLineEdit(os.path.join(HERE, "pakmap-deck.mp4"))
        b_out = QPushButton("Browse")
        b_out.clicked.connect(lambda: self._browse_save(self.out_edit, "MP4 files (*.mp4)"))
        row_out = QHBoxLayout(); row_out.addWidget(self.out_edit); row_out.addWidget(b_out)
        form.addRow("Output MP4:", row_out)

        self.dur_spin = QSpinBox(); self.dur_spin.setRange(0, 3600); self.dur_spin.setValue(0)
        self.dur_spin.setToolTip("0 = auto (sum of scene durations)")
        form.addRow("Duration (s):", self.dur_spin)

        self.fps_spin = QSpinBox(); self.fps_spin.setRange(1, 120); self.fps_spin.setValue(30)
        form.addRow("FPS:", self.fps_spin)

        self.w_spin = QSpinBox(); self.w_spin.setRange(160, 4096); self.w_spin.setValue(1920)
        self.h_spin = QSpinBox(); self.h_spin.setRange(120, 4096); self.h_spin.setValue(1080)
        row_sz = QHBoxLayout(); row_sz.addWidget(self.w_spin); row_sz.addWidget(QLabel("x")); row_sz.addWidget(self.h_spin)
        form.addRow("Size:", row_sz)

        self.crf_spin = QSpinBox(); self.crf_spin.setRange(0, 51); self.crf_spin.setValue(18)
        form.addRow("CRF:", self.crf_spin)

        self.preset_combo = QComboBox()
        self.preset_combo.addItems(["ultrafast", "superfast", "veryfast", "faster", "fast", "medium", "slow", "slower", "veryslow"])
        self.preset_combo.setCurrentText("medium")
        form.addRow("Preset:", self.preset_combo)

        self.progress = QProgressBar()
        self.progress.setRange(0, 100)
        self.status = QLabel("Ready.")

        self.btn = QPushButton("Export")
        self.btn.clicked.connect(self.start_export)

        layout = QVBoxLayout()
        layout.addLayout(form)
        layout.addWidget(self.progress)
        layout.addWidget(self.status)
        layout.addWidget(self.btn)
        self.setLayout(layout)

    def _browse(self, edit, filt):
        p, _ = QFileDialog.getOpenFileName(self, "Select input", edit.text(), filt)
        if p:
            edit.setText(p)

    def _browse_save(self, edit, filt):
        p, _ = QFileDialog.getSaveFileName(self, "Select output", edit.text(), filt)
        if p:
            edit.setText(p)

    def start_export(self):
        if self.worker and self.worker.isRunning():
            return
        args = ["--input", self.in_edit.text(),
                "--output", self.out_edit.text(),
                "--duration", str(self.dur_spin.value()),
                "--fps", str(self.fps_spin.value()),
                "--width", str(self.w_spin.value()),
                "--height", str(self.h_spin.value()),
                "--crf", str(self.crf_spin.value()),
                "--preset", self.preset_combo.currentText()]
        self.progress.setValue(0)
        self.status.setText("Starting...")
        self.btn.setEnabled(False)
        self._duration = 0.0
        self._start = time.time()
        self.progress.setRange(0, 0)   # busy mode until the real duration is known
        self.worker = ExportWorker(args)
        self.worker.progress.connect(self.progress.setValue)
        self.worker.status.connect(self.status.setText)
        self.worker.duration_ready.connect(self.on_duration)
        self.worker.finished_ok.connect(self.on_done)
        self.worker.failed.connect(self.on_failed)
        self.worker.start()

    def on_duration(self, duration):
        self._duration = duration
        self._start = time.time()
        self.progress.setRange(0, 100)
        self.progress.setValue(0)
        self.timer.start(200)

    def _tick(self):
        if self._duration > 0 and self.progress.value() < 96:
            elapsed = time.time() - self._start
            pct = min(95, int(elapsed / self._duration * 100))
            self.progress.setValue(pct)

    def on_done(self, path):
        self.timer.stop()
        self.progress.setRange(0, 100)
        self.progress.setValue(100)
        self.status.setText(f"Done: {path}")
        self.btn.setEnabled(True)
        QMessageBox.information(self, "Export complete", f"Saved:\n{path}")

    def on_failed(self, msg):
        self.timer.stop()
        self.progress.setRange(0, 100)
        self.status.setText(f"Failed: {msg}")
        self.btn.setEnabled(True)
        QMessageBox.critical(self, "Export failed", msg)


def main():
    app = QApplication(sys.argv)
    w = ExportWindow()
    w.show()
    sys.exit(app.exec())


if __name__ == "__main__":
    main()
