# immich-ai-decode

Hardware-accelerated video decoding for [immich-moments](https://pypi.org/project/immich-moments/)
visual indexing, plus the systemd units that run the whole immich AI stack
(ML server + shard indexers + catch-up timer + health check) on a Proxmox LXC.

The problem this solves: `immich-moments`'s visual pass spends ~91% of its time in
[PySceneDetect](https://www.scenedetect.com/)'s OpenCV backend decoding 4K60 HEVC at
native resolution — about 7 fps on the test box, single-threaded. PySceneDetect ships
three software-decode backends (opencv / pyav / moviepy) and no hardware path; the
author has had the request open since 2018
([#76](https://github.com/Breakthrough/PySceneDetect/issues/76),
[#488](https://github.com/Breakthrough/PySceneDetect/issues/488),
[#505](https://github.com/Breakthrough/PySceneDetect/issues/505)) without merging one.
FFmpeg's VAAPI/QSV decoding is off-the-shelf; the glue to feed it into PySceneDetect
is not — this repo is that glue, as a drop-in `scenes.py`.

## What it does

`_DownscaledPipeStream` replaces the OpenCV backend with an ffmpeg subprocess pipe:

```
ffmpeg  -hwaccel vaapi -hwaccel_device /dev/dri/renderD128 \
        -hwaccel_output_format vaapi -noautorotate -i <asset> \
        -vf scale_vaapi=w=<W>:h=<H>,hwdownload -f rawvideo -pix_fmt nv12 -
```

frames arrive as nv12, become BGR in Python via `cv2.cvtColor`, and the display
rotation matrix is applied with `cv2.rotate`. Detection width is capped at 1280
(`DETECT_WIDTH`) and never upscales a smaller source.

Measured on an Intel i5-13500H LXC with an Alder Lake iGPU:

| asset | OpenCV backend | vaapi pipe |
|---|---|---|
| 4K10-bit, 491 frames | 69 s | 4.5 s (131 fps decode) |
| 360p rotated, 20k frames | ~500 s | 30 s (660 fps) |
| 3-shard visual index throughput | 5 /min | 23.8 /min |

After this, the decode is no longer the bottleneck — the shards spend their time
waiting on the ML server's HTTP responses.

## Gotchas this patch exists to work around

Each of these cost real debugging time; all are load-bearing.

1. **8-bit sources need the VPP.** A direct `vaapi → nv12` download is `ENOSYS` on
   libvpl builds (Debian's ffmpeg is `--enable-libvpl`, `--disable-libmfx`). Routing
   through `scale_vaapi` — even at native size, where it is a cheap copy — makes the
   `hwdownload` work for both 8-bit and 10-bit.
2. **Never ask for `bgr24` after a hardware filter.** Every chain ending in
   `-pix_fmt bgr24` writes zero frames; the auto-inserted nv12→bgr24 converter fails
   with `EINVAL`. Exit as nv12 and convert in Python.
3. **`-noautorotate` means you own the rotation.** PySceneDetect's OpenCV backend
   applies the display matrix; the pipe does not, so `scenes.py` probes
   `side_data_list.rotation` and applies `cv2.rotate` per frame. Without it the
   detector's auto-sized kernel works on the wrong orientation.
4. **`base_timecode` is mandatory on a duck-typed stream.** `SceneManager` reads it
   before the first frame; missing it crashes every shard on the first long asset —
   which looks like "running, but slowly" because short assets return before the
   pipe is ever opened.
5. **The detector is resolution-sensitive.** `ContentDetector` does no internal
   downscale, so `threshold=27` means something different at 640p than at 4K, and
   *upscaling* a small clip changes its frame-difference statistic (a 360p asset:
   139 cuts at native, 213 upscaled to 1280). Hence the native-width cap.
6. **PyAV's vaapi is 13x slower than an ffmpeg subprocess** on this hardware
   (10 fps vs 131 fps at 4K10-bit), so the pipe shells out rather than using PyAV.
7. **A pipe that dies mid-stream must not look like success.** `_content_cuts`
   requires ≥98% of the probed frame count, else it falls back to the OpenCV backend.

## Parity, honestly

Scene cuts from the new path do **not** reproduce the ones already in the database:

- On a 360p rotated asset, the patched path and the unpatched OpenCV backend on the
  *same* machine agree exactly (213 cuts) — but both differ from the 139 cuts stored
  by the original machine's OpenCV. That gap is opencv-version drift, not the patch.
- On 4K10-bit content, downscaling to 1280 averages away fade transitions (0 cuts vs
  5). Accepted: those were sub-second fades, and the alternative is 15x slower.

All *newly* indexed assets are consistent with each other, which is what search
quality depends on.

## Layout

```
patches/scenes.py.orig-1.3.2     immich-moments 1.3.2's scenes.py, verbatim from PyPI
patches/scenes.py.patched        the patched version (drop-in replacement)
systemd/immich-ml.service        ML server (CLIP / face / OCR), :3003
systemd/immich-moments-index-visual-0.service   visual shard 0/3 (MOMENTS_SHARD=i/N)
systemd/immich-moments-index-audio-0.service    audio shard 0/2 (whisper)
systemd/immich-moments-catchup.{service,timer}  daily re-index of new uploads
systemd/immich-health-check.sh   hourly ML / NAS queue / disk check
```

The patched `scenes.py` also carries an earlier, unrelated local patch: `MOMENTS_SHARD`
support in the indexer. **`uv tool install --reinstall immich-moments` overwrites both**,
so re-apply after any reinstall.

## Reproducing

```bash
# 1. pass the render node into the container (Proxmox LXC)
pct set <id> --dev0 /dev/dri

# 2. install and pin the dependency set that actually works
uv tool install immich-moments==1.3.2
uv tool run --from immich-moments python -m pip install \
    av==18.1.1 huggingface-hub==1.33.0   # av 19 drops metadata_errors= (faster-whisper breaks)

# 3. replace scenes.py
cp patches/scenes.py.patched \
   "$(dirname "$(readlink -f "$(command -v immich-moments)")")/../lib/python*/site-packages/immich_moments/scenes.py"

# 4. units
cp systemd/*.service systemd/*.timer /etc/systemd/system/
cp systemd/immich-health-check.sh /usr/local/bin/
systemctl daemon-reload && systemctl enable --now immich-ml immich-moments-index-visual-{0,1,2} \
    immich-moments-index-audio-{0,1} immich-moments-catchup.timer immich-health-check.timer
```

Requires an ffmpeg with VAAPI (`/usr/bin/ffmpeg` from Debian trixie works; the BtbN
master build in `/usr/local/bin/ffmpeg` is what was measured). Without a render node
the pipe raises and everything falls back to the OpenCV backend — slower, still correct.

## Environment

- Proxmox VE, unprivileged LXC (Debian 13), Intel i5-13500H, iGPU on `/dev/dri/renderD128`
- immich server on a Synology NAS (`:2283`), ML + indexers in the LXC
- immich-moments 1.3.2, scenedetect 0.7.4, opencv 5.1, faster-whisper 1.2.1

## ML server sizing (the other half of the pipeline)

After the decode pipe, the shards no longer wait on decoding — py-spy on a live shard
shows the time split as **~40% streaming the original from the NAS, ~26% numpy scene
detection, ~12-24% waiting on ML `/predict`**. It is a mix, not one bottleneck, so
worker count is a secondary lever. Measured on the 16-thread box:

| config | offline aggregate CLIP throughput | live 3-shard rate |
|---|---|---|
| 2 workers × intra 8 (immich default-ish) | 10.9 img/s | 23.8 /min (one window) |
| **4 × 4** | 19.1 img/s | 36 /min (post-restart window) |
| **6 × 3** | 22.7 img/s | ~19 /min (three stable windows) |
| 8 × 2 | 27.2 img/s | 15.4 /min (window included guest stops) |

`systemd/immich-ml.service.d/override.conf` ships **6 workers × 3 intra-op threads**:
the best offline number that fits memory alongside the indexers (8 workers × ~0.9 GiB
each pressed the 12 GiB LXC), and 8×2 measured worst live. Live windows vary ±30% with
asset mix (video length dominates), so treat the table as ordering, not gospel.

Also worth knowing: the PyPI `onnxruntime` 1.31 wheel exposes only
`AzureExecutionProvider` + `CPUExecutionProvider` — **no QSV and no OpenVINO EP** — and
OpenVINO in the LXC sees only the CPU (no GPU plugin). So CLIP/face/OCR run on CPU EP
with `intra_op=3` per worker; there is no iGPU shortcut for inference here, only for the
decode VPP above.
