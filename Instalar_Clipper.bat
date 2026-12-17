@echo off
set "SELF=%~f0"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$c = ([IO.File]::ReadAllText($env:SELF, [Text.Encoding]::UTF8)) -split ('###' + 'START_PS###'), 2; Invoke-Expression $c[1]"
pause
exit /b
###START_PS###

$ErrorActionPreference = "Continue"
$InstallDir = "C:\YouTubeClipper"
$DesktopDir = [Environment]::GetFolderPath("Desktop")

Write-Host "=============================================" -ForegroundColor Cyan
Write-Host "   INSTALADOR - YOUTUBE LIVE & VOD CLIPPER   " -ForegroundColor Cyan
Write-Host "=============================================" -ForegroundColor Cyan
Write-Host ""

function Refresh-EnvPath {
    $env:Path = [Environment]::GetEnvironmentVariable("Path","Machine") + ";" + [Environment]::GetEnvironmentVariable("Path","User")
}

function Get-PythonPath {
    foreach ($cmd in @("python", "py")) {
        $found = Get-Command $cmd -ErrorAction SilentlyContinue
        if ($found -and $found.Source -notlike "*WindowsApps*") {
            try {
                $exe = & $found.Source -c "import sys; print(sys.executable)" 2>$null
                if ($LASTEXITCODE -eq 0 -and $exe) { return $exe.Trim() }
            } catch {}
        }
    }
    foreach ($p in @(
        "$env:LOCALAPPDATA\Programs\Python\Python313\python.exe",
        "$env:LOCALAPPDATA\Programs\Python\Python312\python.exe",
        "$env:LOCALAPPDATA\Programs\Python\Python311\python.exe",
        "C:\Program Files\Python312\python.exe",
        "C:\Program Files\Python311\python.exe"
    )) {
        if (Test-Path $p) { return $p }
    }
    return $null
}

# 1. Verificar / Instalar Python
$pyExe = Get-PythonPath
if (-not $pyExe) {
    Write-Host "[1/5] Instalando Python 3.12..." -ForegroundColor Yellow
    winget install -e --id Python.Python.3.12 --accept-package-agreements --accept-source-agreements
    Refresh-EnvPath
    $pyExe = Get-PythonPath
} else {
    Write-Host "[1/5] Python encontrado: $pyExe" -ForegroundColor Green
}

if (-not $pyExe) {
    Write-Host "ERROR: No se pudo detectar Python despues de instalar. Reinicia la PC e intenta de nuevo." -ForegroundColor Red
    return
}

# 2. Verificar / Instalar FFmpeg
Refresh-EnvPath
if (-not (Get-Command "ffmpeg" -ErrorAction SilentlyContinue)) {
    Write-Host "[2/5] Instalando FFmpeg..." -ForegroundColor Yellow
    winget install -e --id Gyan.FFmpeg --accept-package-agreements --accept-source-agreements
    Refresh-EnvPath
} else {
    Write-Host "[2/5] FFmpeg ya esta instalado." -ForegroundColor Green
}

# 3. Verificar / Instalar Deno
if (-not (Get-Command "deno" -ErrorAction SilentlyContinue)) {
    Write-Host "[3/5] Instalando Deno..." -ForegroundColor Yellow
    winget install -e --id DenoLand.Deno --accept-package-agreements --accept-source-agreements
    Refresh-EnvPath
} else {
    Write-Host "[3/5] Deno ya esta instalado." -ForegroundColor Green
}

# 4. Instalar librerias de Python
Write-Host "[4/5] Instalando/actualizando fastapi, uvicorn y yt-dlp..." -ForegroundColor Yellow
& $pyExe -m pip install --upgrade pip
& $pyExe -m pip install --upgrade fastapi uvicorn "yt-dlp[default]"

# 5. Crear carpeta y archivos
Write-Host "[5/5] Creando archivos en $InstallDir ..." -ForegroundColor Yellow
New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null

$appPy = @'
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
'@

$indexHtml = @'
<!DOCTYPE html>
<html lang="es">
<head>
  <meta charset="UTF-8" />
  <title>YouTube Live & VOD Clipper</title>
  <script src="https://cdn.jsdelivr.net/npm/hls.js@latest"></script>
  <style>
    body { font-family: system-ui, sans-serif; background: #111; color: #eee; max-width: 960px; margin: 24px auto; padding: 0 16px; }
    .row { display: flex; gap: 10px; margin-bottom: 14px; align-items: center; flex-wrap: wrap; }
    input[type="text"] { flex: 1; padding: 10px; border-radius: 6px; border: 1px solid #333; background: #1e1e1e; color: #fff; }
    button { padding: 10px 16px; border: none; border-radius: 6px; cursor: pointer; font-weight: 600; background: #2563eb; color: #fff; }
    button:hover { background: #1d4ed8; }
    button.secondary { background: #333; }
    button.secondary:hover { background: #444; }
    button.export { background: #16a34a; }
    button.export:hover { background: #15803d; }
    button:disabled { opacity: 0.5; cursor: not-allowed; }
    video { width: 100%; background: #000; border-radius: 8px; margin-bottom: 12px; }
    .card { background: #1a1a1a; padding: 14px; border-radius: 8px; border: 1px solid #2a2a2a; }
    .badge { font-family: monospace; background: #262626; padding: 4px 8px; border-radius: 4px; }
  </style>
</head>
<body>
  <h2>YouTube Clipper (Vivo y Videos Completos)</h2>

  <div class="row">
    <input id="ytUrl" type="text" placeholder="Pega una URL de YouTube (Vivo o Video normal)" />
    <button onclick="startStream()">Cargar Video</button>
    <button id="liveBtn" class="secondary" onclick="jumpToLive()" style="display:none;">Ir al Vivo</button>
  </div>

  <div class="row">
    <label>
      <input type="checkbox" id="fromStart" />
      Si es un vivo, cargar desde el inicio (00:00:00)
    </label>
  </div>

  <div id="status" style="margin-bottom: 10px; color: #aaa;">En espera</div>
  <video id="video" controls></video>

  <div class="card">
    <div class="row">
      <button class="secondary" onclick="setIn()">Marcar IN [ I ]</button>
      <span id="inLabel" class="badge">IN: --:--:--</span>

      <button class="secondary" onclick="setOut()">Marcar OUT [ O ]</button>
      <span id="outLabel" class="badge">OUT: --:--:--</span>

      <span id="durLabel" class="badge">Duracion: 0.0s</span>
    </div>

    <div class="row">
      <label>
        <input type="checkbox" id="exactMode" />
        Corte exacto por cuadro (re-codifica; tarda unos segundos mas)
      </label>
      <button id="exportBtn" class="export" onclick="exportClip()" disabled>Exportar y Descargar MP4</button>
    </div>
  </div>

  <script>
    const video = document.getElementById("video");
    const statusEl = document.getElementById("status");
    const liveBtn = document.getElementById("liveBtn");

    let hls = null;
    let activeMode = "live";
    let startFromZero = false;
    let inVal = null;
    let outVal = null;

    function fmtClock(ms) { return new Date(ms).toLocaleTimeString(); }
    function fmtSec(sec) {
      const s = Math.floor(sec % 60).toString().padStart(2, "0");
      const m = Math.floor((sec / 60) % 60).toString().padStart(2, "0");
      const h = Math.floor(sec / 3600).toString().padStart(2, "0");
      return `${h}:${m}:${s}`;
    }

    function resetMarkers() {
      inVal = null; outVal = null;
      document.getElementById("inLabel").textContent = "IN: --:--:--";
      document.getElementById("outLabel").textContent = "OUT: --:--:--";
      document.getElementById("durLabel").textContent = "Duracion: 0.0s";
      document.getElementById("exportBtn").disabled = true;
    }

    async function startStream() {
      const url = document.getElementById("ytUrl").value.trim();
      if (!url) return alert("Pega una URL de YouTube primero");

      resetMarkers();
      startFromZero = document.getElementById("fromStart").checked;
      statusEl.textContent = "Analizando URL de YouTube con yt-dlp...";

      const res = await fetch("/api/start", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url, from_start: startFromZero }),
      });

      if (!res.ok) {
        const err = await res.json();
        statusEl.textContent = "Error: " + err.detail;
        return;
      }

      const info = await res.json();
      activeMode = info.mode;
      statusEl.textContent = activeMode === "vod"
        ? "Descargando video completo para editar sin cortes..."
        : "Cargando primeros segmentos en vivo...";

      pollUntilReady();
    }

    async function pollUntilReady() {
      const res = await fetch("/api/status");
      const data = await res.json();

      if (data.failed) { statusEl.textContent = "Fallo la descarga del video. Revisa la consola."; return; }
      if (data.ready) {
        if (data.mode === "vod") initVodPlayer();
        else initLivePlayer();
        return;
      }
      if (data.running || data.mode === "vod") setTimeout(pollUntilReady, 1000);
      else statusEl.textContent = "El proceso se detuvo inesperadamente.";
    }

    function initVodPlayer() {
      if (hls) { hls.destroy(); hls = null; }
      activeMode = "vod";
      liveBtn.style.display = "none";
      video.src = "/buffer/vod.mp4?t=" + Date.now();
      video.play().catch(() => {});
      statusEl.textContent = "Video completo cargado. Navega libremente por toda la barra!";
    }

    function initLivePlayer() {
      if (hls) hls.destroy();
      activeMode = "live";
      liveBtn.style.display = "inline-block";
      const cfg = startFromZero
        ? { startPosition: 0, liveDurationInfinity: true }
        : { liveDurationInfinity: true, liveSyncDurationCount: 3 };
      hls = new Hls(cfg);
      hls.loadSource("/buffer/stream.m3u8");
      hls.attachMedia(video);
      hls.on(Hls.Events.MANIFEST_PARSED, () => video.play().catch(() => {}));
      statusEl.textContent = startFromZero
        ? "Vivo cargado desde el inicio. Podes retroceder o ir al vivo!"
        : "Buffer en vivo activo. Podes retroceder y recortar!";
    }

    function jumpToLive() {
      if (hls && hls.liveSyncPosition != null) {
        video.currentTime = hls.liveSyncPosition;
        video.play();
      }
    }

    function getCurrentPos() {
      if (activeMode === "vod") return video.currentTime;
      if (!hls || !hls.playingDate) { alert("Espera a que empiece a reproducirse el video."); return null; }
      return hls.playingDate.getTime();
    }

    function setIn() {
      const pos = getCurrentPos(); if (pos === null) return;
      inVal = pos;
      document.getElementById("inLabel").textContent = "IN: " + (activeMode === "vod" ? fmtSec(inVal) : fmtClock(inVal));
      updateDuration();
    }

    function setOut() {
      const pos = getCurrentPos(); if (pos === null) return;
      outVal = pos;
      document.getElementById("outLabel").textContent = "OUT: " + (activeMode === "vod" ? fmtSec(outVal) : fmtClock(outVal));
      updateDuration();
    }

    function updateDuration() {
      const btn = document.getElementById("exportBtn");
      if (inVal !== null && outVal !== null && outVal > inVal) {
        const sec = activeMode === "vod" ? (outVal - inVal) : ((outVal - inVal) / 1000);
        document.getElementById("durLabel").textContent = `Duracion: ${sec.toFixed(1)}s`;
        btn.disabled = false;
      } else {
        document.getElementById("durLabel").textContent = "Duracion: Invalida";
        btn.disabled = true;
      }
    }

    async function exportClip() {
      const btn = document.getElementById("exportBtn");
      btn.disabled = true;
      btn.textContent = "Exportando...";
      try {
        const res = await fetch("/api/clip", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ mode: activeMode, start: inVal, end: outVal, exact: document.getElementById("exactMode").checked }),
        });
        if (!res.ok) { const err = await res.json(); alert("Error al exportar: " + err.detail); return; }
        const data = await res.json();
        const a = document.createElement("a");
        a.href = data.download_url; a.download = data.filename;
        document.body.appendChild(a); a.click(); a.remove();
      } finally {
        btn.disabled = false;
        btn.textContent = "Exportar y Descargar MP4";
      }
    }

    document.addEventListener("keydown", (e) => {
      if (e.target.tagName === "INPUT") return;
      if (e.key.toLowerCase() === "i") setIn();
      if (e.key.toLowerCase() === "o") setOut();
    });
  </script>
</body>
</html>
'@

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText("$InstallDir\app.py", $appPy, $utf8NoBom)
[System.IO.File]::WriteAllText("$InstallDir\index.html", $indexHtml, $utf8NoBom)

$launcherBat = @"
@echo off
cd /d "$InstallDir"
start /b cmd /c "timeout /t 2 >nul && start http://localhost:8000"
"$pyExe" -m uvicorn app:app --host 0.0.0.0 --port 8000
pause
"@

[System.IO.File]::WriteAllText("$InstallDir\Iniciar.bat", $launcherBat, $utf8NoBom)
[System.IO.File]::WriteAllText("$DesktopDir\Abrir_YouTube_Clipper.bat", $launcherBat, $utf8NoBom)

Write-Host ""
Write-Host "=============================================" -ForegroundColor Green
Write-Host "  INSTALACION COMPLETA!" -ForegroundColor Green
Write-Host "  Carpeta creada: $InstallDir" -ForegroundColor Green
Write-Host "  Acceso directo creado en tu Escritorio:" -ForegroundColor Green
Write-Host "  -> Abrir_YouTube_Clipper.bat" -ForegroundColor Green
Write-Host "=============================================" -ForegroundColor Green