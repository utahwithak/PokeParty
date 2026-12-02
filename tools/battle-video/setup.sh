#!/bin/zsh
set -eu
task_dir=${0:A:h}
task_python=${BATTLE_VIDEO_PYTHON:-python3.14}
if ! command -v "$task_python" >/dev/null; then
    task_python=python3
fi
"$task_python" -c 'import sys; assert (3, 10) <= sys.version_info[:2] <= (3, 14), "Use Python 3.10–3.14; set BATTLE_VIDEO_PYTHON to its executable"'
"$task_python" -m venv "$task_dir/.venv"
"$task_dir/.venv/bin/python" -m pip install -r "$task_dir/requirements.txt"
mkdir -p "$task_dir/bin"
swiftc -O "$task_dir/ocr.swift" -o "$task_dir/bin/ocr"
"$task_dir/.venv/bin/python" "$task_dir/video_pipeline.py" --help
