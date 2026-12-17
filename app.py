import os
import shutil
import subprocess
import sys
import uuid
from datetime import datetime
from pathlib import Path
from typing import Optional

from fastapi import FastAPI, HTTPException
from fastapi.responses import HTMLResponse, Response
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel

app = FastAPI()

BASE_DIR = Path(__file__).parent.resolve()
BUFFER_DIR = BASE_DIR / "buffer"
CLIPS_DIR = BASE_DIR / "clips"
BUFFER_DIR.mkdir(exist_ok=True)
CLIPS_DIR.mkdir(exist_ok=True)

ffmpeg_proc: Optional[subprocess.Popen] = None
yt_proc: Optional[subprocess.Popen] = None
vod_proc: Optional[subprocess.Popen] = None
current_url: Optional[str] = None
current_mode: str = "live"


class StartRequest(BaseModel):
    url: str
    from_start: bool = False


class ClipRequest(BaseModel):
    mode: str = "live"
    start: float
    end: float
    exact: bool = False


def yt_cmd(*args: str) -> list[str]:
    cmd = [sys.executable, "-m", "yt_dlp", "--no-playlist"]
    cookies_file = BASE_DIR / "cookies.txt"
    if cookies_file.exists():
        cmd += ["--cookies", str(cookies_file)]
    cmd.extend(args)
    return cmd


def find_ffmpeg() -> str:
    local_exe = BASE_DIR / "ffmpeg.exe"
    if local_exe.exists():
        return str(local_exe)
    path_exe = shutil.which("ffmpeg")
    if path_exe:
        return path_exe
    raise HTTPException(
        status_code=500,
        detail="No se encontro ffmpeg. Instalalo en el PATH o pega ffmpeg.exe en C:\\YouTubeClipper.",
    )


def kill_proc(proc: Optional[subprocess.Popen]):
    if proc and proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=4)
        except subprocess.TimeoutExpired:
            proc.kill()


def stop_ingest():
    global ffmpeg_proc, yt_proc, vod_proc
    kill_proc(ffmpeg_proc)
    kill_proc(yt_proc)
    kill_proc(vod_proc)
    ffmpeg_proc = None
    yt_proc = None
    vod_proc = None


@app.on_event("shutdown")
def on_shutdown():
    stop_ingest()


@app.get("/", response_class=HTMLResponse)
def index():
    return (BASE_DIR / "index.html").read_text(encoding="utf-8")


@app.post("/api/start")
def start_stream(req: StartRequest):
    global ffmpeg_proc, yt_proc, vod_proc, current_url, current_mode
    ffmpeg_bin = find_ffmpeg()
    ffmpeg_dir = str(Path(ffmpeg_bin).parent)
    stop_ingest()

    shutil.rmtree(BUFFER_DIR, ignore_errors=True)
    BUFFER_DIR.mkdir(exist_ok=True)

    probe = subprocess.run(
        yt_cmd("--print", "%(is_live)s", req.url),
        capture_output=True,
        text=True,
    )
    if probe.returncode != 0:
        err = probe.stderr.strip() or probe.stdout.strip() or "No se pudo leer la URL"
        raise HTTPException(status_code=400, detail=f"yt-dlp fallo: {err}")

    is_live = probe.stdout.strip().lower() == "true"
    current_url = req.url

    if not is_live:
        current_mode = "vod"
        vod_file = BUFFER_DIR / "vod.mp4"
        cmd_vod = yt_cmd(
            "-N", "8",
            "-f", "bv*[vcodec^=avc1][height<=1080]+ba[acodec^=mp4a]/b[ext=mp4]/b",
            "--merge-output-format", "mp4",
            "--ffmpeg-location", ffmpeg_dir,
            "-o", str(vod_file),
            req.url,
        )
        vod_proc = subprocess.Popen(cmd_vod)
        return {"status": "started", "mode": "vod"}

    current_mode = "live"
    if req.from_start:
        cmd_yt = yt_cmd(
            "--live-from-start",
            "-f", "bv*[vcodec^=avc1][height<=1080]+ba[acodec^=mp4a]/bv*+ba/b",
            "--ffmpeg-location", ffmpeg_dir,
            "-o", "-",
            req.url,
        )
        yt_proc = subprocess.Popen(cmd_yt, stdout=subprocess.PIPE)

        cmd_ff = [
            ffmpeg_bin, "-y", "-loglevel", "warning",
            "-i", "pipe:0",
            "-c", "copy",
            "-f", "hls",
            "-hls_time", "2",
            "-hls_list_size", "0",
            "-hls_flags", "program_date_time+independent_segments",
            "-hls_segment_filename", str(BUFFER_DIR / "seg_%05d.ts"),
            str(BUFFER_DIR / "stream.m3u8"),
        ]
        ffmpeg_proc = subprocess.Popen(cmd_ff, stdin=yt_proc.stdout)
        if yt_proc.stdout:
            yt_proc.stdout.close()
        return {"status": "started", "mode": "live", "from_start": True}

    res = subprocess.run(
        yt_cmd(
            "-g",
            "-f", "bv*[vcodec^=avc1][height<=1080]+ba[acodec^=mp4a]/b[vcodec^=avc1]/b",
            req.url,
        ),
        capture_output=True,
        text=True,
    )
    if res.returncode != 0 or not res.stdout.strip():
        err = res.stderr.strip() or "Error al obtener streams"
        raise HTTPException(status_code=400, detail=f"yt-dlp fallo: {err}")

    stream_urls = [line.strip() for line in res.stdout.strip().splitlines() if line.strip()]
    cmd_ff = [ffmpeg_bin, "-y", "-loglevel", "warning"]
    for u in stream_urls:
        cmd_ff += ["-reconnect", "1", "-reconnect_streamed", "1", "-reconnect_delay_max", "5", "-i", u]
    if len(stream_urls) >= 2:
        cmd_ff += ["-map", "0:v:0", "-map", "1:a:0"]

    cmd_ff += [
        "-c", "copy",
        "-f", "hls",
        "-hls_time", "2",
        "-hls_list_size", "900",
        "-hls_flags", "delete_segments+program_date_time+independent_segments",
        "-hls_segment_filename", str(BUFFER_DIR / "seg_%05d.ts"),
        str(BUFFER_DIR / "stream.m3u8"),
    ]
    ffmpeg_proc = subprocess.Popen(cmd_ff)
    return {"status": "started", "mode": "live", "from_start": False}


@app.post("/api/stop")
def stop_stream():
    stop_ingest()
    return {"status": "stopped"}


@app.get("/api/status")
def status():
    if current_mode == "vod":
        vod_file = BUFFER_DIR / "vod.mp4"
        running = vod_proc is not None and vod_proc.poll() is None
        failed = vod_proc is not None and vod_proc.poll() not in (None, 0)
        ready = (not running) and (not failed) and vod_file.exists() and vod_file.stat().st_size > 0
        return {"mode": "vod", "running": running, "ready": ready, "failed": failed, "url": current_url}

    m3u8 = BUFFER_DIR / "stream.m3u8"
    running = ffmpeg_proc is not None and ffmpeg_proc.poll() is None
    ready = m3u8.exists() and m3u8.stat().st_size > 0
    failed = (not ready) and (
        (ffmpeg_proc is not None and ffmpeg_proc.poll() not in (None, 0))
        or (yt_proc is not None and yt_proc.poll() not in (None, 0))
    )
    return {"mode": "live", "running": running, "ready": ready, "failed": failed, "url": current_url}


@app.get("/buffer/stream.m3u8")
def get_playlist():
    m3u8 = BUFFER_DIR / "stream.m3u8"
    if not m3u8.exists():
        raise HTTPException(status_code=404, detail="Stream not ready")
    return Response(
        content=m3u8.read_text(encoding="utf-8"),
        media_type="application/vnd.apple.mpegurl",
        headers={"Cache-Control": "no-store"},
    )


app.mount("/buffer", StaticFiles(directory=str(BUFFER_DIR)), name="buffer")
app.mount("/clips", StaticFiles(directory=str(CLIPS_DIR)), name="clips")


def parse_m3u8_segments():
    m3u8 = BUFFER_DIR / "stream.m3u8"
    if not m3u8.exists():
        return []

    segments = []
    cur_pdt_ms = None
    cur_dur_ms = 2000

    for raw in m3u8.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if line.startswith("#EXT-X-PROGRAM-DATE-TIME:"):
            iso_str = line.split(":", 1)[1].strip()
            cur_pdt_ms = int(datetime.fromisoformat(iso_str).timestamp() * 1000)
        elif line.startswith("#EXTINF:"):
            dur_sec = float(line.split(":", 1)[1].split(",", 1)[0])
            cur_dur_ms = int(dur_sec * 1000)
        elif line and not line.startswith("#") and cur_pdt_ms is not None:
            segments.append({
                "file": BUFFER_DIR / line,
                "start_ms": cur_pdt_ms,
                "end_ms": cur_pdt_ms + cur_dur_ms,
            })
            cur_pdt_ms = None
    return segments


@app.post("/api/clip")
def create_clip(req: ClipRequest):
    if req.end <= req.start:
        raise HTTPException(status_code=400, detail="El punto OUT debe ser posterior al IN")

    ffmpeg_bin = find_ffmpeg()
    clip_id = uuid.uuid4().hex[:8]
    out_file = CLIPS_DIR / f"clip_{clip_id}.mp4"

    if req.mode == "vod":
        vod_file = BUFFER_DIR / "vod.mp4"
        if not vod_file.exists():
            raise HTTPException(status_code=404, detail="No se encontro el video VOD")
        duration_sec = req.end - req.start
        if req.exact:
            cmd = [
                ffmpeg_bin, "-y", "-i", str(vod_file),
                "-ss", f"{req.start:.3f}", "-t", f"{duration_sec:.3f}",
                "-c:v", "libx264", "-preset", "veryfast", "-crf", "18",
                "-c:a", "aac", "-movflags", "+faststart",
                str(out_file),
            ]
        else:
            cmd = [
                ffmpeg_bin, "-y", "-ss", f"{req.start:.3f}",
                "-i", str(vod_file),
                "-t", f"{duration_sec:.3f}",
                "-c", "copy", "-avoid_negative_ts", "make_zero",
                "-movflags", "+faststart",
                str(out_file),
            ]
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode != 0:
            raise HTTPException(status_code=500, detail=f"FFmpeg fallo al exportar: {res.stderr}")
        return {"download_url": f"/clips/{out_file.name}", "filename": out_file.name}

    segments = parse_m3u8_segments()
    matching = [
        s for s in segments
        if s["end_ms"] > req.start and s["start_ms"] < req.end and s["file"].exists()
    ]
    if not matching:
        raise HTTPException(status_code=404, detail="El rango seleccionado ya salio del buffer en vivo")

    offset_sec = max(0.0, (req.start - matching[0]["start_ms"]) / 1000.0)
    duration_sec = (req.end - req.start) / 1000.0
    concat_file = CLIPS_DIR / f"concat_{clip_id}.txt"
    concat_lines = [f"file '{str(s['file']).replace(os.sep, '/')}'" for s in matching]
    concat_file.write_text("\n".join(concat_lines), encoding="utf-8")

    if req.exact:
        cmd = [
            ffmpeg_bin, "-y", "-f", "concat", "-safe", "0", "-i", str(concat_file),
            "-ss", f"{offset_sec:.3f}", "-t", f"{duration_sec:.3f}",
            "-c:v", "libx264", "-preset", "veryfast", "-crf", "18",
            "-c:a", "aac", "-movflags", "+faststart",
            str(out_file),
        ]
    else:
        cmd = [
            ffmpeg_bin, "-y", "-ss", f"{offset_sec:.3f}",
            "-f", "concat", "-safe", "0", "-i", str(concat_file),
            "-t", f"{duration_sec:.3f}",
            "-c", "copy", "-avoid_negative_ts", "make_zero",
            "-movflags", "+faststart",
            str(out_file),
        ]

    res = subprocess.run(cmd, capture_output=True, text=True)
    concat_file.unlink(missing_ok=True)
    if res.returncode != 0:
        raise HTTPException(status_code=500, detail=f"FFmpeg fallo al exportar: {res.stderr}")

    return {"download_url": f"/clips/{out_file.name}", "filename": out_file.name}