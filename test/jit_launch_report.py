"""Exercise the public command on combined logs, including an interrupted launch."""
import csv
import io
from pathlib import Path
import subprocess
import sys


example = """unrelated /private/example
01 LC32LAUNCH settings t=0.02 ms
LC32LAUNCH main-jit-ready t=2.00 ms
LC32LAUNCH translations-ready t=6.00 ms
LC32LAUNCH pools-ready t=7.50 ms
LC32LAUNCH snapshot parallel=1 open=0.50 verify=3.00 index=1.00 load=4.50 wait=0.01 ms
LC32LAUNCH translations=disk restored=160 bytes=1000
LC32LAUNCH runtime-ready t=7.60 ms
LC32LAUNCH guest-ready t=9.25 ms
LC32LAUNCH uiapplication-main t=18.50 ms
LC32LAUNCH first-gl-present t=24.34 ms
LC32LAUNCH profile end=first-gl-present
LC32LAUNCH work=main-replay calls=80 units=155 total=4.123 ms beforeApp=3.123 ms
LC32LAUNCH settings t=0.02 ms
LC32LAUNCH translations=shared restored=0 bytes=0
LC32LAUNCH first-metal-drawable-request t=16.25 ms
LC32LAUNCH settings t=0.02 ms
"""
script = Path(__file__).resolve().parents[1] / "Scripts/launch-report.py"
output = subprocess.check_output([sys.executable, str(script), "-"], input=example, text=True)
assert "private" not in output
gl, metal, partial = csv.DictReader(io.StringIO(output))
assert gl["mode"] == "disk" and gl["parallel"] == "1"
assert float(gl["worker_setup_ms"]) == 5.5 and float(gl["snapshot_wait_ms"]) == 0.01
assert float(gl["guest_init_ms"]) == 9.25 and float(gl["app_to_render_ms"]) == 5.84
assert gl["main_replay_units"] == "155" and gl["main_replay_before_app_ms"] == "3.123"
assert metal["render_event"] == "first-metal-drawable-request" and not metal["main_replay_units"]
assert metal["mode"] == "shared" and not metal["parallel"]
assert not partial["render_ms"] and not partial["mode"]
print("Launch report PASS")
