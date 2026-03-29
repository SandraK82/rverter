"""
rverter Qt GUI — cross-platform drag & drop asset extraction.
"""
import os, sys, platform
from pathlib import Path
from PySide6.QtWidgets import (
    QApplication, QMainWindow, QWidget, QVBoxLayout, QHBoxLayout,
    QLabel, QPushButton, QFileDialog, QProgressBar, QListWidget,
    QListWidgetItem, QFrame, QSplitter, QTextEdit,
)
from PySide6.QtCore import Qt, QThread, Signal, QMimeData, QUrl, QProcess
from PySide6.QtGui import QDragEnterEvent, QDropEvent, QFont, QColor, QPalette

from rverter_app.core.engine import detect_input, extract


class ExtractionWorker(QThread):
    """Runs extraction in background thread."""
    progress = Signal(float, str)
    finished = Signal(dict)
    error = Signal(str)

    def __init__(self, input_path: str, output_dir: str):
        super().__init__()
        self.input_path = input_path
        self.output_dir = output_dir

    def run(self):
        try:
            result = extract(
                self.input_path,
                self.output_dir,
                progress=lambda pct, msg: self.progress.emit(pct, msg),
            )
            self.finished.emit(result)
        except Exception as e:
            self.error.emit(str(e))


class DropZone(QFrame):
    """Drag & drop area for asset files/folders."""
    file_dropped = Signal(str)

    def __init__(self):
        super().__init__()
        self.setAcceptDrops(True)
        self.setMinimumHeight(200)
        self.setFrameShape(QFrame.StyledPanel)

        layout = QVBoxLayout(self)
        layout.setAlignment(Qt.AlignCenter)

        icon = QLabel("\U0001F4E6")  # package emoji
        icon.setFont(QFont("", 48))
        icon.setAlignment(Qt.AlignCenter)
        layout.addWidget(icon)

        text = QLabel("Drop Unity (.unitypackage) or\nUnreal project folder here")
        text.setFont(QFont("", 14))
        text.setAlignment(Qt.AlignCenter)
        layout.addWidget(text)

        sub = QLabel("or click to browse")
        sub.setFont(QFont("", 10))
        sub.setAlignment(Qt.AlignCenter)
        sub.setStyleSheet("color: #888;")
        layout.addWidget(sub)

        self._set_hover(False)

    def _set_hover(self, active: bool):
        border = "#4a9eff" if active else "#555"
        bg = "#1a2a3a" if active else "#1e1e2e"
        self.setStyleSheet(
            f"DropZone {{ border: 3px dashed {border}; border-radius: 12px; background-color: {bg}; }}"
        )

    def dragEnterEvent(self, event: QDragEnterEvent):
        if event.mimeData().hasUrls():
            event.acceptProposedAction()
            self._set_hover(True)

    def dragLeaveEvent(self, event):
        self._set_hover(False)

    def dropEvent(self, event: QDropEvent):
        self._set_hover(False)
        urls = event.mimeData().urls()
        if urls:
            self.file_dropped.emit(urls[0].toLocalFile())

    def mousePressEvent(self, event):
        if event.button() != Qt.LeftButton:
            return
        path, _ = QFileDialog.getOpenFileName(
            self, "Select Asset Package", "",
            "Unity Packages (*.unitypackage);;ZIP Archives (*.zip);;All Files (*)",
        )
        if not path:
            path = QFileDialog.getExistingDirectory(self, "Select Unreal Project Folder")
        if path:
            self.file_dropped.emit(path)


class JobWidget(QWidget):
    """Shows one extraction job with progress."""

    def __init__(self, name: str):
        super().__init__()
        layout = QVBoxLayout(self)
        layout.setContentsMargins(8, 4, 8, 4)

        header = QHBoxLayout()
        self.name_label = QLabel(f"\U0001F4C1 {name}")
        self.name_label.setFont(QFont("", 11, QFont.Bold))
        header.addWidget(self.name_label)
        self.status_label = QLabel("Starting...")
        self.status_label.setStyleSheet("color: #888;")
        header.addStretch()
        header.addWidget(self.status_label)
        layout.addLayout(header)

        self.progress_bar = QProgressBar()
        self.progress_bar.setRange(0, 1000)
        self.progress_bar.setValue(0)
        self.progress_bar.setTextVisible(False)
        self.progress_bar.setFixedHeight(6)
        self.progress_bar.setStyleSheet(
            "QProgressBar { background-color: #333; border-radius: 3px; }"
            "QProgressBar::chunk { background-color: #4a9eff; border-radius: 3px; }"
        )
        layout.addWidget(self.progress_bar)

        self.message_label = QLabel("")
        self.message_label.setStyleSheet("color: #aaa; font-size: 10px;")
        layout.addWidget(self.message_label)

    def update_progress(self, pct: float, message: str):
        self.progress_bar.setValue(int(pct * 1000))
        self.message_label.setText(message)
        self.status_label.setText(f"{int(pct * 100)}%")

    def mark_done(self, results: dict):
        self.progress_bar.setValue(1000)
        self.status_label.setText("Done")
        self.status_label.setStyleSheet("color: #4aff7a;")
        self.progress_bar.setStyleSheet(
            "QProgressBar { background-color: #333; border-radius: 3px; }"
            "QProgressBar::chunk { background-color: #4aff7a; border-radius: 3px; }"
        )
        parts = []
        for key in ("textures", "meshes", "static_meshes", "skeletal_meshes",
                     "materials", "materials_glsl", "shaders_glsl", "prefabs", "animations"):
            val = results.get(key, 0)
            if val > 0:
                parts.append(f"{val} {key.replace('_', ' ')}")
        self.message_label.setText(" | ".join(parts) if parts else "Complete")

    def mark_error(self, error: str):
        self.status_label.setText("Error")
        self.status_label.setStyleSheet("color: #ff4a4a;")
        self.message_label.setText(error)
        self.progress_bar.setStyleSheet(
            "QProgressBar { background-color: #333; border-radius: 3px; }"
            "QProgressBar::chunk { background-color: #ff4a4a; border-radius: 3px; }"
        )


class MainWindow(QMainWindow):
    """Main application window with drag & drop."""

    def __init__(self):
        super().__init__()
        self.setWindowTitle("rverter \u2014 Asset Extractor")
        self.setMinimumSize(700, 500)
        self.resize(800, 600)
        self._workers = []
        self._apply_dark_theme()

        central = QWidget()
        self.setCentralWidget(central)
        layout = QVBoxLayout(central)
        layout.setSpacing(12)
        layout.setContentsMargins(16, 16, 16, 16)

        title = QLabel("rverter")
        title.setFont(QFont("", 24, QFont.Bold))
        title.setAlignment(Qt.AlignCenter)
        layout.addWidget(title)

        subtitle = QLabel("Unity & Unreal Asset Extraction \u2014 macOS / Windows / Linux")
        subtitle.setFont(QFont("", 11))
        subtitle.setAlignment(Qt.AlignCenter)
        subtitle.setStyleSheet("color: #888;")
        layout.addWidget(subtitle)

        self.drop_zone = DropZone()
        self.drop_zone.file_dropped.connect(self._on_drop)
        layout.addWidget(self.drop_zone)

        jobs_header = QLabel("Jobs")
        jobs_header.setFont(QFont("", 12, QFont.Bold))
        layout.addWidget(jobs_header)

        self._job_layout = QVBoxLayout()
        self._job_layout.setSpacing(4)
        job_container = QWidget()
        job_container.setLayout(self._job_layout)
        layout.addWidget(job_container)

        layout.addStretch()

        footer = QLabel("Supports .unitypackage \u2022 Unreal project folders \u2022 ZIP archives")
        footer.setAlignment(Qt.AlignCenter)
        footer.setStyleSheet("color: #555; font-size: 10px;")
        layout.addWidget(footer)

    def _apply_dark_theme(self):
        pal = QPalette()
        pal.setColor(QPalette.Window, QColor(30, 30, 46))
        pal.setColor(QPalette.WindowText, QColor(220, 220, 230))
        pal.setColor(QPalette.Base, QColor(25, 25, 40))
        pal.setColor(QPalette.AlternateBase, QColor(35, 35, 50))
        pal.setColor(QPalette.Text, QColor(220, 220, 230))
        pal.setColor(QPalette.Button, QColor(45, 45, 60))
        pal.setColor(QPalette.ButtonText, QColor(220, 220, 230))
        pal.setColor(QPalette.Highlight, QColor(74, 158, 255))
        self.setPalette(pal)

    def _on_drop(self, path: str):
        input_type = detect_input(path)
        if not input_type:
            return

        name = os.path.basename(path)
        output_dir = os.path.join(
            os.path.dirname(path),
            os.path.splitext(name)[0] + "_extracted",
        )

        job = JobWidget(name)
        self._job_layout.addWidget(job)
        self.drop_zone.setMaximumHeight(120)

        worker = ExtractionWorker(path, output_dir)
        worker.progress.connect(job.update_progress)
        worker.finished.connect(lambda r: self._on_done(job, r, output_dir))
        worker.error.connect(job.mark_error)
        self._workers.append(worker)
        worker.start()

    def _on_done(self, job: JobWidget, results: dict, output_dir: str):
        job.mark_done(results)
        _open_folder(output_dir)


def _open_folder(path: str):
    """Open a folder in the platform's file manager."""
    system = platform.system()
    if system == "Darwin":
        QProcess.startDetached("open", [path])
    elif system == "Windows":
        QProcess.startDetached("explorer", [path.replace("/", "\\")])
    else:
        QProcess.startDetached("xdg-open", [path])


def run_gui():
    """Launch the Qt GUI."""
    app = QApplication(sys.argv)
    app.setStyle("Fusion")
    window = MainWindow()
    window.show()
    sys.exit(app.exec())
