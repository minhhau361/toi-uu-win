#!/usr/bin/env bash
# =============================================================================
#  vps.sh  -  XFCE Remote Console cho GitHub Codespaces / Debian / Ubuntu
#             (TigerVNC + noVNC + Cloudflare) - cài bằng apt
#             Âm thanh hai chiều (PulseAudio) · tự dùng GPU nếu có (VirtualGL/EGL)
#             Desktop: XFCE thuần (có đủ nút thu nhỏ / phóng to / đóng)
#             Web: giao diện điều khiển + bộ gõ Telex/VNI chạy trên trình duyệt
#
#  Cách dùng:
#     bash vps.sh                 # cài (nếu chưa có) + chạy + in link tunnel
#     bash vps.sh status          # xem trạng thái + link
#     bash vps.sh url             # in link hiện tại
#     bash vps.sh logs            # xem log
#     bash vps.sh gpu             # xem chẩn đoán GPU
#     bash vps.sh restart         # tắt rồi chạy lại mọi thứ (mất cửa sổ đang mở)
#     bash vps.sh stop            # tắt mọi thứ
#     bash vps.sh update-chrome   # cài lại Chrome bản mới nhất
#     bash vps.sh fix-novnc       # tải lại lõi noVNC (khi web báo lỗi core)
#     bash vps.sh reinstall       # cài lại gói hệ thống bằng apt (dữ liệu vẫn giữ)
#
#  Dữ liệu ($HOME của desktop) nằm ở: <thư mục script>/vps/home  -> bền vững.
#
#  Bàn phím: mặc định truyền thẳng chữ từ bộ gõ máy bạn (UniKey…); Telex/VNI trên web là tùy chọn.
#  Mọi ký tự đều gửi dạng Unicode qua
#  chính kênh VNC (không dùng fcitx5/XIM nên không mất dấu, kẹt phím, lệch thứ tự).
# =============================================================================
set -uo pipefail

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
BASE="$(dirname "$SELF")"
ROOT="${VPS_ROOT:-$BASE/vps}"
HOME_DIR="$ROOT/home"
RUN="$ROOT/run"
LOG="$ROOT/logs"
ENV_STAMP="$ROOT/.env.stamp"
GRADLE_VER="8.10.2"   # Gradle tải trực tiếp (bản apt quá cũ, không chạy với Java 21)

DNUM=1
export DISPLAY=":$DNUM"
GEOMETRY="${VPS_GEOMETRY:-1600x900}"
WEB_PORT="${VPS_WEB_PORT:-8080}"
VNC_PORT=5901
NOVNC_VER="1.5.0"
VGL_VER="${VPS_VGL_VER:-3.1.5}"
WM_FIX_VER=3         # tăng số này để ép áp lại cấu hình XFCE thuần + nút cửa sổ

mkdir -p "$ROOT" "$HOME_DIR" "$RUN" "$LOG" "$ROOT/bin"
chmod 700 "$RUN"

# Chọn cổng web còn trống (Colab/Codespaces có thể đã dùng sẵn 8080)
port_busy() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
if pgrep -f -- "$ROOT/server.py" >/dev/null 2>&1 && [ -s "$RUN/web.port" ]; then
  WEB_PORT="$(cat "$RUN/web.port")"
else
  while port_busy "$WEB_PORT"; do WEB_PORT=$((WEB_PORT + 1)); done
fi
echo "$WEB_PORT" > "$RUN/web.port"

# -----------------------------------------------------------------------------
#  Gói hệ thống (apt)
# -----------------------------------------------------------------------------
SUDO=""
if [ "$(id -u)" -ne 0 ]; then SUDO="sudo"; fi

APT_PKGS=(
  # VNC + X11
  tigervnc-standalone-server xclip xauth xinit x11-xserver-utils x11-utils
  x11-xkb-utils xkb-data
  # D-Bus, GTK, icon, theme
  dbus dbus-x11 libglib2.0-bin shared-mime-info desktop-file-utils xdg-utils
  adwaita-icon-theme hicolor-icon-theme gnome-themes-extra librsvg2-common
  # Phông chữ
  fontconfig fonts-dejavu-core fonts-liberation fonts-noto-core fonts-noto-color-emoji
  # Công cụ thường dùng
  procps psmisc curl wget git unzip zip nano htop ca-certificates
  # Java + Maven (Gradle tải riêng bên dưới)
  maven
  # XFCE
  xfce4-session xfwm4 xfce4-panel xfdesktop4 xfce4-terminal thunar
  xfce4-settings xfconf exo-utils xfce4-appfinder xfce4-notifyd
  xfce4-taskmanager tumbler mousepad
)

# Gói tùy chọn: vncconfig (đổi FPS) và âm thanh - thiếu thì desktop vẫn chạy
OPT_PKGS=(tigervnc-tools tigervnc-common pulseaudio pulseaudio-utils libopus0 pavucontrol)

apt_do() { $SUDO env DEBIAN_FRONTEND=noninteractive apt-get "$@"; }

# Chỉ cài gói CÒN THIẾU, không nâng cấp gói đã có (tránh đụng git/curl... có sẵn trong sandbox)
install_packages() {
  local p missing=()
  $SUDO dpkg --configure -a || true
  apt_do update -y || return 1
  for p in "${APT_PKGS[@]}"; do
    dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p")
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    echo "Cài ${#missing[@]} gói: ${missing[*]}"
    apt_do install -y --no-install-recommends --no-upgrade "${missing[@]}" || return 1
  fi
  for p in "${OPT_PKGS[@]}"; do
    dpkg -s "$p" >/dev/null 2>&1 || apt_do install -y --no-install-recommends --no-upgrade "$p" || true
  done
  # JDK: ưu tiên 21, không có thì 17
  if ! command -v javac >/dev/null 2>&1; then
    apt_do install -y --no-install-recommends --no-upgrade openjdk-21-jdk \
      || apt_do install -y --no-install-recommends --no-upgrade openjdk-17-jdk || return 1
  fi
}

env_ready() {
  [ -e "$ENV_STAMP" ] && command -v startxfce4 >/dev/null 2>&1 \
    && { command -v Xvnc >/dev/null 2>&1 || command -v Xtigervnc >/dev/null 2>&1; }
}

# -----------------------------------------------------------------------------
#  0. Giao diện console (màu, spinner, đồng hồ, thanh bước)
# -----------------------------------------------------------------------------
IS_TTY=0; [ -t 1 ] && IS_TTY=1
if [ "$IS_TTY" = 1 ] && [ -z "${NO_COLOR:-}" ]; then
  c_0=$'\e[0m'; c_bold=$'\e[1m'; c_dim=$'\e[2m'
  c_g=$'\e[38;5;78m'; c_y=$'\e[38;5;221m'; c_r=$'\e[38;5;203m'
  c_b=$'\e[38;5;75m'; c_p=$'\e[38;5;208m'
else
  c_0=''; c_bold=''; c_dim=''; c_g=''; c_y=''; c_r=''; c_b=''; c_p=''
fi
ESC=$'\e'
COLS="${COLUMNS:-$(tput cols 2>/dev/null || echo 80)}"
case "$COLS" in ''|*[!0-9]*) COLS=80;; esac
[ "$COLS" -gt 72 ] && COLS=72
[ "$COLS" -lt 40 ] && COLS=40
RULE=""; for ((_i=0; _i<COLS-2; _i++)); do RULE+="━"; done

SPIN_FR=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
CHILD=0
WAITED=0
STEP_N=0
STEP_TOTAL=7

info() { echo "  ${c_b}▸${c_0} $*"; }
ok()   { echo "  ${c_g}✔${c_0} $*"; }
warn() { echo "  ${c_y}⚠${c_0} $*"; }
note() { echo "    ${c_dim}$*${c_0}"; }
die()  { [ "$IS_TTY" = 1 ] && printf '\e[?25h'; echo; echo "  ${c_r}${c_bold}✘ LỖI:${c_0} $*" >&2; exit 1; }

on_int() {
  [ "$CHILD" -gt 0 ] && kill "$CHILD" 2>/dev/null
  [ "$IS_TTY" = 1 ] && printf '\e[?25h\r\e[2K'
  echo; echo "  ${c_y}Đã hủy.${c_0} Chạy lại: bash vps.sh"
  exit 130
}
trap on_int INT TERM
trap '[ "$IS_TTY" = 1 ] && printf "\e[?25h"' EXIT

fmt_time() { printf '%d:%02d' $(($1 / 60)) $(($1 % 60)); }

tail_line() {   # dòng log cuối cùng, đã bỏ mã màu / dòng trống
  tail -c 900 "$1" 2>/dev/null | tr '\r' '\n' | sed -E "s/${ESC}\[[0-9;?]*[A-Za-z]//g" \
    | grep -v '^[[:space:]]*$' | tail -n 1 | cut -c1-$((COLS - 20))
}

spin_draw() {   # nhãn  giây  phụ  khung
  [ "$IS_TTY" = 1 ] || return 0
  local extra="${3:-}" room=$((COLS - 16 - ${#1}))
  [ "$room" -lt 8 ] && extra="" || extra="${extra:0:$room}"
  printf '\r\e[2K  %s%s%s %s  %s[%s]%s %s%s%s' \
    "$c_b" "${SPIN_FR[$(($4 % 10))]}" "$c_0" "$1" "$c_dim" "$(fmt_time "$2")" "$c_0" "$c_dim" "$extra" "$c_0"
}

spin_end() { [ "$IS_TTY" = 1 ] && printf '\r\e[2K\e[?25h'; return 0; }

step() {
  STEP_N=$((STEP_N + 1))
  local i bar=""
  for ((i = 1; i <= STEP_TOTAL; i++)); do
    if [ "$i" -le "$STEP_N" ]; then bar+="●"; else bar+="○"; fi
  done
  echo
  echo "${c_bold}${c_p}  BƯỚC $STEP_N/$STEP_TOTAL${c_0}  ${c_dim}$bar${c_0}  ${c_bold}$1${c_0}"
}

# run_task "nhãn" tên_log lệnh...   -> chạy nền, hiện spinner + đồng hồ + dòng log mới nhất
run_task() {
  local label="$1" name="$2"; shift 2
  local log="$LOG/$name.log" t0=$SECONDS i=0 rc
  : > "$log"
  "$@" >"$log" 2>&1 &
  CHILD=$!
  if [ "$IS_TTY" = 1 ]; then
    printf '\e[?25l'
    while kill -0 "$CHILD" 2>/dev/null; do
      spin_draw "$label" $((SECONDS - t0)) "$(tail_line "$log")" "$i"
      i=$((i + 1)); sleep 0.15
    done
    spin_end
  else
    echo "  … $label (đang chạy, xem $log)"
  fi
  wait "$CHILD"; rc=$?
  CHILD=0
  if [ "$rc" -eq 0 ]; then
    ok "$label ${c_dim}($(fmt_time $((SECONDS - t0))))${c_0}"
    return 0
  fi
  echo "  ${c_r}✘${c_0} $label ${c_r}thất bại${c_0} ${c_dim}($(fmt_time $((SECONDS - t0))))${c_0}"
  echo "  ${c_dim}── 12 dòng log cuối ($log) ──${c_0}"
  tail -n 12 "$log" 2>/dev/null | sed 's/^/    /'
  return 1
}

# wait_for "nhãn" tối_đa_giây "gợi ý" lệnh_kiểm_tra...
wait_for() {
  local label="$1" max="$2" hint="$3"; shift 3
  local t0=$SECONDS i=0 el
  [ -n "$hint" ] && note "$hint"
  if [ "$IS_TTY" = 1 ]; then printf '\e[?25l'; else echo "  … $label"; fi
  while :; do
    if (( i % 5 == 0 )); then "$@" && break; fi
    el=$((SECONDS - t0))
    if (( el >= max )); then spin_end; WAITED=$el; return 1; fi
    spin_draw "$label" "$el" "" "$i"
    i=$((i + 1)); sleep 0.2
  done
  spin_end
  WAITED=$((SECONDS - t0))
  return 0
}

banner() {
  echo
  echo "${c_p}${RULE}${c_0}"
  echo "  ${c_bold}🖥  XFCE Remote Console${c_0}  ${c_dim}· TigerVNC + noVNC + Cloudflare${c_0}"
  echo "  ${c_dim}Dữ liệu lưu bền tại: $HOME_DIR${c_0}"
  echo "${c_p}${RULE}${c_0}"
  if env_ready; then
    echo "  ${c_g}●${c_0} Đã cài sẵn → khởi động khoảng ${c_bold}15–40 giây${c_0}."
  else
    echo "  ${c_y}●${c_0} Lần đầu cài → mất khoảng ${c_bold}3–8 phút${c_0} (apt tải ~1 GB)."
    echo "  ${c_dim}Mỗi bước có đồng hồ [m:ss] + dòng log chạy liên tục.${c_0}"
    echo "  ${c_dim}Đồng hồ còn nhích = script vẫn đang làm việc, bạn cứ để yên.${c_0}"
  fi
}

# -----------------------------------------------------------------------------
#  1. Ghi các file thành phần (luôn ghi đè để cập nhật theo script)
# -----------------------------------------------------------------------------
write_assets() {
  # ---------- Server: web (gzip + cache) + WebSocket->VNC + clipboard + API điều khiển
  cat > "$ROOT/server.py" <<'PY_EOF'
#!/usr/bin/env python3
"""Web server: noVNC tĩnh (gzip+ETag) + WebSocket->TigerVNC + clipboard + điều khiển desktop."""
import array, asyncio, base64, ctypes, gzip, hashlib, json, os, re, shutil, socket, subprocess, sys, time
from collections import deque
import aiohttp
from aiohttp import web, WSMsgType

WEB = os.environ.get("VPS_WEB", ".")
PORT = int(os.environ.get("VPS_PORT", "8080"))
VNC = ("127.0.0.1", int(os.environ.get("VPS_VNC_PORT", "5901")))
DISP = os.environ.get("DISPLAY", ":1")
CHROME = os.environ.get("VPS_CHROME", "google-chrome-stable")
MAX = 32 * 1024 * 1024

TYPES = {
    ".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8",
    ".mjs": "text/javascript; charset=utf-8", ".css": "text/css; charset=utf-8",
    ".json": "application/json; charset=utf-8", ".svg": "image/svg+xml",
    ".png": "image/png", ".jpg": "image/jpeg", ".ico": "image/x-icon", ".woff2": "font/woff2",
}
ZIPPABLE = {".html", ".js", ".mjs", ".css", ".json", ".svg"}
cache = {}
state = {"seq": 0, "type": "none", "mime": "", "data": "", "hash": ""}
cond = None
xlock = None
stats = {"pings": 0, "last": 0}


def xenv():
    return dict(os.environ, DISPLAY=DISP)


def run(cmd, data=None, timeout=6):
    try:
        r = subprocess.run(cmd, input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           env=xenv(), timeout=timeout)
        return r.returncode, r.stdout.decode("utf-8", "ignore")
    except Exception as e:  # noqa
        return 1, str(e)


def spawn(cmd):
    try:
        subprocess.Popen(cmd, env=xenv(), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL, start_new_session=True)
        return True
    except Exception:
        return False


# ----------------------------------------------------------------- bàn phím tiếng Việt
# 67 chữ cái có dấu được gán cố định vào các keycode trống của Xvnc. Trình duyệt chỉ cần
# gửi keysym Unicode qua chính kênh VNC -> không phụ thuộc XIM/fcitx, không lệch thứ tự phím.
VI = "áàảãạăắằẳẵặâấầẩẫậđéèẻẽẹêếềểễệíìỉĩịóòỏõọôốồổỗộơớờởỡợúùủũụưứừửữựýỳỷỹỵ"
CODES = [120, 132, 149, 154, 168, 178, 183, 184, 197, 202, 217, 219, 222, 128, 130, 131, 136,
         138, 140, 142, 147, 148, 150, 151, 152, 153, 155, 156, 157, 159, 161, 162, 164, 165,
         166, 167, 169, 175, 176, 177, 181, 182, 185, 186, 189, 191, 192, 193, 195, 196, 199,
         201, 209, 210, 211, 212, 214, 216, 220, 221, 224, 225, 226, 227, 228, 229, 231, 234,
         236, 237, 238, 239, 240, 241, 242, 243, 244, 245]
km = {"ok": 0.0}


def keymap_ok():
    rc, out = run(["xmodmap", "-pke"], timeout=4)
    return rc == 0 and ("ecircumflexacute" in out or "U1EBF" in out)


def ensure_keymap(force=False):
    now = time.time()
    if not force and now - km["ok"] < 10:
        return True
    if not force and keymap_ok():
        km["ok"] = now
        return True
    args = ["xmodmap"]
    for i, ch in enumerate(VI):
        lo, up = "U%04X" % ord(ch), "U%04X" % ord(ch.upper())
        args += ["-e", "keycode %d = %s %s %s %s" % (CODES[i], lo, up, lo, up)]
    rc, _ = run(args, timeout=10)
    km["ok"] = now if rc == 0 else 0.0
    return rc == 0


async def keymap_task():
    while True:
        try:
            await asyncio.to_thread(ensure_keymap)
        except Exception as e:  # noqa
            print("keymap:", e, file=sys.stderr, flush=True)
        await asyncio.sleep(12)


async def api_keymap(request):
    ok = await asyncio.to_thread(ensure_keymap, request.query.get("force") == "1")
    return web.json_response({"ok": ok})


# ----------------------------------------------------------------- độ phân giải / panel / ứng dụng
def xr_info():
    rc, out = run(["xrandr", "--query"], timeout=4)
    if rc != 0:
        return None
    m = re.search(r"^(\S+)\s+connected.*?(\d+)x(\d+)\+0\+0", out, re.M)
    name = m.group(1) if m else "VNC-0"
    w, h = (int(m.group(2)), int(m.group(3))) if m else (0, 0)
    if not m:
        m2 = re.search(r"current (\d+) x (\d+)", out)
        if m2:
            w, h = int(m2.group(1)), int(m2.group(2))
    return {"output": name, "width": w, "height": h, "raw": out}


custom_modes = set()


def drop_modes(out, keep=None):
    for m in list(custom_modes):
        if m == keep:
            continue
        run(["xrandr", "--delmode", out, m])
        run(["xrandr", "--rmmode", m])
        custom_modes.discard(m)


def set_res(w, h):
    w = max(640, min(3840, w // 2 * 2))
    h = max(480, min(2160, h // 2 * 2))
    info = xr_info()
    if not info:
        return None
    out = info["output"]
    if re.search(r"^\s+%dx%d\s" % (w, h), info["raw"], re.M):
        run(["xrandr", "--output", out, "--mode", "%dx%d" % (w, h)])
        drop_modes(out)
    else:
        hs = w + (w * 6 // 100) // 8 * 8
        he = hs + (w * 10 // 100) // 8 * 8
        ht = he + (w * 16 // 100) // 8 * 8
        vs, ve, vt = h + 3, h + 8, h + 34
        name = "%dx%d_vps" % (w, h)
        clk = "%.2f" % (ht * vt * 60 / 1e6)
        run(["xrandr", "--newmode", name, clk, str(w), str(hs), str(he), str(ht),
             str(h), str(vs), str(ve), str(vt), "-hsync", "+vsync"])
        run(["xrandr", "--addmode", out, name])
        run(["xrandr", "--output", out, "--mode", name])
        custom_modes.add(name)
        drop_modes(out, keep=name)
    return xr_info()


def perf_set(fps):
    fps = max(5, min(120, int(fps)))
    for exe in ("vncconfig", "tigervncconfig"):
        rc, _ = run([exe, "-set", "FrameRate=%d" % fps], timeout=5)
        if rc == 0:
            return True
    return False


def perf_get():
    for exe in ("vncconfig", "tigervncconfig"):
        rc, out = run([exe, "-get", "FrameRate"], timeout=5)
        m = re.search(r"(\d+)", out or "")
        if rc == 0 and m:
            return int(m.group(1))
    return None


async def api_perf(request):
    if request.method == "POST":
        try:
            j = await request.json()
            ok = await asyncio.to_thread(perf_set, int(j["fps"]))
        except Exception:
            return web.json_response({"ok": False}, status=400)
        return web.json_response({"ok": ok})
    fps = await asyncio.to_thread(perf_get)
    return web.json_response({"ok": fps is not None, "fps": fps})


async def api_display(request):
    if request.method == "POST":
        try:
            j = await request.json()
            w, h = int(j["width"]), int(j["height"])
        except Exception:
            return web.json_response({"ok": False}, status=400)
        info = await asyncio.to_thread(set_res, w, h)
    else:
        info = await asyncio.to_thread(xr_info)
    if not info:
        return web.json_response({"ok": False}, status=500)
    return web.json_response({"ok": True, "width": info["width"], "height": info["height"]})


def panel_ids():
    rc, out = run(["xfconf-query", "-c", "xfce4-panel", "-p", "/panels"], timeout=4)
    ids = [int(x) for x in re.findall(r"^\d+$", out, re.M)] if rc == 0 else []
    return ids or [1]


def panel_get():
    for i in panel_ids():
        rc, out = run(["xfconf-query", "-c", "xfce4-panel", "-p", "/panels/panel-%d/autohide-behavior" % i], timeout=4)
        if not (rc == 0 and out.strip() == "2"):
            return False
    return True


def panel_set(hidden):
    for i in panel_ids():
        run(["xfconf-query", "-c", "xfce4-panel", "-p", "/panels/panel-%d/autohide-behavior" % i,
             "-n", "-t", "int", "-s", "2" if hidden else "0"], timeout=4)
    return panel_get()


async def api_panel(request):
    if request.method == "POST":
        try:
            j = await request.json()
            hidden = await asyncio.to_thread(panel_set, bool(j.get("hidden")))
        except Exception:
            return web.json_response({"ok": False}, status=400)
    else:
        hidden = await asyncio.to_thread(panel_get)
    return web.json_response({"ok": True, "hidden": hidden})


APPS = {
    "terminal": ["xfce4-terminal"],
    "chrome": [CHROME],
    "files": ["thunar"],
    "editor": ["mousepad"],
    "monitor": ["xfce4-terminal", "-e", "htop"],
    "taskmgr": ["xfce4-taskmanager"],
    "settings": ["xfce4-settings-manager"],
    "mixer": ["pavucontrol"],
}
GPURUN = os.environ.get("VPS_GPURUN", "")


async def api_launch(request):
    try:
        j = await request.json()
        cmd = APPS[j.get("app")]
    except Exception:
        return web.json_response({"ok": False}, status=400)
    if not shutil.which(cmd[0]):
        return web.json_response({"ok": False})
    if GPURUN and cmd[0] != CHROME:                 # wrapper Chrome đã tự gọi gpurun
        cmd = [GPURUN] + cmd
    return web.json_response({"ok": await asyncio.to_thread(spawn, cmd)})


def restart_session():
    for p in ("xfce4-panel", "xfwm4", "xfdesktop", "xfce4-session"):
        run(["pkill", "-f", p], timeout=3)
    time.sleep(1.5)
    spawn([os.environ.get("VPS_DESKTOP", "startxfce4")])
    time.sleep(3)
    km["ok"] = 0.0


async def api_session_restart(request):
    asyncio.create_task(asyncio.to_thread(restart_session))
    return web.json_response({"ok": True})


# ----------------------------------------------------------------- clipboard
def _xclip(args, data=None, capture=True):
    try:
        r = subprocess.run(["xclip", "-selection", "clipboard"] + args, input=data,
                           stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, env=xenv(), timeout=4)
    except Exception:
        return None
    if r.returncode != 0:
        return None
    return r.stdout if capture else b""


def read_x():
    t = _xclip(["-o", "-t", "TARGETS"])
    if not t:
        return None
    targets = t.decode("utf-8", "ignore").split()
    if "image/png" in targets:
        d = _xclip(["-o", "-t", "image/png"])
        if d:
            return "image", d
    for tgt in ("UTF8_STRING", "text/plain;charset=utf-8", "STRING", "text/plain"):
        if tgt in targets:
            d = _xclip(["-o", "-t", tgt])
            if d:
                return "text", d
    return None


async def watcher():
    while True:
        await asyncio.sleep(0.4)
        try:
            async with xlock:
                r = await asyncio.to_thread(read_x)
                if not r:
                    continue
                kind, data = r
                if len(data) > MAX:
                    continue
                h = kind[0] + ":" + hashlib.sha1(data).hexdigest()
                async with cond:
                    if h == state["hash"]:
                        continue
                    state.update(seq=state["seq"] + 1, type=kind, hash=h,
                                 mime="image/png" if kind == "image" else "text/plain",
                                 data=base64.b64encode(data).decode() if kind == "image"
                                 else data.decode("utf-8", "replace"))
                    cond.notify_all()
        except Exception as e:  # noqa
            print("watcher:", e, file=sys.stderr, flush=True)


async def api_poll(request):
    try:
        seq = int(request.query.get("seq", "-1"))
    except ValueError:
        seq = -1
    if seq < 0 or seq > state["seq"]:
        return web.json_response({"seq": state["seq"], "type": "none"})
    async with cond:
        if state["seq"] == seq:
            try:
                await asyncio.wait_for(cond.wait_for(lambda: state["seq"] != seq), 25)
            except asyncio.TimeoutError:
                return web.json_response({"seq": state["seq"], "type": "none"})
        return web.json_response({k: state[k] for k in ("seq", "type", "mime", "data")})


async def api_set(request):
    try:
        j = await request.json()
    except Exception:
        return web.json_response({"ok": False}, status=400)
    kind = j.get("type")
    if kind == "text":
        data, args = str(j.get("data", "")).encode("utf-8"), ["-i", "-t", "UTF8_STRING"]
    elif kind == "image":
        try:
            data = base64.b64decode(j.get("data", ""))
        except Exception:
            return web.json_response({"ok": False}, status=400)
        args = ["-i", "-t", "image/png"]
    else:
        return web.json_response({"ok": False}, status=400)
    if not data or len(data) > MAX:
        return web.json_response({"ok": False}, status=400)
    h = kind[0] + ":" + hashlib.sha1(data).hexdigest()
    async with xlock:
        res = await asyncio.to_thread(_xclip, args, data, False)
        if res is None:
            return web.json_response({"ok": False}, status=500)
        async with cond:
            state["hash"] = h
    return web.json_response({"ok": True})


# ----------------------------------------------------------------- âm thanh hai chiều (PulseAudio <-> trình duyệt)
# Loa : parec (monitor của sink vps_speaker) -> Opus 48 kHz stereo (hoặc PCM 24 kHz mono) -> WebSocket
# Micro: WebSocket PCM 16 kHz mono -> pacat -> sink vps_mic_sink -> source "vps_mic" cho ứng dụng desktop
AU_RATE, AU_FRAME = 48000, 960                 # 20 ms
AU_BYTES = AU_FRAME * 2 * 2
au_clients = {}                                # asyncio.Queue -> codec
au_task = None
mic_lock = None


class Opus:
    """Bộ mã hóa tối giản gọi thẳng libopus qua ctypes."""

    def __init__(self, bitrate=96000):
        self.lib = lib = ctypes.CDLL("libopus.so.0")
        lib.opus_encoder_create.restype = ctypes.c_void_p
        lib.opus_encoder_create.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.POINTER(ctypes.c_int)]
        lib.opus_encode.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_int32]
        lib.opus_encoder_destroy.argtypes = [ctypes.c_void_p]
        err = ctypes.c_int(0)
        self.enc = lib.opus_encoder_create(AU_RATE, 2, 2049, ctypes.byref(err))       # 2049 = APPLICATION_AUDIO
        if err.value != 0 or not self.enc:
            raise OSError("opus_encoder_create: %d" % err.value)
        # hàm biến tham số: chỉ khai báo kiểu cho đối tượng, 4002 = OPUS_SET_BITRATE
        lib.opus_encoder_ctl(ctypes.c_void_p(self.enc), ctypes.c_int(4002), ctypes.c_int(bitrate))
        self.out = ctypes.create_string_buffer(4000)

    def encode(self, pcm):
        n = self.lib.opus_encode(self.enc, pcm, AU_FRAME, self.out, len(self.out))
        return self.out.raw[:n] if n > 0 else None

    def close(self):
        if self.enc:
            self.lib.opus_encoder_destroy(self.enc)
            self.enc = None


def has_opus():
    try:
        Opus().close()
        return True
    except (OSError, AttributeError):
        return False


def pcm_low(pcm):
    """s16le 48 kHz stereo -> s16le 24 kHz mono (dự phòng khi trình duyệt không giải mã được Opus)."""
    a = array.array("h", pcm)
    return array.array("h", [(w + x + y + z) >> 2 for w, x, y, z in zip(a[0::4], a[1::4], a[2::4], a[3::4])]).tobytes()


def pulse_ok():
    return run(["pactl", "info"], timeout=4)[0] == 0


def push(q, item):
    if q.full():                               # máy khách chậm: bỏ khung cũ nhất để không trễ dồn
        q.get_nowait()
    q.put_nowait(item)


async def audio_capture():
    """Một tiến trình parec dùng chung cho mọi máy khách; tự dừng khi không còn ai nghe."""
    proc, enc = None, None
    try:
        proc = await asyncio.create_subprocess_exec(
            "parec", "--raw", "--format=s16le", "--rate=48000", "--channels=2", "--latency-msec=20",
            "--device=vps_speaker.monitor", stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
            env=xenv())
        enc = Opus() if "opus" in au_clients.values() else None
        while au_clients:
            pcm = await proc.stdout.readexactly(AU_BYTES)
            if not pcm.strip(b"\0"):           # im lặng tuyệt đối: không tốn băng thông
                continue
            frames = {}
            for q, codec in list(au_clients.items()):
                if codec not in frames:
                    if codec == "opus":
                        enc = enc or Opus()
                        frames[codec] = enc.encode(pcm)
                    else:
                        frames[codec] = pcm_low(pcm)
                if frames[codec]:
                    push(q, frames[codec])
    except Exception as e:  # noqa
        print("audio:", type(e).__name__, e, file=sys.stderr, flush=True)
    finally:
        if enc:
            enc.close()
        if proc and proc.returncode is None:
            proc.kill()
            await proc.wait()
        for q in list(au_clients):             # báo các kết nối đóng lại để trình duyệt nối lại
            push(q, None)
        au_clients.clear()


async def ws_audio_out(request):
    global au_task
    ws = web.WebSocketResponse(heartbeat=20, compress=False)
    await ws.prepare(request)
    if not await asyncio.to_thread(pulse_ok):
        await ws.close(code=4001)
        return ws
    codec = "opus" if request.query.get("codec") == "opus" and has_opus() else "pcm"
    await ws.send_str(json.dumps({"codec": codec}))
    q = asyncio.Queue(maxsize=15)              # tối đa 300 ms chờ gửi
    au_clients[q] = codec
    if au_task is None or au_task.done():
        au_task = asyncio.create_task(audio_capture())

    async def pump():
        try:
            while True:
                d = await q.get()
                if d is None:
                    break
                await ws.send_bytes(d)
        except Exception:
            pass
        await ws.close()

    task = asyncio.create_task(pump())
    try:
        async for _ in ws:
            pass
    finally:
        task.cancel()
        au_clients.pop(q, None)
    return ws


async def ws_audio_in(request):
    ws = web.WebSocketResponse(heartbeat=20, compress=False, max_msg_size=65536)
    await ws.prepare(request)
    if not await asyncio.to_thread(pulse_ok):
        await ws.close(code=4001)
        return ws
    if mic_lock.locked():                      # chỉ nhận một micro cùng lúc
        await ws.close(code=1013)
        return ws
    async with mic_lock:
        proc = None
        try:
            proc = await asyncio.create_subprocess_exec(
                "pacat", "--playback", "--raw", "--format=s16le", "--rate=16000", "--channels=1",
                "--latency-msec=60", "--device=vps_mic_sink", stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL, env=xenv())
            async for m in ws:
                if m.type != WSMsgType.BINARY:
                    continue
                if proc.returncode is not None:
                    break
                if proc.stdin.transport.get_write_buffer_size() < 16000:   # quá 0,5 giây thì bỏ bớt
                    proc.stdin.write(m.data)
        except Exception as e:  # noqa
            print("mic:", type(e).__name__, e, file=sys.stderr, flush=True)
        finally:
            if proc and proc.returncode is None:
                proc.kill()
                await proc.wait()
            await ws.close()
    return ws


async def api_system(request):
    gpu = {}
    try:
        with open(os.path.join(os.environ.get("VPS_RUN", "."), "gpu.json"), encoding="utf-8") as f:
            gpu = json.load(f)
    except (OSError, ValueError):
        pass
    ok = await asyncio.to_thread(pulse_ok)
    return web.json_response({"gpu": gpu, "audio": {"ok": ok, "opus": has_opus()}}, headers=NOSTORE)


# ----------------------------------------------------------------- tiện ích
async def api_ping(request):
    return web.Response(status=204, headers={"Cache-Control": "no-store"})


async def api_health(request):
    stats["pings"] += 1
    stats["last"] = int(time.time() * 1000)
    core = os.path.isfile(os.path.join(WEB, "core", "rfb.js"))
    return web.json_response({"core": core, "totalPings": stats["pings"]},
                             headers={"Cache-Control": "no-store"})


# ----------------------------------------------------------------- ping giữ hoạt động từ bên ngoài
# Dịch vụ ngoài (UptimeRobot, cron-job.org, curl...) gọi GET các API bên dưới qua link Cloudflare Tunnel.
# Request nào đi qua tunnel (có CF-Connecting-IP) mà KHÔNG phải của chính giao diện web hay của server
# tự kiểm tra thì được tính là "ping từ bên ngoài".
START = time.time()
LOG_DIR = os.environ.get("VPS_LOG", "")
CHECK_EVERY = 10          # giây giữa hai lần server tự kiểm tra API
EXT_WINDOW = 360          # giây: còn thấy ping ngoài trong khoảng này = "đang hoạt động"
PINGABLE = ("/api/keepalive", "/api/health", "/api/ping", "/api/display", "/api/perf", "/api/panel")
NOSTORE = {"Cache-Control": "no-store"}
xping = {"total": 0, "last": 0.0, "path": "", "ua": "", "cc": "", "ts": deque(maxlen=120)}
tabping = {"last": 0.0}
mon = {"t": 0.0, "n": 0, "web": [], "x": False, "tunnel": {"url": "", "ok": None, "ms": 0, "code": 0}}
TUN_RE = re.compile(rb"https://(?!api\.)[a-z0-9-]+\.trycloudflare\.com")


@web.middleware
async def track(request, handler):
    p = request.path
    if p in PINGABLE and request.method in ("GET", "HEAD"):
        h, now = request.headers, time.time()
        src = h.get("X-VPS-Src")
        if src == "ui":                      # tab trình duyệt của chính giao diện này
            if p in ("/api/ping", "/api/health"):
                tabping["last"] = now
        elif (src != "self" and h.get("CF-Connecting-IP")
              and h.get("Sec-Fetch-Site") != "same-origin" and h.get("Sec-Fetch-Mode") != "navigate"):
            xping["total"] += 1
            xping["last"], xping["path"] = now, p
            xping["ua"] = h.get("User-Agent", "")[:80]
            xping["cc"] = h.get("CF-IPCountry", "")[:3]
            xping["ts"].append(now)
    return await handler(request)


def tunnel_url():
    if not LOG_DIR:
        return ""
    try:
        with open(os.path.join(LOG_DIR, "cloudflared.log"), "rb") as f:
            m = TUN_RE.search(f.read(262144))
        return m.group(0).decode() if m else ""
    except OSError:
        return ""


async def probe(sess, base, path):
    t = time.perf_counter()
    try:
        async with sess.get(base + path, headers={"X-VPS-Src": "self"}, allow_redirects=False) as r:
            await r.read()
            return {"p": path, "ok": r.status < 400, "code": r.status,
                    "ms": round((time.perf_counter() - t) * 1000)}
    except Exception as e:  # noqa
        return {"p": path, "ok": False, "code": 0, "err": type(e).__name__,
                "ms": round((time.perf_counter() - t) * 1000)}


async def monitor_task():
    """Mỗi CHECK_EVERY giây: gọi thử toàn bộ API (nội bộ + qua link công khai) và ghi lại kết quả."""
    timeout = aiohttp.ClientTimeout(total=8)
    async with aiohttp.ClientSession(timeout=timeout, headers={"User-Agent": "vps-selfcheck"}) as sess:
        while True:
            t0 = time.time()
            try:
                local = "http://127.0.0.1:%d" % PORT
                res = await asyncio.gather(*(probe(sess, local, p) for p in PINGABLE))
                x_ok = (await asyncio.to_thread(run, ["xset", "q"], None, 4))[0] == 0
                url = await asyncio.to_thread(tunnel_url)
                tun = {"url": url, "ok": None, "ms": 0, "code": 0}
                if url:
                    r = await probe(sess, url, "/api/keepalive")
                    tun.update(ok=r["ok"], ms=r["ms"], code=r["code"])
                mon.update(t=t0, n=mon["n"] + 1, web=list(res), x=x_ok, tunnel=tun)
            except Exception as e:  # noqa
                print("monitor:", e, file=sys.stderr, flush=True)
            await asyncio.sleep(max(1.0, CHECK_EVERY - (time.time() - t0)))


def ext_view(now):
    ts = list(xping["ts"])
    gaps = sorted(b - a for a, b in zip(ts, ts[1:]) if b > a)
    iv = gaps[len(gaps) // 2] if len(gaps) >= 2 else 0
    since = (now - xping["last"]) if xping["last"] else None
    return {"state": "none" if since is None else ("active" if since <= EXT_WINDOW else "stale"),
            "total": xping["total"], "since": since, "window": EXT_WINDOW,
            "recent": sum(1 for x in ts if now - x <= 600), "interval": round(iv),
            "path": xping["path"], "ua": xping["ua"], "cc": xping["cc"],
            "tracking": int(now - START)}


async def api_keepalive(request):
    return web.json_response({"ok": True, "ts": int(time.time() * 1000),
                              "uptime": int(time.time() - START)}, headers=NOSTORE)


async def api_monitor(request):
    now = time.time()
    return web.json_response({
        "ready": mon["n"] > 0, "every": CHECK_EVERY, "n": mon["n"],
        "age": round(now - mon["t"], 1) if mon["t"] else None,
        "web": mon["web"], "x": mon["x"], "tunnel": mon["tunnel"], "public": mon["tunnel"]["url"],
        "ext": ext_view(now),
        "tab": {"since": (now - tabping["last"]) if tabping["last"] else None},
    }, headers=NOSTORE)


async def ws_proxy(request):
    ws = web.WebSocketResponse(protocols=("binary",), max_msg_size=0, heartbeat=20, compress=False)
    await ws.prepare(request)
    try:
        reader, writer = await asyncio.open_connection(*VNC)
    except Exception:
        await ws.close(code=1011)
        return ws
    sock = writer.get_extra_info("socket")
    if sock is not None:
        try:
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except OSError:
            pass

    async def pump():
        try:
            while True:
                d = await reader.read(262144)
                if not d:
                    break
                await ws.send_bytes(d)
        except Exception:
            pass
        finally:
            await ws.close()

    task = asyncio.create_task(pump())
    try:
        async for m in ws:
            if m.type == WSMsgType.BINARY:
                writer.write(m.data)
                await writer.drain()
            elif m.type in (WSMsgType.ERROR, WSMsgType.CLOSE):
                break
    except Exception:
        pass
    finally:
        task.cancel()
        writer.close()
    return ws


def load_static(rel):
    root = os.path.realpath(WEB)
    full = os.path.realpath(os.path.join(root, rel))
    if full != root and not full.startswith(root + os.sep):
        return None
    ext = os.path.splitext(full)[1].lower()
    ctype = TYPES.get(ext)
    if not ctype or not os.path.isfile(full):
        return None
    st = os.stat(full)
    hit = cache.get(full)
    if hit and hit["m"] == st.st_mtime_ns:
        return hit
    with open(full, "rb") as f:
        raw = f.read()
    gz = gzip.compress(raw, 6) if ext in ZIPPABLE and len(raw) > 600 else None
    e = {"m": st.st_mtime_ns, "raw": raw, "gz": gz, "type": ctype,
         "etag": '"%x-%x"' % (st.st_mtime_ns, st.st_size), "html": ext == ".html"}
    cache[full] = e
    return e


async def static(request):
    rel = request.match_info.get("p") or "index.html"
    e = await asyncio.to_thread(load_static, rel)
    if not e:
        raise web.HTTPNotFound()
    base = {"ETag": e["etag"], "Cache-Control": "no-cache" if e["html"] else "public, max-age=3600"}
    if request.headers.get("If-None-Match") == e["etag"]:
        return web.Response(status=304, headers=base)
    headers = dict(base, **{"Content-Type": e["type"], "Vary": "Accept-Encoding"})
    body = e["raw"]
    if e["gz"] and "gzip" in request.headers.get("Accept-Encoding", ""):
        body, headers["Content-Encoding"] = e["gz"], "gzip"
    return web.Response(body=body, headers=headers)


async def on_start(app):
    global cond, xlock, mic_lock
    cond, xlock, mic_lock = asyncio.Condition(), asyncio.Lock(), asyncio.Lock()
    app["watcher"] = asyncio.create_task(watcher())
    app["keymap"] = asyncio.create_task(keymap_task())
    app["monitor"] = asyncio.create_task(monitor_task())


def main():
    app = web.Application(client_max_size=80 * 1024 * 1024, middlewares=[track])
    r = app.router
    r.add_get("/websockify", ws_proxy)
    r.add_get("/audio/out", ws_audio_out)
    r.add_get("/audio/in", ws_audio_in)
    r.add_get("/api/system", api_system)
    r.add_get("/api/ping", api_ping)
    r.add_get("/api/health", api_health)
    r.add_get("/api/keepalive", api_keepalive)
    r.add_get("/api/monitor", api_monitor)
    r.add_get("/api/clip/poll", api_poll)
    r.add_post("/api/clip", api_set)
    r.add_post("/api/keymap", api_keymap)
    r.add_get("/api/perf", api_perf)
    r.add_post("/api/perf", api_perf)
    r.add_get("/api/display", api_display)
    r.add_post("/api/display", api_display)
    r.add_get("/api/panel", api_panel)
    r.add_post("/api/panel", api_panel)
    r.add_post("/api/launch", api_launch)
    r.add_post("/api/session/restart", api_session_restart)
    r.add_get("/", static)
    r.add_get("/{p:.+}", static)
    app.on_startup.append(on_start)
    web.run_app(app, host="127.0.0.1", port=PORT, print=None, access_log=None)


if __name__ == "__main__":
    main()
PY_EOF

  # ---------- Giao diện web (lõi noVNC + UI điều khiển)
  mkdir -p "$ROOT/noVNC"
  cat > "$ROOT/noVNC/index.html" <<'HTML_EOF'
<!doctype html>
<html lang="vi">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="theme-color" content="#151619">
<title>XFCE Remote Console</title>
<link rel="modulepreload" href="./core/rfb.js">
<style>
:root{--accent:#4c8dff;--on-accent:#fff;--bg:#0c0d0f;--surface:21,22,25;--solid:#151619;--raise:#1d1f23;--hover:#26282d;--line:#2c2f35;--line2:#3a3e46;
 --txt:#e7e8ea;--mut:#969ba5;--ok:#3fbf7f;--warn:#e2a93b;--bad:#e5636b;--alpha:.96;--btn:42px;--ico:19px;
 --fs:system-ui,-apple-system,"Segoe UI",Roboto,"Noto Sans",sans-serif;--fm:ui-monospace,"JetBrains Mono",SFMono-Regular,Consolas,monospace;color-scheme:dark}
:root[data-theme=light]{--bg:#e9eaec;--surface:252,252,253;--solid:#fcfcfd;--raise:#f1f2f4;--hover:#e6e8eb;--line:#dcdee2;--line2:#c3c7ce;
 --txt:#1b1d21;--mut:#5f6570;--ok:#17855a;--warn:#9a6a08;--bad:#c23a43;color-scheme:light}
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
html,body{margin:0;height:100%;overflow:hidden;background:#000;color:var(--txt);font:13px/1.45 var(--fs)}
button,input,textarea,select{font:inherit;color:inherit}button{cursor:pointer}[hidden]{display:none!important}
:focus-visible{outline:2px solid var(--accent);outline-offset:2px}
svg.i{width:16px;height:16px;fill:none;stroke:currentColor;stroke-width:1.75;stroke-linecap:round;stroke-linejoin:round;flex:none}
#stage{position:fixed;inset:0;background:#000}
#stage>div{background:#000!important}

/* ---------- thanh công cụ (dock) ---------- */
#dock{position:fixed;z-index:50;display:flex;gap:2px;padding:6px;background:rgba(var(--surface),var(--alpha));border:1px solid var(--line);border-radius:14px;
 box-shadow:0 8px 28px rgba(0,0,0,.35);user-select:none;scrollbar-width:none;overflow:auto;transition:transform .22s cubic-bezier(.2,.8,.2,1),opacity .18s,visibility .22s}
#dock::-webkit-scrollbar{display:none}
#dock{visibility:hidden;opacity:0}
body.dock-open[data-side] #dock{visibility:visible;opacity:1;transform:none}
body[data-side=right] #dock,body[data-side=left] #dock{flex-direction:column;top:50%;translate:0 -50%;max-height:calc(100% - 16px)}
body[data-side=top] #dock,body[data-side=bottom] #dock{flex-direction:row;left:50%;translate:-50% 0;max-width:calc(100% - 16px)}
body[data-side=right] #dock{right:10px;transform:translateX(calc(100% + 16px))}
body[data-side=left] #dock{left:10px;transform:translateX(calc(-100% - 16px))}
body[data-side=top] #dock{top:10px;transform:translateY(calc(-100% - 16px))}
body[data-side=bottom] #dock{bottom:10px;transform:translateY(calc(100% + 16px))}
body[data-style=edge][data-side=right] #dock{right:0;top:0;translate:none;height:100%;max-height:none;border-radius:0;border-width:0 0 0 1px;justify-content:safe center}
body[data-style=edge][data-side=left] #dock{left:0;top:0;translate:none;height:100%;max-height:none;border-radius:0;border-width:0 1px 0 0;justify-content:safe center}
body[data-style=edge][data-side=top] #dock{top:0;left:0;translate:none;width:100%;max-width:none;border-radius:0;border-width:0 0 1px;justify-content:safe center}
body[data-style=edge][data-side=bottom] #dock{bottom:0;left:0;translate:none;width:100%;max-width:none;border-radius:0;border-width:1px 0 0;justify-content:safe center}
.db{flex:none;position:relative;min-width:var(--btn);height:var(--btn);padding:0 4px;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:2px;
 border:0;border-radius:9px;background:transparent;color:var(--mut);transition:background .12s,color .12s}
.db svg.i{width:var(--ico);height:var(--ico)}
.db span{display:none;font-size:10px;line-height:1.1;white-space:nowrap}
body.labels .db{min-width:calc(var(--btn) + 18px);height:calc(var(--btn) + 8px)}
body.labels .db span{display:block}
.db:hover{background:var(--hover);color:var(--txt)}
.db.on{background:color-mix(in srgb,var(--accent) 18%,transparent);color:var(--accent)}
.sep{flex:none;align-self:stretch;background:var(--line)}
body[data-side=right] .sep,body[data-side=left] .sep{height:1px;margin:4px 6px}
body[data-side=top] .sep,body[data-side=bottom] .sep{width:1px;margin:6px 4px}
#dockTools{display:contents}
.dot{width:8px;height:8px;border-radius:50%;background:var(--warn)}
.ok .dot,.dot.ok{background:var(--ok)}.bad .dot,.dot.bad{background:var(--bad)}
#bStat b{font:600 10px var(--fm);color:var(--mut)}

/* ---------- tay kéo ---------- */
#handle{position:fixed;z-index:49;display:flex;align-items:center;justify-content:center;gap:4px;padding:0;border:1px solid var(--line2);background:rgba(var(--surface),.9);color:var(--mut);
 opacity:var(--hop,.75);touch-action:none;transition:opacity .15s}
#handle:hover{opacity:1;color:var(--txt)}
body.dock-open #handle{display:none}
body[data-side=right] #handle,body[data-side=left] #handle{width:16px;height:64px;flex-direction:column;top:calc(var(--pos,.5)*(100% - 64px))}
body[data-side=top] #handle,body[data-side=bottom] #handle{height:16px;width:64px;left:calc(var(--pos,.5)*(100% - 64px))}
body[data-side=right] #handle{right:0;border-right:0;border-radius:8px 0 0 8px}
body[data-side=left] #handle{left:0;border-left:0;border-radius:0 8px 8px 0}
body[data-side=top] #handle{top:0;border-top:0;border-radius:0 0 8px 8px}
body[data-side=bottom] #handle{bottom:0;border-bottom:0;border-radius:8px 8px 0 0}
#handle .dot{width:5px;height:5px}
#handle svg.i{width:12px;height:12px}
body[data-side=left] #handle svg.i{transform:rotate(180deg)}
body[data-side=top] #handle svg.i{transform:rotate(-90deg)}
body[data-side=bottom] #handle svg.i{transform:rotate(90deg)}

/* ---------- bảng cài đặt ---------- */
#drawer{position:fixed;z-index:45;width:372px;max-width:calc(100% - 24px);max-height:calc(100% - 20px);display:flex;flex-direction:column;
 background:rgba(var(--surface),var(--alpha));border:1px solid var(--line);border-radius:14px;box-shadow:0 18px 50px rgba(0,0,0,.42);
 visibility:hidden;opacity:0;transition:opacity .16s,transform .2s cubic-bezier(.2,.8,.2,1),visibility .2s}
#drawer.on{visibility:visible;opacity:1;transform:none}
body[data-side=right] #drawer{right:calc(var(--dw,56px) + 8px);top:50%;translate:0 -50%;transform:translateX(12px)}
body[data-side=left] #drawer{left:calc(var(--dw,56px) + 8px);top:50%;translate:0 -50%;transform:translateX(-12px)}
body[data-side=top] #drawer{top:calc(var(--dh,56px) + 8px);left:50%;translate:-50% 0;max-height:calc(100% - var(--dh,56px) - 18px);transform:translateY(-12px)}
body[data-side=bottom] #drawer{bottom:calc(var(--dh,56px) + 8px);left:50%;translate:-50% 0;max-height:calc(100% - var(--dh,56px) - 18px);transform:translateY(12px)}
body[data-side] #drawer.on{transform:none}
.ph{display:flex;align-items:center;justify-content:space-between;padding:12px 12px 12px 16px;border-bottom:1px solid var(--line)}
.ph h2{margin:0;font-size:14px;font-weight:600}
.x{width:28px;height:28px;display:grid;place-items:center;border:0;border-radius:7px;background:transparent;color:var(--mut)}.x:hover{background:var(--hover);color:var(--txt)}
.body{overflow:auto;overscroll-behavior:contain;padding:4px 16px 16px;scrollbar-width:thin;scrollbar-color:var(--line2) transparent}
.pf{display:flex;gap:12px;justify-content:space-between;padding:9px 16px;border-top:1px solid var(--line);color:var(--mut);font-size:11.5px}
.pf .st{display:flex;align-items:center;gap:7px;min-width:0}
.mono{font:11.5px var(--fm);color:var(--mut)}
.lat.ok{color:var(--ok)}.lat.warn{color:var(--warn)}.lat.bad{color:var(--bad)}
.panel{display:none}.panel.on{display:block}
.blk{padding:14px 0;border-bottom:1px solid var(--line)}.blk:last-child{border-bottom:0;padding-bottom:0}
.lab{display:block;margin:0 0 8px;font-size:12px;font-weight:600}
.lab em{font-style:normal;font-weight:400;color:var(--mut);margin-left:6px}
.hint{margin-top:7px;font-size:11.5px;color:var(--mut)}.hint.bad{color:var(--bad)}.hint.ok{color:var(--ok)}
.opt{display:flex;width:100%;text-align:left;gap:10px;align-items:flex-start;padding:8px 10px;border:1px solid transparent;border-radius:9px;background:transparent}
.opt:hover{background:var(--raise)}
.opt.on{background:var(--raise);border-color:var(--line2)}
.opt .r{flex:none;width:14px;height:14px;margin-top:2px;border-radius:50%;border:1.5px solid var(--line2)}
.opt.on .r{border:4px solid var(--accent);background:#fff}
.opt b{display:block;font-size:12.5px;font-weight:550}.opt small{display:block;color:var(--mut);font-size:11.5px}
.grid{display:grid;gap:6px}.g2{grid-template-columns:1fr 1fr}.g3{grid-template-columns:repeat(3,1fr)}
.chip{min-width:0;padding:8px 6px;border-radius:9px;background:var(--raise);border:1px solid var(--line);text-align:center;font-size:12px;transition:border-color .12s,background .12s}
.chip:hover{background:var(--hover)}
.chip.on{border-color:var(--accent);background:color-mix(in srgb,var(--accent) 14%,transparent)}
.chip b{display:block;font:550 12px var(--fm)}.chip small{display:block;color:var(--mut);font-size:10.5px}
.chip.app{display:flex;flex-direction:column;align-items:center;gap:7px;padding:12px 6px}.chip.app svg.i{width:20px;height:20px}
.row{display:flex;gap:8px;align-items:center}
.inp{width:100%;min-width:0;padding:7px 9px;border-radius:8px;background:var(--solid);border:1px solid var(--line);outline:none;font-size:12.5px}
.inp:focus{border-color:var(--accent)}
textarea.inp{resize:vertical;min-height:64px}
.btn{display:inline-flex;align-items:center;justify-content:center;gap:7px;padding:7px 12px;border-radius:8px;border:1px solid var(--line);background:var(--raise);font-size:12px;font-weight:550;white-space:nowrap}
.btn:hover{background:var(--hover)}.btn.pri{background:var(--accent);border-color:var(--accent);color:var(--on-accent)}.btn.pri:hover{filter:brightness(1.08)}
.btn.w{width:100%}.btn.bad{color:var(--bad)}
.tog{display:flex;align-items:center;justify-content:space-between;gap:14px;padding:7px 0}
.tog b{display:block;font-size:12.5px;font-weight:550}.tog small{display:block;color:var(--mut);font-size:11.5px}
.sw{flex:none;width:36px;height:20px;border-radius:99px;border:0;background:var(--line2);position:relative;padding:0;transition:background .15s}
.sw:after{content:"";position:absolute;top:2px;left:2px;width:16px;height:16px;border-radius:50%;background:#fff;box-shadow:0 1px 3px rgba(0,0,0,.35);transition:transform .15s}
.sw.on{background:var(--accent)}.sw.on:after{transform:translateX(16px)}
.seg{display:flex;gap:2px;padding:3px;border-radius:10px;background:var(--solid);border:1px solid var(--line)}
.seg button{flex:1;min-width:0;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:2px;padding:6px 4px;border:0;border-radius:7px;background:transparent;color:var(--mut);font-size:12px;font-weight:550;line-height:1.2}
.seg button:hover{color:var(--txt)}
.seg button.on{background:var(--hover);color:var(--txt);box-shadow:0 0 0 1px var(--line2) inset}
.seg small{font-size:10px;font-weight:400;opacity:.75}
.rng-row{display:flex;align-items:center;gap:12px}
input.rng{-webkit-appearance:none;appearance:none;flex:1;min-width:0;height:4px;border-radius:99px;outline-offset:6px;cursor:pointer;background:linear-gradient(90deg,var(--accent) var(--p,50%),var(--line2) var(--p,50%))}
input.rng::-webkit-slider-thumb{-webkit-appearance:none;width:15px;height:15px;border-radius:50%;background:#fff;border:0;box-shadow:0 1px 4px rgba(0,0,0,.5)}
input.rng::-moz-range-thumb{width:15px;height:15px;border-radius:50%;background:#fff;border:0;box-shadow:0 1px 4px rgba(0,0,0,.5)}
.rng-val{min-width:44px;text-align:right;font:550 12px var(--fm)}
.tiles{display:grid;grid-template-columns:repeat(3,1fr);margin-top:12px;border:1px solid var(--line);border-radius:10px;overflow:hidden}
.tile{padding:9px 6px;text-align:center;border-left:1px solid var(--line)}.tile:first-child{border-left:0}
.tile b{display:block;font:600 14px var(--fm);white-space:nowrap}.tile span{display:block;font-size:10.5px;color:var(--mut)}
.tile.ok b{color:var(--ok)}.tile.warn b{color:var(--warn)}.tile.bad b{color:var(--bad)}
.note{padding:9px 11px;border-radius:9px;font-size:11.5px;border:1px solid color-mix(in srgb,var(--warn) 45%,transparent);background:color-mix(in srgb,var(--warn) 10%,transparent);margin-top:10px}
.prev{max-height:110px;overflow:auto;padding:9px;border-radius:8px;background:var(--solid);border:1px solid var(--line);font:11.5px var(--fm);white-space:pre-wrap;word-break:break-all}
.prev img{max-width:100%;max-height:92px;display:block;border-radius:5px}
.kmods{display:grid;grid-template-columns:repeat(4,1fr);gap:6px}
.stat{display:grid;grid-template-columns:1fr 1fr;gap:5px 10px;font-size:11.5px;color:var(--mut)}.stat span b{color:var(--txt);font-weight:550}
.kv{display:grid;grid-template-columns:96px 1fr;gap:5px 10px;margin:0;font-size:12px}.kv dt{color:var(--mut)}.kv dd{margin:0;overflow-wrap:anywhere}
.meter{height:5px;border-radius:99px;background:var(--line);overflow:hidden;margin-top:8px}.meter i{display:block;height:100%;width:0;background:var(--ok);transition:width .08s}
.sws{display:flex;flex-wrap:wrap;gap:8px;align-items:center}
.swatch{width:24px;height:24px;border-radius:50%;border:2px solid var(--solid);padding:0}.swatch.on{box-shadow:0 0 0 2px var(--txt)}
input[type=color]{width:34px;height:26px;padding:0;border:1px solid var(--line);border-radius:6px;background:none;cursor:pointer}
.tl{display:flex;align-items:center;gap:8px;padding:4px 0}.tl>svg{color:var(--mut)}.tl b{flex:1;font-weight:500;font-size:12.5px}
.tl .x{width:24px;height:24px}.tl .x:disabled{opacity:.25;cursor:default}
.xpill{flex:none;padding:2px 9px;border-radius:99px;font-size:11px;font-weight:600;color:var(--mut);border:1px solid var(--line)}
.xpill.ok,.xpill.warn,.xpill.bad{border-color:currentColor}.xpill.ok{color:var(--ok)}.xpill.warn{color:var(--warn)}.xpill.bad{color:var(--bad)}
.xrow{display:flex;align-items:center;gap:8px;padding:5px 0;font-size:11.5px}
.xrow .d{flex:none;width:7px;height:7px;border-radius:50%;background:var(--mut)}.xrow.ok .d{background:var(--ok)}.xrow.warn .d{background:var(--warn)}.xrow.bad .d{background:var(--bad)}
.xrow code{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;font:11.5px var(--fm)}
.xrow .ms{flex:none;color:var(--mut);font:11px var(--fm)}.xrow.bad .ms{color:var(--bad)}
.xcp{flex:none;display:grid;place-items:center;width:24px;height:24px;border-radius:6px;background:transparent;border:1px solid var(--line);color:var(--mut)}.xcp:hover{color:var(--txt);border-color:var(--accent)}.xcp svg.i{width:12px;height:12px}

/* ---------- màn hình chờ & thông báo ---------- */
#splash{position:fixed;inset:0;z-index:80;display:grid;place-items:center;background:var(--bg);transition:opacity .35s,visibility .35s}
#splash.hide{opacity:0;visibility:hidden;pointer-events:none}
.card{width:min(360px,90vw);padding:26px;border-radius:16px;background:var(--solid);border:1px solid var(--line)}
.card h1{margin:0 0 2px;font-size:18px;font-weight:600}.card p{margin:0 0 18px;color:var(--mut)}
.steps{list-style:none;margin:0 0 18px;padding:0;display:grid;gap:11px}
.steps li{display:flex;align-items:center;gap:10px;color:var(--mut)}.steps li i{width:8px;height:8px;border-radius:50%;background:var(--line2)}
.steps li.run{color:var(--txt)}.steps li.run i{background:var(--accent);animation:pl 1s infinite}.steps li.done{color:var(--txt)}.steps li.done i{background:var(--ok)}.steps li.err i{background:var(--bad)}
@keyframes pl{50%{opacity:.3}}@keyframes sp{to{transform:rotate(360deg)}}
.spin{width:20px;height:20px;border-radius:50%;border:2px solid var(--line);border-top-color:var(--accent);animation:sp .8s linear infinite}
#err b{display:block;color:var(--bad)}#err span{display:block;color:var(--mut);margin-bottom:12px}
#recon{position:fixed;top:14px;left:50%;transform:translateX(-50%);z-index:60;display:flex;gap:9px;align-items:center;padding:7px 14px;border-radius:99px;background:var(--solid);border:1px solid var(--line2);font-size:12px;white-space:nowrap}
#recon .spin{width:12px;height:12px}
#toast{position:fixed;left:50%;bottom:24px;z-index:90;max-width:90vw;padding:8px 15px;border-radius:9px;background:var(--solid);border:1px solid var(--line2);box-shadow:0 8px 24px rgba(0,0,0,.35);opacity:0;transform:translate(-50%,8px);transition:.2s;pointer-events:none;font-size:12.5px}
#toast.show{opacity:1;transform:translate(-50%,0)}
#tip{position:fixed;z-index:70;padding:4px 9px;border-radius:6px;background:var(--solid);border:1px solid var(--line2);font-size:11.5px;white-space:nowrap;pointer-events:none}
#sink{position:fixed;left:0;bottom:0;width:1px;height:1px;opacity:0;border:0;padding:0;resize:none;z-index:-1}
@media(max-width:700px){
 body[data-side=right] #drawer,body[data-side=left] #drawer{max-width:calc(100% - var(--dw,56px) - 14px)}
 .g3{grid-template-columns:repeat(2,1fr)}
}
@media(prefers-reduced-motion:reduce){*{transition:none!important;animation-duration:2s}}
</style>
</head>
<body data-side="right">
<div id="stage"></div>
<textarea id="sink" autocapitalize="off" autocomplete="off" autocorrect="off" spellcheck="false" aria-hidden="true" tabindex="-1"></textarea>
<button id="handle" aria-label="Mở thanh công cụ"><svg class="i" data-i="chevron"></svg><span class="dot"></span></button>
<nav id="dock" aria-label="Thanh công cụ"><button class="db" id="bStat" data-tab="util" data-tip="Đang khởi động"><i class="dot"></i><b id="statMs">—</b></button><div class="sep"></div><div id="dockTools"></div><div class="sep"></div><button class="db" data-tab="custom" data-tip="Tùy biến giao diện"><svg class="i" data-i="gear"></svg><span>Tùy biến</span></button><button class="db" id="bPin" data-tip="Ghim thanh công cụ"><svg class="i" data-i="pin"></svg><span>Ghim</span></button><button class="db" id="bHide" data-tip="Ẩn thanh công cụ"><svg class="i" data-i="chevron" id=hideIco></svg><span>Ẩn</span></button></nav>
<aside id="drawer" role="dialog" aria-labelledby="dTitle"><div class="ph"><h2 id="dTitle"></h2><button class="x" id="dClose" aria-label="Đóng"><svg class="i" data-i="close"></svg></button></div><div class="body"><section class="panel" id="p-res"><div class="blk"><span class="lab">Chế độ hiển thị</span><div id="scaleOpts"></div></div><div class="blk"><span class="lab">Độ phân giải có sẵn</span><div class="grid g3" id="presets"></div></div><div class="blk"><span class="lab">Tùy chỉnh (rộng × cao)</span><div class="row"><input class="inp" id="cw" inputmode="numeric" aria-label="Rộng"><span>×</span><input class="inp" id="ch" inputmode="numeric" aria-label="Cao"><button class="btn pri" id="cApply">Áp dụng</button></div><div class="mono hint" id="vpInfo"></div></div></section><section class="panel" id="p-perf"><div class="tiles"><div class="tile" id="tPing"><b id="pfPing">—</b><span>Ping</span></div><div class="tile"><b id="pfFpsT">60</b><span>FPS tối đa</span></div><div class="tile"><b id="pfRes">—</b><span>Độ phân giải</span></div></div><div class="blk"><span class="lab">Cấu hình nhanh</span><div class="grid g3" id="pfProfiles"></div><div class="hint" id="pfDesc"></div></div><div class="blk"><span class="lab">Tốc độ khung hình</span><div class="seg" id="pfFps"></div><div class="hint" id="pfFpsNote"></div></div><div class="blk"><span class="lab">Chất lượng ảnh</span><div class="rng-row"><input class="rng" id="rq" type="range" min="0" max="9" step="1"><span class="rng-val" id="rqv"></span></div><div class="hint">Cao hơn: nét hơn nhưng tốn băng thông.</div></div><div class="blk"><span class="lab">Mức nén</span><div class="rng-row"><input class="rng" id="rc" type="range" min="0" max="9" step="1"><span class="rng-val" id="rcv"></span></div><div class="hint">Cao hơn: ít băng thông nhưng tốn CPU máy chủ.</div></div><div class="blk"><span class="lab">Giới hạn độ phân giải</span><div class="seg" id="pfCap"></div><div class="hint" id="pfCapNote"></div></div><div class="blk"><div class="tog"><div><b>Tự giảm chất lượng khi mạng chậm</b><small id="">Theo ping, không đổi FPS</small></div><button class="sw" id="swAdapt" role="switch" aria-label="Tự giảm chất lượng khi mạng chậm"></button></div><button class="btn w" id="pfReset"><svg class="i" data-i="reset"></svg>Về mặc định</button></div></section><section class="panel" id="p-audio"><div class="blk"><div class="tog"><div><b>Loa</b><small id="spkState"></small></div><button class="sw" id="swSpk" role="switch" aria-label="Loa"></button></div><div class="rng-row"><input class="rng" id="vol" type="range" min="0" max="150" step="5"><span class="rng-val" id="volv"></span></div></div><div class="blk"><span class="lab">Độ trễ đệm âm thanh</span><div class="seg" id="auBuf"></div><div class="hint">Thấp: khớp hình hơn. Cao: ít rè, ngắt quãng khi mạng chập chờn.</div></div><div class="blk" id="sinkBlk" hidden><span class="lab">Thiết bị phát</span><select class="inp" id="spkDev" aria-label="Thiết bị phát"></select></div><div class="blk"><div class="tog"><div><b>Micro</b><small id="micState"></small></div><button class="sw" id="swMic" role="switch" aria-label="Micro"></button></div><div class="meter"><i id="micLv"></i></div></div><div class="blk"><span class="lab">Thiết bị thu</span><select class="inp" id="micDev" aria-label="Thiết bị thu"></select><div class="hint">Trong desktop, chọn micro mặc định “VPS Mic”.</div></div><div class="blk"><dl class="kv"><dt>Máy chủ</dt><dd id="auSrv">Đang kiểm tra…</dd><dt>Định dạng</dt><dd id="auFmt">—</dd></dl><button class="btn w" data-a="mixer" id="bMixer" style="margin-top:10px"><svg class="i" data-i="sliders"></svg>Mở bộ trộn âm thanh</button></div></section><section class="panel" id="p-clip"><div class="blk"><div class="tog"><div><b>Đồng bộ hai chiều</b><small id="clipLive"></small></div><button class="sw" id="swClip" role="switch" aria-label="Đồng bộ hai chiều"></button></div><div class="note" id="clipPerm" hidden>Cấp quyền đọc clipboard để tự gửi chữ và ảnh lên XFCE khi quay lại tab.<br><button class="btn" style="margin-top:7px" id="clipGrant">Cấp quyền</button></div></div><div class="blk"><span class="lab">Nội dung mới nhất <em id="clipMeta"></em></span><div class="prev" id="clipPrev">Chưa có nội dung.</div><div class="grid g2" style="margin-top:8px"><button class="btn" id="clipToLocal">Chép về máy</button><button class="btn" id="clipFromLocal">Dán lên XFCE</button></div></div><div class="blk"><span class="lab">Gửi chữ lên XFCE</span><textarea class="inp" id="clipText" placeholder="Nhập hoặc dán văn bản…"></textarea><div class="grid g2" style="margin-top:8px"><button class="btn pri" id="clipSend">Gửi vào clipboard</button><button class="btn" id="clipType">Gõ vào ứng dụng</button></div></div></section><section class="panel" id="p-kbd"><div class="blk"><span class="lab">Kiểu gõ tiếng Việt <em id="imeState"></em></span><div id="imeOpts"></div></div><div class="blk"><span class="lab">Phím giữ <em>bấm trước, rồi gõ hoặc bấm chuột</em></span><div class="kmods" id="mods"><button class="chip" data-m="Ctrl">Ctrl</button><button class="chip" data-m="Alt">Alt</button><button class="chip" data-m="Shift">Shift</button><button class="chip" data-m="Super">Win</button></div></div><div class="blk"><span class="lab">Phím tắt</span><div class="grid g3" id="keys"></div></div><div class="blk"><div class="grid g2"><button class="btn" id="bSoft"><svg class="i" data-i="kbd"></svg>Phím ảo</button><button class="btn" id="bRel">Nhả phím kẹt</button></div></div></section><section class="panel" id="p-apps"><div class="blk"><span class="lab">Mở ứng dụng</span><div class="grid g3" id="apps"></div></div></section><section class="panel" id="p-util"><div class="blk"><span class="lab">Hệ thống</span><dl class="kv"><dt>Đồ họa</dt><dd id="gpuName">Đang kiểm tra…</dd><dt>Chế độ</dt><dd id="gpuMode">—</dd></dl><div class="hint" id="gpuNote"></div></div><div class="blk"><span class="lab">Điều khiển</span><div class="tog"><div><b>Chỉ xem</b><small id="">Chặn chuột và bàn phím</small></div><button class="sw" id="swView" role="switch" aria-label="Chỉ xem"></button></div><div class="tog"><div><b>Ẩn panel XFCE</b><small id="">Tự ẩn thanh panel trong desktop</small></div><button class="sw" id="swPanel" role="switch" aria-label="Ẩn panel XFCE"></button></div><div class="tog"><div><b>Giữ kết nối</b><small id="kaDesc">Ping nền, Wake Lock, âm thanh im lặng</small></div><button class="sw" id="swKa" role="switch" aria-label="Giữ kết nối"></button></div><div class="stat" id="kaStat"></div></div><div class="blk" id=extBlk><span class="lab">Ping từ bên ngoài</span><div class="tog"><div><b id="extT">Đang kiểm tra…</b><small id="extS"></small></div><span class="xpill" id="extP">…</span></div><div class="stat" id="extStat"></div></div><div class="blk"><span class="lab">Trạng thái API <em id="extChk"></em></span><div id="extRows"></div><div class="hint" id="extHint"></div></div><div class="blk"><div class="grid g2"><button class="btn" id="bShot"><svg class="i" data-i="camera"></svg>Chụp màn hình</button><button class="btn" id="bHealth"><svg class="i" data-i="link"></svg>Link health</button><button class="btn bad" id="bRestart" style="grid-column:span 2"><svg class="i" data-i="power"></svg>Khởi động lại phiên XFCE</button></div></div></section><section class="panel" id="p-custom"><div class="blk"><span class="lab">Vị trí thanh công cụ</span><div class="seg" id="uiSide"></div></div><div class="blk"><span class="lab">Tự đóng khi không tương tác</span><div class="seg" id="uiDelay"></div><div class="tog"><div><b>Ghim luôn hiện</b></div><button class="sw" id="swPin" role="switch" aria-label="Ghim luôn hiện"></button></div><div class="tog"><div><b>Chừa chỗ khi ghim</b><small id="">Desktop không bị thanh che</small></div><button class="sw" id="swReserve" role="switch" aria-label="Chừa chỗ khi ghim"></button></div><div class="tog"><div><b>Bấm ra ngoài để đóng</b></div><button class="sw" id="swOutside" role="switch" aria-label="Bấm ra ngoài để đóng"></button></div></div><div class="blk"><span class="lab">Cách mở</span><div class="seg" id="uiTrig"></div><div class="hint">Kéo tay kéo để đổi vị trí hoặc đưa sang cạnh khác. Phím tắt: Ctrl+Alt+M.</div><span class="lab" style="margin-top:12px">Độ rõ của tay kéo</span><div class="rng-row"><input class="rng" id="uiHop" type="range" min="20" max="100" step="5"><span class="rng-val" id="uiHopv"></span></div></div><div class="blk"><span class="lab">Kiểu dáng</span><div class="seg" id="uiStyle"></div><div style="height:8px"></div><div class="seg" id="uiSize"></div><div class="tog"><div><b>Hiện tên dưới nút</b></div><button class="sw" id="swLabels" role="switch" aria-label="Hiện tên dưới nút"></button></div><span class="lab" style="margin-top:6px">Độ đục của nền</span><div class="rng-row"><input class="rng" id="uiAlpha" type="range" min="60" max="100" step="2"><span class="rng-val" id="uiAlphav"></span></div></div><div class="blk"><span class="lab">Màu sắc</span><div class="seg" id="uiTheme"></div><div class="sws" id="uiAccent" style="margin-top:10px"></div></div><div class="blk"><span class="lab">Nút trên thanh</span><div id="uiTools"></div></div><div class="blk"><button class="btn w" id="uiReset"><svg class="i" data-i="reset"></svg>Khôi phục giao diện mặc định</button></div></section></div><div class="pf"><div class="st" id="st"><i class="dot"></i><span id="stT">Đang khởi động…</span></div><div class="mono"><span id="resTxt"></span> · <span class="lat" id="lat">— ms</span></div></div></aside>
<div id="recon" hidden><span class="spin"></span>Mất kết nối, đang nối lại…</div>
<div id="splash"><div class="card"><h1>XFCE Desktop</h1><p id="sub">Đang khởi động…</p><ul class="steps"><li id="s1"><i></i>Tải lõi noVNC</li><li id="s2"><i></i>Kết nối máy chủ</li><li id="s3"><i></i>Vào desktop</li></ul><div class="spin" id="spin"></div><div id="err" hidden><b id="errT"></b><span id="errM"></span><button class="btn pri w" id="errRe">Thử lại</button></div></div></div>
<div id="toast" role="status"></div>
<div id="tip" hidden></div>

<script type="module">
const VOWEL_TABLE = {
    a: ['a', 'á', 'à', 'ả', 'ã', 'ạ'],
    ă: ['ă', 'ắ', 'ằ', 'ẳ', 'ẵ', 'ặ'],
    â: ['â', 'ấ', 'ầ', 'ẩ', 'ẫ', 'ậ'],
    e: ['e', 'é', 'è', 'ẻ', 'ẽ', 'ẹ'],
    ê: ['ê', 'ế', 'ề', 'ể', 'ễ', 'ệ'],
    i: ['i', 'í', 'ì', 'ỉ', 'ĩ', 'ị'],
    o: ['o', 'ó', 'ò', 'ỏ', 'õ', 'ọ'],
    ô: ['ô', 'ố', 'ồ', 'ổ', 'ỗ', 'ộ'],
    ơ: ['ơ', 'ớ', 'ờ', 'ở', 'ỡ', 'ợ'],
    u: ['u', 'ú', 'ù', 'ủ', 'ũ', 'ụ'],
    ư: ['ư', 'ứ', 'ừ', 'ử', 'ữ', 'ự'],
    y: ['y', 'ý', 'ỳ', 'ỷ', 'ỹ', 'ỵ'],
};
const CHAR_INFO = new Map();
for (const [base, forms] of Object.entries(VOWEL_TABLE)) {
    forms.forEach((ch, tone) => {
        CHAR_INFO.set(ch, { base, tone, upper: false });
        CHAR_INFO.set(ch.toUpperCase(), { base, tone, upper: true });
    });
}
function getInfo(ch) {
    return CHAR_INFO.get(ch) || null;
}
function applyBaseAndTone(base, tone, upper) {
    const forms = VOWEL_TABLE[base];
    if (!forms)
        return upper ? base.toUpperCase() : base;
    const out = forms[tone] ?? forms[0];
    return upper ? out.toUpperCase() : out;
}
function stripToneFromWord(chars) {
    let prevTone = 0;
    const stripped = chars.map((ch) => {
        const info = getInfo(ch);
        if (!info)
            return ch;
        if (info.tone !== 0) {
            prevTone = info.tone;
        }
        return applyBaseAndTone(info.base, 0, info.upper);
    });
    return { stripped, prevTone };
}
function findToneTargetIndex(chars) {
    const vowelIndices = [];
    for (let i = 0; i < chars.length; i++) {
        const info = getInfo(chars[i]);
        if (!info)
            continue;
        if (info.base === 'u' &&
            i > 0 &&
            chars[i - 1].toLowerCase() === 'q' &&
            i + 1 < chars.length &&
            getInfo(chars[i + 1]) !== null) {
            continue;
        }
        if (info.base === 'i' &&
            i > 0 &&
            chars[i - 1].toLowerCase() === 'g' &&
            i + 1 < chars.length &&
            getInfo(chars[i + 1]) !== null) {
            continue;
        }
        vowelIndices.push(i);
    }
    if (vowelIndices.length === 0)
        return -1;
    if (vowelIndices.length === 1)
        return vowelIndices[0];
    const modified = vowelIndices.filter((idx) => {
        const b = getInfo(chars[idx])?.base;
        return b === 'ă' || b === 'â' || b === 'ê' || b === 'ô' || b === 'ơ' || b === 'ư';
    });
    if (modified.length === 1)
        return modified[0];
    if (modified.length >= 2) {
        return modified[modified.length - 1];
    }
    const lastVowelIdx = vowelIndices[vowelIndices.length - 1];
    const hasTrailingConsonant = lastVowelIdx < chars.length - 1;
    if (hasTrailingConsonant || vowelIndices.length === 3) {
        return vowelIndices[vowelIndices.length === 3 ? 1 : vowelIndices.length - 1];
    }
    const v1 = getInfo(chars[vowelIndices[0]])?.base;
    const v2 = getInfo(chars[vowelIndices[1]])?.base;
    if ((v1 === 'o' && (v2 === 'a' || v2 === 'e')) || (v1 === 'u' && v2 === 'y')) {
        return vowelIndices[1];
    }
    return vowelIndices[0];
}
function setToneOnWord(chars, tone) {
    const { stripped } = stripToneFromWord(chars);
    if (tone === 0)
        return stripped;
    const targetIdx = findToneTargetIndex(stripped);
    if (targetIdx === -1)
        return stripped;
    const info = getInfo(stripped[targetIdx]);
    if (!info)
        return stripped;
    stripped[targetIdx] = applyBaseAndTone(info.base, tone, info.upper);
    return stripped;
}
class VietnameseImeEngine {
    constructor() {
        this.buffer = '';
        this.disabledForCurrentWord = false;
        this.externalWordActive = false;
    }
    reset() {
        this.buffer = '';
        this.disabledForCurrentWord = false;
        this.externalWordActive = false;
    }
    markExternalImeWord(char) {
        this.externalWordActive = true;
        this.disabledForCurrentWord = true;
        if (char) {
            this.buffer += char;
        }
    }
    isAutoYielded() {
        return this.externalWordActive;
    }
    getBuffer() {
        return this.buffer;
    }
    backspace() {
        if (this.buffer.length > 0) {
            this.buffer = this.buffer.slice(0, -1);
            if (this.buffer.length === 0 && !this.externalWordActive) {
                this.disabledForCurrentWord = false;
            }
        }
        return { backspaces: 1, text: '' };
    }
    processChar(ch, mode) {
        if (!/^[a-zA-Z0-9]$/.test(ch)) {
            this.reset();
            return { backspaces: 0, text: ch };
        }
        if (this.externalWordActive || this.disabledForCurrentWord || this.buffer.length === 0) {
            this.buffer += ch;
            return { backspaces: 0, text: ch };
        }
        const prev = this.buffer;
        const next = this.composeNext(prev, ch, mode);
        this.buffer = next;
        let prefix = 0;
        const minLen = Math.min(prev.length, next.length);
        while (prefix < minLen && prev[prefix] === next[prefix]) {
            prefix++;
        }
        return {
            backspaces: prev.length - prefix,
            text: next.slice(prefix),
        };
    }
    composeNext(word, key, mode) {
        const lower = key.toLowerCase();
        const chars = Array.from(word);
        const toneMap = mode === 'telex'
            ? { s: 1, f: 2, r: 3, x: 4, j: 5 }
            : { '1': 1, '2': 2, '3': 3, '4': 4, '5': 5 };
        const clearToneKey = mode === 'telex' ? 'z' : '0';
        if (lower === clearToneKey) {
            const { stripped, prevTone } = stripToneFromWord(chars);
            if (prevTone !== 0) {
                return stripped.join('');
            }
            return word + key;
        }
        if (lower in toneMap) {
            const targetTone = toneMap[lower];
            const { stripped, prevTone } = stripToneFromWord(chars);
            const hasVowel = stripped.some((c) => getInfo(c) !== null);
            if (hasVowel) {
                if (prevTone === targetTone) {
                    this.disabledForCurrentWord = true;
                    return stripped.join('') + key;
                }
                return setToneOnWord(stripped, targetTone).join('');
            }
            return word + key;
        }
        if ((mode === 'telex' && lower === 'd') || (mode === 'vni' && lower === '9')) {
            const first = chars[0];
            if (first === 'd' || first === 'D') {
                chars[0] = first === 'D' ? 'Đ' : 'đ';
                return chars.join('');
            }
            if (first === 'đ' || first === 'Đ') {
                chars[0] = first === 'Đ' ? 'D' : 'd';
                this.disabledForCurrentWord = true;
                return chars.join('') + key;
            }
        }
        const { stripped, prevTone } = stripToneFromWord(chars);
        const circumflexTargets = mode === 'telex'
            ? lower === 'a' || lower === 'e' || lower === 'o'
                ? [lower]
                : []
            : lower === '6'
                ? ['a', 'e', 'o']
                : [];
        if (circumflexTargets.length > 0) {
            const circumflexMap = { a: 'â', e: 'ê', o: 'ô' };
            const undoMap = { â: 'a', ê: 'e', ô: 'o' };
            for (let i = stripped.length - 1; i >= 0; i--) {
                const info = getInfo(stripped[i]);
                if (info && info.base in undoMap && (mode === 'vni' || undoMap[info.base] === lower)) {
                    stripped[i] = applyBaseAndTone(undoMap[info.base], 0, info.upper);
                    this.disabledForCurrentWord = true;
                    return setToneOnWord(stripped, prevTone).join('') + key;
                }
            }
            for (let i = stripped.length - 1; i >= 0; i--) {
                const info = getInfo(stripped[i]);
                if (info && circumflexTargets.includes(info.base)) {
                    stripped[i] = applyBaseAndTone(circumflexMap[info.base], 0, info.upper);
                    return setToneOnWord(stripped, prevTone).join('');
                }
            }
        }
        const isHornBreve = (mode === 'telex' && lower === 'w') || (mode === 'vni' && (lower === '7' || lower === '8'));
        if (isHornBreve) {
            for (let i = stripped.length - 2; i >= 0; i--) {
                const i1 = getInfo(stripped[i]);
                const i2 = getInfo(stripped[i + 1]);
                if (i1?.base === 'ư' && i2?.base === 'ơ' && (mode === 'telex' || lower === '7')) {
                    stripped[i] = applyBaseAndTone('u', 0, i1.upper);
                    stripped[i + 1] = applyBaseAndTone('o', 0, i2.upper);
                    this.disabledForCurrentWord = true;
                    return setToneOnWord(stripped, prevTone).join('') + key;
                }
            }
            for (let i = stripped.length - 2; i >= 0; i--) {
                const i1 = getInfo(stripped[i]);
                const i2 = getInfo(stripped[i + 1]);
                if (i1?.base === 'u' && i2?.base === 'o' && (mode === 'telex' || lower === '7')) {
                    stripped[i] = applyBaseAndTone('ư', 0, i1.upper);
                    stripped[i + 1] = applyBaseAndTone('ơ', 0, i2.upper);
                    return setToneOnWord(stripped, prevTone).join('');
                }
                if (i1?.base === 'ư' && i2?.base === 'o' && (mode === 'telex' || lower === '7')) {
                    stripped[i + 1] = applyBaseAndTone('ơ', 0, i2.upper);
                    return setToneOnWord(stripped, prevTone).join('');
                }
            }
            for (let i = stripped.length - 1; i >= 0; i--) {
                const info = getInfo(stripped[i]);
                if (!info)
                    continue;
                if ((info.base === 'ă' && (mode === 'telex' || lower === '8')) ||
                    ((info.base === 'ơ' || info.base === 'ư') && (mode === 'telex' || lower === '7'))) {
                    const baseOrig = info.base === 'ă' ? 'a' : info.base === 'ơ' ? 'o' : 'u';
                    stripped[i] = applyBaseAndTone(baseOrig, 0, info.upper);
                    this.disabledForCurrentWord = true;
                    return setToneOnWord(stripped, prevTone).join('') + key;
                }
            }
            for (let i = stripped.length - 1; i >= 0; i--) {
                const info = getInfo(stripped[i]);
                if (!info)
                    continue;
                if (info.base === 'a' && (mode === 'telex' || lower === '8')) {
                    stripped[i] = applyBaseAndTone('ă', 0, info.upper);
                    return setToneOnWord(stripped, prevTone).join('');
                }
                if (info.base === 'o' && (mode === 'telex' || lower === '7')) {
                    stripped[i] = applyBaseAndTone('ơ', 0, info.upper);
                    return setToneOnWord(stripped, prevTone).join('');
                }
                if (info.base === 'u' && (mode === 'telex' || lower === '7')) {
                    stripped[i] = applyBaseAndTone('ư', 0, info.upper);
                    return setToneOnWord(stripped, prevTone).join('');
                }
            }
        }
        stripped.push(key);
        if (prevTone !== 0) {
            return setToneOnWord(stripped, prevTone).join('');
        }
        return stripped.join('');
    }
}


const $ = s => document.querySelector(s), $$ = s => [...document.querySelectorAll(s)];
const sleep = ms => new Promise(r => setTimeout(r, ms));
const store = {
  get(k, d) { try { const v = localStorage.getItem('xfce.' + k); return v === null ? d : JSON.parse(v); } catch (e) { return d; } },
  set(k, v) { try { localStorage.setItem('xfce.' + k, JSON.stringify(v)); } catch (e) {} }
};
const ICONS = {
  monitor: '<rect x="2.5" y="3.5" width="19" height="13" rx="2"/><path d="M8.5 20.5h7M12 16.5v4"/>',
  gauge: '<path d="M4 18a9 9 0 1 1 16 0"/><path d="m12 14 4-4.5"/><circle cx="12" cy="14" r="1.3"/>',
  volume: '<path d="M11 5 6.5 9H3v6h3.5L11 19zM15 9a4.2 4.2 0 0 1 0 6M17.8 6.2a8.2 8.2 0 0 1 0 11.6"/>',
  clip: '<rect x="8" y="2.5" width="8" height="4" rx="1"/><path d="M16 4.5h2a2 2 0 0 1 2 2v13a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2v-13a2 2 0 0 1 2-2h2"/>',
  kbd: '<rect x="2.5" y="5.5" width="19" height="13" rx="2"/><path d="M6 9.5h.01M10 9.5h.01M14 9.5h.01M18 9.5h.01M7.5 14.5h9"/>',
  grid: '<rect x="3.5" y="3.5" width="7" height="7" rx="1.5"/><rect x="13.5" y="3.5" width="7" height="7" rx="1.5"/><rect x="3.5" y="13.5" width="7" height="7" rx="1.5"/><rect x="13.5" y="13.5" width="7" height="7" rx="1.5"/>',
  sliders: '<path d="M4 6h10M18 6h2M4 12h3M11 12h9M4 18h11M19 18h1"/><circle cx="16" cy="6" r="2"/><circle cx="9" cy="12" r="2"/><circle cx="17" cy="18" r="2"/>',
  gear: '<circle cx="12" cy="12" r="3"/><path d="M10.3 3h3.4l.5 2.4 1.5.8 2.3-.8 1.7 3-1.8 1.6v1.9l1.8 1.7-1.7 2.9-2.3-.7-1.5.8-.5 2.4h-3.4l-.5-2.4-1.5-.8-2.3.7-1.7-2.9 1.8-1.7V10L4.3 8.400 6 5.400l2.3.8 1.5-.8z"/>',
  globe: '<circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3c5 5 5 13 0 18M12 3c-5 5-5 13 0 18"/>',
  camera: '<path d="M4 7.5h3l1.8-2.5h6.4L17 7.500h3a1 1 0 0 1 1 1V18a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1V8.500a1 1 0 0 1 1-1z"/><circle cx="12" cy="13" r="3.5"/>',
  refresh: '<path d="M3.5 12a8.500 8.500 0 0 1 14.5-6L20.500 8.500M20.500 3.500v5h-5M20.500 12A8.500 8.500 0 0 1 6 18L3.500 15.500M3.500 20.500v-5h5"/>',
  reset: '<path d="M4 10a8 8 0 1 1 .5 6M4 4v6h6"/>',
  max: '<path d="M4 9V4h5M15 4h5v5M20 15v5h-5M9 20H4v-5"/>',
  min: '<path d="M9 4v5H4M20 9h-5V4M15 20v-5h5M4 15h5v5"/>',
  pin: '<path d="M9 3.5h6M10 3.500v6l-3 4h10l-3-4v-6M12 13.500v7"/>',
  chevron: '<path d="m9 5 7 7-7 7"/>', up: '<path d="m6 15 6-6 6 6"/>', down: '<path d="m6 9 6 6 6-6"/>',
  close: '<path d="M6 6l12 12M18 6 6 18"/>',
  link: '<path d="M10 14a4 4 0 0 0 6 .4l3-3a4.2 4.2 0 0 0-6-6l-1.500 1.5M14 10a4 4 0 0 0-6-.4l-3 3a4.2 4.2 0 0 0 6 6l1.5-1.500"/>',
  power: '<path d="M12 3v9M7 6.500a8 8 0 1 0 10 0"/>',
  copy: '<rect x="9" y="9" width="11" height="11" rx="2"/><path d="M5 15H4.500A1.500 1.500 0 0 1 3 13.500v-9A1.500 1.500 0 0 1 4.500 3h9A1.500 1.500 0 0 1 15 4.500V5"/>',
  terminal: '<rect x="3" y="4" width="18" height="16" rx="2"/><path d="m7 9 3 3-3 3M13 15h4"/>',
  folder: '<path d="M3 6.500a1.500 1.500 0 0 1 1.500-1.500H9l2 2.500h8.500A1.500 1.500 0 0 1 21 9v9a1.500 1.500 0 0 1-1.500 1.500h-15A1.500 1.500 0 0 1 3 18z"/>',
  file: '<path d="M14 3H6.500A1.500 1.500 0 0 0 5 4.500v15A1.500 1.500 0 0 0 6.500 21h11a1.500 1.500 0 0 0 1.500-1.500V8zM14 3v5h5M8.500 13h7M8.500 16.500h5"/>',
  chart: '<path d="M4 4v16h16M7.500 15l3.5-4 3 2.500 4.5-6"/>'
};
const svg = n => `<svg class="i" viewBox="0 0 24 24" aria-hidden="true">${ICONS[n] || ''}</svg>`;
const fillRange = e => e.style.setProperty('--p', ((e.value - e.min) / (e.max - e.min) * 100) + '%');
$$('svg[data-i]').forEach(s => { s.setAttribute('viewBox', '0 0 24 24'); s.setAttribute('aria-hidden', 'true'); s.innerHTML = ICONS[s.dataset.i] || ''; });

/* ---------------------------------------------------------------- hằng số */
const SCALES = [
  { id: 'auto', t: 'Tự động vừa khít', d: 'Desktop tự đổi độ phân giải theo cửa sổ / toàn màn hình – không viền đen (khuyên dùng)' },
  { id: 'fit', t: 'Giữ tỉ lệ (có thể có viền đen)', d: 'Độ phân giải cố định, co giãn vừa khung' },
  { id: 'remote', t: 'Đồng bộ 1:1 (không giới hạn)', d: 'Theo cửa sổ, pixel thật – nét nhất nhưng nặng nhất' },
  { id: 'native', t: 'Kích thước gốc', d: 'Giữ nguyên pixel thật, cuộn nếu lớn hơn màn hình' }
];
const RES = [[1920, 1080, 'Full HD'], [1600, 900, 'HD+'], [1440, 900, '16:10'], [1366, 768, 'Laptop'], [1280, 720, 'HD'], [1024, 768, '4:3']];
const IMES = [
  { id: 'stream', t: 'Truyền thẳng từ bàn phím máy bạn', d: 'Mặc định. Gõ bằng UniKey, EVKey hoặc bộ gõ của hệ điều hành; desktop nhận đúng chữ đã gõ.' },
  { id: 'telex', t: 'Telex giản lược', d: 'aa ee oo aw ow uw dd · sắc s, huyền f, hỏi r, ngã x, nặng j. Giữ nguyên “w” đầu từ (web, word).' },
  { id: 'vni', t: 'VNI', d: 'Gõ số: 1–5 là dấu, 6 mũ, 7 móc, 8 trăng, 9 là đ, 0 xóa dấu.' },
];
const SHORT = [
  ['Alt+Tab', 'Đổi cửa sổ'], ['Super', 'Menu ứng dụng'], ['Esc', ''], ['Tab', ''], ['Ctrl+Alt+T', 'Terminal'], ['Alt+F4', 'Đóng cửa sổ'],
  ['Ctrl+C', 'Sao chép'], ['Ctrl+V', 'Dán'], ['Ctrl+Z', 'Hoàn tác'], ['Print', 'Chụp màn hình'], ['Ctrl+Alt+Del', ''], ['Ctrl+Shift+Esc', 'Task manager']
];
const APPS = [['terminal', 'terminal', 'Terminal'], ['chrome', 'globe', 'Chrome'], ['files', 'folder', 'Tệp'], ['editor', 'file', 'Soạn thảo'], ['monitor', 'chart', 'htop'], ['taskmgr', 'gauge', 'Tác vụ'], ['mixer', 'volume', 'Âm thanh'], ['settings', 'gear', 'Cài đặt']];
const KS = {
  Ctrl: [0xFFE3, 'ControlLeft'], Alt: [0xFFE9, 'AltLeft'], Shift: [0xFFE1, 'ShiftLeft'], Super: [0xFFEB, 'MetaLeft'],
  Esc: [0xFF1B, 'Escape'], Tab: [0xFF09, 'Tab'], F4: [0xFFC1, 'F4'], Print: [0xFF61, 'PrintScreen'], Del: [0xFFFF, 'Delete'],
  T: [0x74, 'KeyT'], C: [0x63, 'KeyC'], V: [0x76, 'KeyV'], Z: [0x7a, 'KeyZ']
};
const SPECIAL = {
  Enter: 0xFF0D, Backspace: 0xFF08, Tab: 0xFF09, Escape: 0xFF1B, Delete: 0xFFFF, Home: 0xFF50, ArrowLeft: 0xFF51, ArrowUp: 0xFF52,
  ArrowRight: 0xFF53, ArrowDown: 0xFF54, PageUp: 0xFF55, PageDown: 0xFF56, End: 0xFF57, Insert: 0xFF63
};
for (let i = 1; i <= 12; i++) SPECIAL['F' + i] = 0xFFBD + i;

/* ---------------------------------------------------------------- trạng thái */
let RFB = null, rfb = null, connTimer = null, slowT = null, fails = 0, everConnected = false, panelOpen = null;
let scale = store.get('scale2', 'auto'); if (!SCALES.some(s => s.id === scale)) scale = 'auto';
let ime = store.get('ime2', 'stream'); if (!IMES.some(s => s.id === ime)) ime = 'stream';
let clipOn = store.get('clip', true), viewOnly = false, keepOn = store.get('keep', true), panelHid = false, permOK = false;
let resW = 0, resH = 0;
const coarse = matchMedia('(pointer:coarse)').matches;

/* ---------------------------------------------------------------- tiện ích UI */
let toastT;
function toast(t, ms = 1800) { const e = $('#toast'); e.textContent = t; e.classList.add('show'); clearTimeout(toastT); toastT = setTimeout(() => e.classList.remove('show'), ms); }
function setStatus(t, cls) {
  cls = cls || 'warn'; $('#st').className = 'st ' + cls; $('#stT').textContent = t; $('#bStat').className = 'db ' + cls; $('#bStat').dataset.tip = t; $('#handle').className = cls;
}
const mark = (i, s) => { $('#s' + i).className = s; };
const sub = t => { $('#sub').textContent = t; };
function fatal(title, msg) { $('#splash').classList.remove('hide'); $('#spin').hidden = true; $('#err').hidden = false; $('#errT').textContent = title; $('#errM').textContent = msg; sub('Có lỗi xảy ra'); }
const toB64 = buf => { const u = new Uint8Array(buf); let s = ''; for (let i = 0; i < u.length; i += 0x8000) s += String.fromCharCode.apply(null, u.subarray(i, i + 0x8000)); return btoa(s); };
const fromB64 = b => Uint8Array.from(atob(b), c => c.charCodeAt(0));
async function sha1(buf) { const d = await crypto.subtle.digest('SHA-1', buf); return [...new Uint8Array(d)].map(b => b.toString(16).padStart(2, '0')).join(''); }
async function api(path, body) {
  const r = await fetch(path, body === undefined ? { cache: 'no-store', headers: { 'X-VPS-Src': 'ui' } } : { method: 'POST', headers: { 'Content-Type': 'application/json', 'X-VPS-Src': 'ui' }, body: JSON.stringify(body) });
  return r.json();
}
const focusRemote = () => { if ((ime === 'stream' && !coarse) || (coarse && sinkWanted)) sink.focus({ preventScroll: true }); else rfb && rfb.focus(); };
// nút bấm không cướp focus của màn hình điều khiển
document.addEventListener('mousedown', e => { if (e.target.closest('#dock button, .chip, .opt, .sw, .btn, .x, .seg button, .swatch')) e.preventDefault(); });

/* ---------------------------------------------------------------- THANH CÔNG CỤ (dock) + bảng cài đặt */
const TITLES = { res: 'Hiển thị', perf: 'Hiệu năng', audio: 'Âm thanh', clip: 'Clipboard', kbd: 'Bàn phím', apps: 'Ứng dụng', util: 'Phiên & hệ thống', custom: 'Tùy biến giao diện' };
const TOOLS = {
  res: { t: 'Hiển thị', i: 'monitor', tab: true }, perf: { t: 'Hiệu năng', i: 'gauge', tab: true }, audio: { t: 'Âm thanh', i: 'volume', tab: true },
  clip: { t: 'Clipboard', i: 'clip', tab: true }, kbd: { t: 'Bàn phím', i: 'kbd', tab: true }, apps: { t: 'Ứng dụng', i: 'grid', tab: true },
  util: { t: 'Hệ thống', i: 'sliders', tab: true }, chrome: { t: 'Chrome', i: 'globe', run: () => launch('chrome', 'Chrome') },
  shot: { t: 'Chụp ảnh', i: 'camera', run: () => screenshot() }, reconnect: { t: 'Kết nối lại', i: 'refresh', run: () => reconnect() },
  fs: { t: 'Toàn màn hình', i: 'max', run: () => toggleFs() }
};
const UI_DEF = { side: 'right', delay: 5, pinned: false, reserve: true, outside: true, trigger: 'click', hop: 75, pos: .5, style: 'float', size: 'm', labels: false, alpha: 96, theme: 'dark', accent: '#4c8dff', order: Object.keys(TOOLS), off: ['shot'] };
const SIDES = ['left', 'right', 'top', 'bottom'];
const ACCENTS = ['#4c8dff', '#2fb59a', '#8b7cf6', '#e8713c', '#d95c8a', '#c9a227'];
function loadUi() {
  const u = Object.assign({}, UI_DEF, store.get('ui1', {}));
  if (!SIDES.includes(u.side)) u.side = 'right';
  if (![3, 5, 10, 30].includes(u.delay)) u.delay = 5;
  if (!/^#[0-9a-f]{6}$/i.test(u.accent)) u.accent = UI_DEF.accent;
  const known = Array.isArray(u.order) ? u.order.filter((k, n, a) => TOOLS[k] && a.indexOf(k) === n) : [];
  u.order = known.concat(UI_DEF.order.filter(k => !known.includes(k)));
  u.off = Array.isArray(u.off) ? u.off : [];
  u.pos = Math.min(1, Math.max(0, +u.pos || 0));
  return u;
}
let ui = loadUi();
const saveUi = () => store.set('ui1', ui);
const dock = $('#dock'), drawer = $('#drawer'), handle = $('#handle'), tip = $('#tip');
let dockOpen = false, idleT = null, overUI = new Set(), hoverT = null, edgeT = null, drag = null, holdModal = false;

const typing = () => { const a = document.activeElement; return !!a && drawer.contains(a) && a.matches('textarea,select,input:not([type=range]):not([type=color])'); };
function armIdle() {
  clearTimeout(idleT);
  if (!dockOpen || ui.pinned) return;
  idleT = setTimeout(() => { if (overUI.size || drag || holdModal || typing()) armIdle(); else closeDock(); }, ui.delay * 1000);
}
function openDock() { dockOpen = true; document.body.classList.add('dock-open'); measureDock(); armIdle(); }
function closeDock() {
  closePanel(false); tip.hidden = true;
  if (!ui.pinned) { dockOpen = false; document.body.classList.remove('dock-open'); overUI.clear(); clearTimeout(idleT); }
  if (document.activeElement && (dock.contains(document.activeElement) || drawer.contains(document.activeElement))) document.activeElement.blur();
  focusRemote();
}
function openPanel(id) {
  if (!id || id === panelOpen) { closePanel(true); return; }
  panelOpen = id; openDock();
  $$('.panel').forEach(p => p.classList.toggle('on', p.id === 'p-' + id));
  $$('#dock [data-tab]').forEach(b => b.classList.toggle('on', b.dataset.tab === id));
  $('#dTitle').textContent = TITLES[id]; drawer.classList.add('on'); drawer.querySelector('.body').scrollTop = 0;
  if (id === 'res') { syncRes(); paintRes(); }
  if (id === 'perf') paintPerf();
  if (id === 'util') { refreshPanel(); paintKa(); extStart(); paintSys(); }
  if (id === 'clip') paintClip();
  if (id === 'audio') { paintAudio(); paintSys(); listDevices(); }
  if (id === 'custom') paintUi();
}
function closePanel(refocus) {
  if (!panelOpen) return;
  panelOpen = null; drawer.classList.remove('on'); overUI.delete(drawer);
  $$('#dock [data-tab]').forEach(b => b.classList.remove('on'));
  armIdle(); if (refocus) focusRemote();
}
function measureDock() {
  document.documentElement.style.setProperty('--dw', (dock.offsetWidth + (ui.style === 'float' ? 10 : 0)) + 'px');
  document.documentElement.style.setProperty('--dh', (dock.offsetHeight + (ui.style === 'float' ? 10 : 0)) + 'px');
  const st = $('#stage').style; st.left = st.right = st.top = st.bottom = '0px';
  if (ui.pinned && ui.reserve) st[ui.side] = (ui.side === 'left' || ui.side === 'right' ? dock.offsetWidth : dock.offsetHeight) + (ui.style === 'float' ? 20 : 0) + 'px';
}
function buildDock() {
  $('#dockTools').innerHTML = ui.order.filter(k => !ui.off.includes(k)).map(k => { const t = TOOLS[k]; return `<button class="db" ${t.tab ? `data-tab="${k}"` : `data-run="${k}"`} data-tip="${t.t}">${svg(t.i)}<span>${t.t}</span></button>`; }).join('');
  $$('#dock [data-tab]').forEach(b => b.classList.toggle('on', b.dataset.tab === panelOpen));
  paintFs();
}
function applyUi() {
  const b = document.body, r = document.documentElement;
  b.dataset.side = ui.side; b.dataset.style = ui.style; b.classList.toggle('labels', ui.labels);
  r.dataset.theme = ui.theme;
  const size = { s: [36, 17], m: [42, 19], l: [50, 23] }[ui.size] || [42, 19];
  const n = parseInt(ui.accent.slice(1), 16), lum = (.299 * (n >> 16) + .587 * ((n >> 8) & 255) + .114 * (n & 255));
  for (const [k, v] of [['--accent', ui.accent], ['--on-accent', lum > 165 ? '#101114' : '#fff'], ['--btn', size[0] + 'px'], ['--ico', size[1] + 'px'], ['--alpha', ui.alpha / 100], ['--hop', ui.hop / 100], ['--pos', ui.pos]]) r.style.setProperty(k, v);
  $('#bPin').classList.toggle('on', ui.pinned);
  const arrow = { right: 0, left: 180, bottom: 90, top: -90 }[ui.side]; $('#hideIco').style.transform = `rotate(${arrow}deg)`;
  if (ui.pinned) { dockOpen = true; b.classList.add('dock-open'); }
  buildDock(); requestAnimationFrame(measureDock); setTimeout(measureDock, 260); armIdle();
}
const SEGS = {
  uiSide: ['side', [['left', 'Trái'], ['right', 'Phải'], ['top', 'Trên'], ['bottom', 'Dưới']]],
  uiDelay: ['delay', [[3, '3 giây'], [5, '5 giây'], [10, '10 giây'], [30, '30 giây']]],
  uiTrig: ['trigger', [['click', 'Bấm'], ['hover', 'Rê chuột'], ['edge', 'Chạm mép']]],
  uiStyle: ['style', [['float', 'Nổi'], ['edge', 'Dính mép']]],
  uiSize: ['size', [['s', 'Nhỏ'], ['m', 'Vừa'], ['l', 'Lớn']]],
  uiTheme: ['theme', [['dark', 'Tối'], ['light', 'Sáng']]]
};
function paintUi() {
  for (const [id, [key, list]] of Object.entries(SEGS)) $('#' + id).innerHTML = list.map(([v, t]) => `<button class="${ui[key] === v ? 'on' : ''}" data-v="${v}">${t}</button>`).join('');
  sw('#swPin', ui.pinned); sw('#swReserve', ui.reserve); sw('#swOutside', ui.outside); sw('#swLabels', ui.labels);
  for (const [id, key] of [['uiHop', 'hop'], ['uiAlpha', 'alpha']]) { const e = $('#' + id); e.value = ui[key]; $('#' + id + 'v').textContent = ui[key] + '%'; fillRange(e); }
  $('#uiAccent').innerHTML = ACCENTS.map(c => `<button class="swatch ${c === ui.accent ? 'on' : ''}" style="background:${c}" data-c="${c}" aria-label="Màu ${c}"></button>`).join('') + `<input type="color" id="uiColor" value="${ui.accent}" aria-label="Màu tự chọn">`;
  $('#uiTools').innerHTML = ui.order.map((k, n) => `<div class="tl" data-k="${k}">${svg(TOOLS[k].i)}<b>${TOOLS[k].t}</b><button class="x" data-mv="-1" aria-label="Đưa lên" ${n ? '' : 'disabled'}>${svg('up')}</button><button class="x" data-mv="1" aria-label="Đưa xuống" ${n < ui.order.length - 1 ? '' : 'disabled'}>${svg('down')}</button><button class="sw ${ui.off.includes(k) ? '' : 'on'}" role="switch" aria-label="Hiện ${TOOLS[k].t}"></button></div>`).join('');
}
function setUi(patch) { Object.assign(ui, patch); saveUi(); applyUi(); if (panelOpen === 'custom') paintUi(); }
for (const [id, [key, list]] of Object.entries(SEGS)) $('#' + id).onclick = e => { const b = e.target.closest('[data-v]'); if (b) setUi({ [key]: list.find(([v]) => String(v) === b.dataset.v)[0] }); };
$('#swPin').onclick = $('#bPin').onclick = () => { setUi({ pinned: !ui.pinned }); toast(ui.pinned ? 'Đã ghim thanh công cụ' : `Thanh công cụ sẽ tự đóng sau ${ui.delay} giây`); };
$('#swReserve').onclick = () => setUi({ reserve: !ui.reserve });
$('#swOutside').onclick = () => setUi({ outside: !ui.outside });
$('#swLabels').onclick = () => setUi({ labels: !ui.labels });
$('#uiHop').oninput = e => { setUi({ hop: +e.target.value }); };
$('#uiAlpha').oninput = e => { setUi({ alpha: +e.target.value }); };
$('#uiAccent').onclick = e => { const b = e.target.closest('[data-c]'); if (b) setUi({ accent: b.dataset.c }); };
$('#uiAccent').onchange = e => { if (e.target.id === 'uiColor') setUi({ accent: e.target.value }); };
$('#uiTools').onclick = e => {
  const row = e.target.closest('[data-k]'); if (!row) return; const k = row.dataset.k, mv = e.target.closest('[data-mv]');
  if (mv) { const o = ui.order.slice(), n = o.indexOf(k), m = n + +mv.dataset.mv; if (m < 0 || m >= o.length) return; [o[n], o[m]] = [o[m], o[n]]; setUi({ order: o }); }
  else if (e.target.closest('.sw')) setUi({ off: ui.off.includes(k) ? ui.off.filter(x => x !== k) : ui.off.concat(k) });
};
$('#uiReset').onclick = () => { ui = Object.assign({}, UI_DEF, { order: UI_DEF.order.slice(), off: UI_DEF.off.slice() }); setUi({}); toast('Đã khôi phục giao diện mặc định'); };

dock.addEventListener('click', e => {
  const b = e.target.closest('.db'); if (!b) return;
  tip.hidden = true;
  if (b.dataset.tab) openPanel(b.dataset.tab);
  else if (b.dataset.run) { TOOLS[b.dataset.run].run(); if (b.dataset.run !== 'fs') focusRemote(); }
});
$('#bHide').onclick = () => { if (ui.pinned) { ui.pinned = false; saveUi(); applyUi(); } closeDock(); };
$('#dClose').onclick = () => closePanel(true);
for (const el of [dock, drawer]) {
  el.addEventListener('pointerenter', e => { if (e.pointerType === 'mouse') { overUI.add(el); armIdle(); } });
  el.addEventListener('pointerleave', e => { overUI.delete(el); tip.hidden = true; armIdle(); });
  for (const ev of ['pointerdown', 'pointermove', 'wheel', 'keydown', 'input', 'focusout', 'touchmove']) el.addEventListener(ev, armIdle, { passive: true });
}
drawer.querySelector('.body').addEventListener('scroll', armIdle, { passive: true });
drawer.addEventListener('change', e => { if (e.target.matches('select')) e.target.blur(); });
dock.addEventListener('pointerover', e => {
  const b = e.target.closest('[data-tip]'); if (!b || e.pointerType !== 'mouse' || (ui.labels && b.id !== 'bStat') || panelOpen) { tip.hidden = true; return; }
  tip.textContent = b.dataset.tip; tip.hidden = false;
  const r = b.getBoundingClientRect(), w = tip.offsetWidth, h = tip.offsetHeight, cx = r.left + r.width / 2 - w / 2, cy = r.top + r.height / 2 - h / 2;
  const [x, y] = { right: [r.left - w - 12, cy], left: [r.right + 12, cy], top: [cx, r.bottom + 12], bottom: [cx, r.top - h - 12] }[ui.side];
  tip.style.left = Math.max(4, Math.min(innerWidth - w - 4, x)) + 'px'; tip.style.top = Math.max(4, Math.min(innerHeight - h - 4, y)) + 'px';
});
// noVNC chặn sự kiện chuột nổi bọt trên canvas, nên mọi lắng nghe bên ngoài dock phải dùng pha capture
addEventListener('pointerdown', e => {
  if (dock.contains(e.target) || drawer.contains(e.target) || handle.contains(e.target)) return;
  overUI.clear();
  if (ui.outside && $('#stage').contains(e.target) && (dockOpen || panelOpen)) closeDock();
}, true);
addEventListener('mousemove', e => {
  if (ui.trigger !== 'edge' || dockOpen || e.buttons) { clearTimeout(edgeT); edgeT = null; return; }
  const d = { left: e.clientX, right: innerWidth - 1 - e.clientX, top: e.clientY, bottom: innerHeight - 1 - e.clientY }[ui.side];
  if (d <= 2) { if (!edgeT) edgeT = setTimeout(() => { edgeT = null; openDock(); setTimeout(nudgeAway, 240); }, 350); }
  else { clearTimeout(edgeT); edgeT = null; }
}, true);
handle.addEventListener('pointerdown', e => { e.preventDefault(); handle.setPointerCapture(e.pointerId); drag = { x: e.clientX, y: e.clientY, moved: false }; clearTimeout(hoverT); });
handle.addEventListener('pointermove', e => {
  if (!drag) return;
  if (!drag.moved && Math.hypot(e.clientX - drag.x, e.clientY - drag.y) < 8) return;
  drag.moved = true;
  const d = { left: e.clientX, right: innerWidth - e.clientX, top: e.clientY, bottom: innerHeight - e.clientY };
  const side = SIDES.reduce((a, b) => d[b] < d[a] ? b : a, ui.side);
  const vert = side === 'left' || side === 'right';
  ui.side = side; ui.pos = Math.min(1, Math.max(0, ((vert ? e.clientY : e.clientX) - 32) / Math.max(1, (vert ? innerHeight : innerWidth) - 64)));
  document.body.dataset.side = side; document.documentElement.style.setProperty('--pos', ui.pos);
});
handle.addEventListener('pointerup', () => { const d = drag; drag = null; if (!d) return; if (d.moved) { saveUi(); applyUi(); if (panelOpen === 'custom') paintUi(); } else openDock(); });
handle.addEventListener('pointercancel', () => { drag = null; });
handle.addEventListener('click', e => { if (e.detail === 0) openDock(); });   // bàn phím
handle.addEventListener('mouseenter', () => { if (ui.trigger !== 'click') hoverT = setTimeout(openDock, 250); });
handle.addEventListener('mouseleave', () => clearTimeout(hoverT));
addEventListener('keydown', e => {
  if (e.key === 'Escape' && panelOpen) { e.preventDefault(); e.stopPropagation(); closePanel(true); }
  if (e.ctrlKey && e.altKey && !e.shiftKey && e.code === 'KeyM') { e.preventDefault(); e.stopPropagation(); if (dockOpen) { if (ui.pinned) { ui.pinned = false; saveUi(); applyUi(); } closeDock(); } else openDock(); }
}, true);
addEventListener('resize', () => requestAnimationFrame(measureDock));

/* ---------------------------------------------------------------- áp cấu hình */
function applyScale() {
  if (!rfb) return;
  rfb.scaleViewport = scale === 'fit' || scale === 'auto'; rfb.resizeSession = scale === 'remote';
  rfb.clipViewport = false; rfb.dragViewport = false;
  if (scale === 'auto') autoFit(true);
}
function applyQual() { if (rfb) { rfb.qualityLevel = perf.q; rfb.compressionLevel = perf.c; } }
function paintRes() {
  $('#scaleOpts').innerHTML = SCALES.map(s => `<button class="opt ${s.id === scale ? 'on' : ''}" data-s="${s.id}"><span class="r"></span><span><b>${s.t}</b><small>${s.d}</small></span></button>`).join('');
  $('#presets').innerHTML = RES.map(([w, h, t]) => `<button class="chip ${w === resW && h === resH ? 'on' : ''}" data-r="${w}x${h}"><b>${w}×${h}</b><small>${t}</small></button>`).join('');
  $('#cw').value = resW || ''; $('#ch').value = resH || '';
  $('#vpInfo').textContent = `Khung trình duyệt: ${Math.round($('#stage').clientWidth / 2) * 2} × ${Math.round($('#stage').clientHeight / 2) * 2}`;
  const lbl = { auto: 'Auto', fit: 'Fit', remote: '1:1', native: 'Gốc' }[scale];
  $('#resTxt').textContent = resW ? `${resW} × ${resH} (${lbl})` : '';
  if (panelOpen === 'perf') paintPerf();
}
async function syncRes() { try { const j = await api('/api/display'); if (j.ok) { resW = j.width; resH = j.height; paintRes(); } } catch (e) {} }
async function setRes(w, h) {
  if (scale === 'remote' || scale === 'auto') { scale = 'fit'; store.set('scale2', scale); applyScale(); toast('Chuyển sang “Giữ tỉ lệ” để giữ độ phân giải cố định'); }
  try { const j = await api('/api/display', { width: w, height: h }); if (j.ok) { resW = j.width; resH = j.height; toast(`Đã đặt ${j.width}×${j.height}`); } else toast('Không đổi được độ phân giải'); } catch (e) { toast('Lỗi máy chủ'); }
  paintRes();
}
$('#scaleOpts').onclick = e => { const b = e.target.closest('[data-s]'); if (!b) return; scale = b.dataset.s; store.set('scale2', scale); applyScale(); paintRes(); if (scale === 'remote') setTimeout(syncRes, 1200); };
$('#presets').onclick = e => { const b = e.target.closest('[data-r]'); if (!b) return; const [w, h] = b.dataset.r.split('x').map(Number); setRes(w, h); };
$('#cApply').onclick = () => { const w = parseInt($('#cw').value, 10), h = parseInt($('#ch').value, 10); if (w >= 640 && h >= 480) setRes(w, h); else toast('Tối thiểu 640 × 480'); };

/* ---------------------------------------------------------------- HIỆU NĂNG & TỰ ĐỘNG VỪA KHÍT */
const PROFILES = {
  ultra: { t: 'Siêu nét', q: 9, c: 0, cap: 'none', d: 'LAN / mạng rất tốt: nét tối đa, tốn băng thông nhất.' },
  high: { t: 'Nét cao', q: 8, c: 1, cap: 'fhd', d: 'Mạng tốt: hình rất nét, vẫn khá mượt.' },
  balanced: { t: 'Cân bằng', q: 6, c: 4, cap: 'fhd', d: 'Khuyên dùng: mượt và đủ nét qua tunnel Cloudflare.' },
  low: { t: 'Tiết kiệm', q: 3, c: 7, cap: 'hd', d: 'Mạng yếu / 4G: ít dữ liệu hơn, giảm lag rõ rệt.' },
  min: { t: 'Siêu tiết kiệm', q: 1, c: 9, cap: 'qhd', d: 'Mạng rất chậm: ưu tiên phản hồi nhanh, hình hơi mềm.' }
};
const LADDER = ['ultra', 'high', 'balanced', 'low', 'min'];
const CAPS = {
  none: { t: 'Gốc', s: 'tối đa', w: 0, h: 0 }, fhd: { t: '1080p', s: '1920×1080', w: 1920, h: 1080 },
  hd9: { t: '900p', s: '1600×900', w: 1600, h: 900 }, hd: { t: '720p', s: '1280×720', w: 1280, h: 720 }, qhd: { t: '540p', s: '960×540', w: 960, h: 540 }
};
const FPSES = [15, 24, 30, 45, 60];
const PERF_DEF = { profile: 'balanced', base: 'balanced', q: 6, c: 4, cap: 'fhd', fps: 60, adapt: false };
const clamp9 = v => { v = parseInt(v, 10); return Number.isFinite(v) ? Math.min(9, Math.max(0, v)) : 6; };
let perf = Object.assign({}, PERF_DEF, store.get('perf2', {}));
if (!FPSES.includes(perf.fps)) perf.fps = 60;
if (!CAPS[perf.cap]) perf.cap = 'fhd';
if (!PROFILES[perf.base]) perf.base = 'balanced';
perf.q = clamp9(perf.q); perf.c = clamp9(perf.c);
if (perf.adapt) { const p = PROFILES[perf.base]; perf.q = p.q; perf.c = p.c; perf.cap = p.cap; perf.profile = perf.base; }
let adIdx = LADDER.indexOf(perf.base), adEma = 0, adGood = 0, adLast = 0, fpsState = '', fpsWarned = false;
const savePerf = () => store.set('perf2', perf);
function syncProfileName() { perf.profile = LADDER.find(k => PROFILES[k].q === perf.q && PROFILES[k].c === perf.c && PROFILES[k].cap === perf.cap) || 'custom'; }

function setProfile(id) {
  const p = PROFILES[id]; if (!p) return;
  perf.profile = id; perf.q = p.q; perf.c = p.c; perf.cap = p.cap; perf.base = id; adIdx = LADDER.indexOf(id);
  savePerf(); applyQual(); autoFit(true); paintPerf(); toast('Cấu hình: ' + p.t);
}
async function applyFps() {
  try { const j = await api('/api/perf', { fps: perf.fps }); fpsState = j.ok ? 'ok' : 'fail'; } catch (e) { fpsState = 'fail'; }
  paintPerf();
  if (fpsState === 'fail' && !fpsWarned) { fpsWarned = true; toast('Máy chủ chưa đổi được FPS (thiếu tigervnc-tools)', 4500); }
}
function paintPerf() {
  const pg = $('#pfProfiles'); if (!pg) return;
  pg.innerHTML = LADDER.map(k => `<button class="chip ${k === perf.profile ? 'on' : ''}" data-p="${k}">${PROFILES[k].t}</button>`).join('')
    + `<button class="chip ${perf.profile === 'custom' ? 'on' : ''}" data-p="custom" style="opacity:${perf.profile === 'custom' ? 1 : .5}">Tùy chỉnh</button>`;
  $('#pfDesc').textContent = perf.profile === 'custom' ? 'Tùy chỉnh: bạn đang tự đặt chất lượng / nén / giới hạn độ phân giải.' : PROFILES[perf.profile].d;
  $('#pfFps').innerHTML = FPSES.map(n => `<button class="${n === perf.fps ? 'on' : ''}" data-f="${n}">${n}${n === 60 ? '<small>mặc định</small>' : ''}</button>`).join('');
  const fn = $('#pfFpsNote');
  fn.className = 'hint ' + (fpsState === 'fail' ? 'bad' : fpsState === 'ok' ? 'ok' : '');
  fn.textContent = fpsState === 'fail' ? 'Máy chủ chưa đổi được FPS. Cài tigervnc-tools rồi chạy: bash vps.sh reinstall' : fpsState === 'ok' ? 'Đã áp dụng trên máy chủ. FPS thấp = ít dữ liệu, đỡ lag khi mạng yếu.' : 'FPS thấp = ít dữ liệu, đỡ lag khi mạng yếu.';
  for (const [r, v, k] of [['#rq', '#rqv', 'q'], ['#rc', '#rcv', 'c']]) { $(r).value = perf[k]; $(v).textContent = perf[k]; fillRange($(r)); }
  $('#pfCap').innerHTML = Object.entries(CAPS).map(([k, v]) => `<button class="${k === perf.cap ? 'on' : ''}" data-c="${k}">${v.t}<small>${v.s}</small></button>`).join('');
  $('#pfCapNote').textContent = scale === 'auto' ? 'Desktop tự co theo cửa sổ nhưng không vượt mức này – giảm mức này là cách bớt lag hiệu quả nhất.' : 'Chỉ có tác dụng ở chế độ “Tự động vừa khít” (mục Hiển thị).';
  sw('#swAdapt', perf.adapt);
  $('#pfFpsT').textContent = perf.fps; $('#pfRes').textContent = resW ? `${resW}×${resH}` : '—';
}
$('#pfProfiles').onclick = e => { const b = e.target.closest('[data-p]'); if (b && b.dataset.p !== 'custom') setProfile(b.dataset.p); };
$('#pfFps').onclick = e => { const b = e.target.closest('[data-f]'); if (!b) return; perf.fps = +b.dataset.f; savePerf(); applyFps(); paintPerf(); toast('FPS: ' + perf.fps); };
$('#pfCap').onclick = e => { const b = e.target.closest('[data-c]'); if (!b) return; perf.cap = b.dataset.c; syncProfileName(); savePerf(); autoFit(true); paintPerf(); };
$('#rq').oninput = e => { perf.q = clamp9(e.target.value); syncProfileName(); savePerf(); applyQual(); paintPerf(); };
$('#rc').oninput = e => { perf.c = clamp9(e.target.value); syncProfileName(); savePerf(); applyQual(); paintPerf(); };
$('#swAdapt').onclick = () => {
  perf.adapt = !perf.adapt;
  if (perf.adapt) { perf.base = PROFILES[perf.profile] ? perf.profile : 'balanced'; adIdx = LADDER.indexOf(perf.base); adEma = 0; adGood = 0; }
  savePerf(); paintPerf(); toast(perf.adapt ? 'Đã bật tự điều chỉnh theo độ trễ' : 'Đã tắt tự điều chỉnh');
};
$('#pfReset').onclick = () => { perf = Object.assign({}, PERF_DEF); adIdx = LADDER.indexOf('balanced'); savePerf(); applyQual(); applyFps(); autoFit(true); paintPerf(); toast('Đã về mặc định: 60 FPS · Cân bằng'); };

// tự hạ / nâng cấu hình theo ping (không đụng tới FPS)
function adaptTick(ms) {
  if (!perf.adapt) return;
  adEma = adEma ? adEma * 0.6 + ms * 0.4 : ms;
  const now = Date.now(), base = LADDER.indexOf(perf.base);
  const go = () => { const p = PROFILES[LADDER[adIdx]]; perf.profile = LADDER[adIdx]; perf.q = p.q; perf.c = p.c; perf.cap = p.cap; applyQual(); autoFit(true); paintPerf(); };
  if (adEma > 320 && adIdx < LADDER.length - 1 && now - adLast > 10000) { adIdx++; adLast = now; adGood = 0; go(); toast('Mạng chậm → giảm xuống: ' + PROFILES[LADDER[adIdx]].t); }
  else if (adEma < 110) { if (++adGood >= 5 && adIdx > base && now - adLast > 10000) { adIdx--; adLast = now; adGood = 0; go(); toast('Mạng ổn → nâng lên: ' + PROFILES[LADDER[adIdx]].t); } }
  else adGood = 0;
}

// Tự động vừa khít: độ phân giải desktop luôn theo đúng khung hiển thị (có giới hạn), trình duyệt chỉ co giãn nhẹ -> không viền đen
let fitT = null, fitBusy = false, fitAgain = false;
function fitTarget() {
  const st = $('#stage'); let w = st.clientWidth, h = st.clientHeight; if (!w || !h) return null;
  const cap = CAPS[perf.cap];
  if (cap && cap.w) { const s = Math.min(1, cap.w / Math.max(w, h), cap.h / Math.min(w, h)); w *= s; h *= s; }
  const up = Math.max(1, 640 / w, 480 / h); w *= up; h *= up;
  return [Math.round(w / 2) * 2, Math.round(h / 2) * 2];
}
function autoFit(force) {
  if (scale !== 'auto' || !rfb) return;
  clearTimeout(fitT);
  fitT = setTimeout(async () => {
    if (scale !== 'auto' || !rfb) return;
    const t = fitTarget(); if (!t) return;
    if (!force && t[0] === resW && t[1] === resH) return;
    if (fitBusy) { fitAgain = true; return; }
    fitBusy = true;
    try { const j = await api('/api/display', { width: t[0], height: t[1] }); if (j.ok) { resW = j.width; resH = j.height; paintRes(); } } catch (e) {}
    fitBusy = false;
    if (fitAgain) { fitAgain = false; autoFit(); }
  }, force ? 0 : 350);
}
new ResizeObserver(() => autoFit()).observe($('#stage'));
addEventListener('resize', () => autoFit());
document.addEventListener('fullscreenchange', () => { autoFit(); setTimeout(() => autoFit(true), 700); });
// lưới an toàn: nếu tỉ lệ desktop lệch khung (viền đen) thì tự khớp lại
setInterval(() => { if (scale !== 'auto' || !rfb || !resW || fitBusy) return; const t = fitTarget(); if (t && Math.abs(t[0] / t[1] - resW / resH) > 0.01) autoFit(true); }, 4000);

/* ---------------------------------------------------------------- kết nối */
async function loadCore() {
  $('#err').hidden = true; $('#spin').hidden = false; mark(1, 'run'); sub('Đang tải lõi noVNC…');
  try { RFB = (await import('./core/rfb.js')).default; mark(1, 'done'); return true; }
  catch (e) { console.error(e); mark(1, 'err'); fatal('Không tải được lõi noVNC', 'Trong terminal chạy: bash vps.sh fix-novnc rồi bấm “Thử lại”.'); return false; }
}
const scheduleConnect = ms => { clearTimeout(connTimer); connTimer = setTimeout(connect, ms); };
function connect() {
  if (!RFB || rfb) return;
  clearTimeout(slowT);
  if (!everConnected) { mark(2, 'run'); mark(3, ''); sub('Đang kết nối tới máy chủ…'); }
  setStatus('Đang kết nối VNC…', 'warn');
  const url = (location.protocol === 'https:' ? 'wss://' : 'ws://') + location.host + '/websockify';
  try { rfb = new RFB($('#stage'), url, { wsProtocols: ['binary'], shared: true }); } catch (e) { rfb = null; fails++; scheduleConnect(2000); return; }
  rfb.background = '#080B10'; rfb.showDotCursor = false; rfb.viewOnly = viewOnly; rfb.focusOnClick = ime !== 'stream' || coarse;
  applyScale(); applyQual();
  slowT = setTimeout(() => sub('Lâu hơn bình thường… vẫn đang thử, bạn đợi chút nhé.'), 15000);
  rfb.addEventListener('connect', () => {
    clearTimeout(slowT); fails = 0; everConnected = true; mark(2, 'done'); mark(3, 'done');
    setStatus('Đã kết nối', 'ok'); $('#splash').classList.add('hide'); $('#recon').hidden = true;
    api('/api/keymap', {}).catch(() => {}); syncRes().then(() => autoFit(true)); applyFps(); focusRemote();
    if (!store.get('hinted3', false)) { store.set('hinted3', true); toast('Gõ bằng UniKey hoặc bộ gõ trên máy bạn. Muốn dùng Telex/VNI của web: mục “Bàn phím”', 6000); }
  });
  rfb.addEventListener('disconnect', () => {
    clearTimeout(slowT); rfb = null; fails++; releaseAll();
    setStatus('Mất kết nối – đang thử lại…', 'bad');
    if (everConnected) $('#recon').hidden = false; else { mark(2, 'err'); sub('Mất kết nối – đang thử lại…'); $('#splash').classList.remove('hide'); }
    scheduleConnect(Math.min(800 * 2 ** Math.min(fails, 3), 6000));
  });
  rfb.addEventListener('credentialsrequired', () => rfb.sendCredentials({ password: '' }));
}
function reconnect() { if (rfb) rfb.disconnect(); else { fails = 0; scheduleConnect(0); } }
$('#errRe').onclick = async () => { if (await loadCore()) { fails = 0; scheduleConnect(0); } };

/* ---------------------------------------------------------------- toàn màn hình */
async function toggleFs() {
  if (!document.fullscreenElement) {
    try { await document.documentElement.requestFullscreen({ navigationUI: 'hide' }); } catch (e) { toast('Trình duyệt không cho bật toàn màn hình'); }
    try { await navigator.keyboard?.lock?.(['Escape', 'Tab', 'MetaLeft', 'MetaRight', 'AltLeft', 'AltRight', 'KeyW', 'KeyT', 'KeyN']); } catch (e) {}
  } else { try { navigator.keyboard?.unlock?.(); } catch (e) {} try { await document.exitFullscreen(); } catch (e) {} }
  closeDock();
}
function paintFs() {
  const b = $('#dock [data-run="fs"]'); if (!b) return; const on = !!document.fullscreenElement;
  b.innerHTML = svg(on ? 'min' : 'max') + `<span>${on ? 'Thoát' : 'Toàn màn hình'}</span>`; b.dataset.tip = on ? 'Thoát toàn màn hình' : 'Toàn màn hình';
}
document.addEventListener('fullscreenchange', paintFs);
/* Khi chuột rời màn hình ảo (sang thanh công cụ web / ra ngoài trình duyệt) VNC không còn nhận chuyển động,
   con trỏ từ xa kẹt ở mép -> panel XFCE tự bật mà không tự đóng. Đẩy con trỏ từ xa vào giữa màn hình. */
let lastEdge = false, awayT = null;
function nudgeAway() {
  try {
    const cv = document.querySelector('#stage canvas'); if (!cv || !rfb) return;
    const r = cv.getBoundingClientRect();
    cv.dispatchEvent(new MouseEvent('mousemove', { bubbles: true, cancelable: true, buttons: 0,
      clientX: r.left + r.width / 2, clientY: r.top + r.height / 2 }));
    lastEdge = false;
  } catch (e) {}
}
(() => {
  const st = $('#stage');
  st.addEventListener('mousemove', e => {
    if (!e.isTrusted) return;
    const cv = st.querySelector('canvas'); if (!cv) return;
    const r = cv.getBoundingClientRect(), E = 48;
    lastEdge = e.clientX - r.left < E || r.right - e.clientX < E || e.clientY - r.top < E || r.bottom - e.clientY < E;
  }, true);
  st.addEventListener('mouseenter', () => clearTimeout(awayT));
  st.addEventListener('mouseleave', e => {
    if (e.buttons || !lastEdge) return;
    clearTimeout(awayT); awayT = setTimeout(nudgeAway, 150);
  });
})();
/* ---------------------------------------------------------------- BÀN PHÍM */
const sink = $('#sink'); let sinkWanted = false;
const held = new Set();                       // phím giữ (sticky)
const stage = $('#stage');
const rkey = (sym, code, down) => rfb && rfb.sendKey(sym, code, down);
const tap = (sym, code) => { rkey(sym, code, true); rkey(sym, code, false); };
function keysymOf(ch) { const cp = ch.codePointAt(0); return (cp >= 0x20 && cp < 0x7f) || (cp >= 0xa0 && cp <= 0xff) ? cp : 0x1000000 + cp; }
function typeChar(ch) { if (ch === '\n') tap(0xFF0D, 'Enter'); else if (ch === '\t') tap(0xFF09, 'Tab'); else rfb && rfb.sendKey(keysymOf(ch), null); }
async function typeText(s) { for (const ch of s) { typeChar(ch); if (s.length > 200) await sleep(2); } }
function releaseAll() {
  held.forEach(n => rkey(KS[n][0], KS[n][1], false)); held.clear(); paintMods();
  releasePressed();
  if (rfb) ['Ctrl', 'Alt', 'Shift', 'Super'].forEach(n => rkey(KS[n][0], KS[n][1], false));
}
function paintMods() { $$('#mods [data-m]').forEach(b => b.classList.toggle('on', held.has(b.dataset.m))); }
function releaseLatched() { if (!held.size) return; held.forEach(n => rkey(KS[n][0], KS[n][1], false)); held.clear(); paintMods(); }
$('#mods').onclick = e => {
  const b = e.target.closest('[data-m]'); if (!b || !rfb) return; const n = b.dataset.m;
  if (held.has(n)) { held.delete(n); rkey(KS[n][0], KS[n][1], false); } else { held.add(n); rkey(KS[n][0], KS[n][1], true); }
  paintMods(); focusRemote();
};
function combo(spec) {
  if (!rfb) return;
  if (spec === 'Ctrl+Alt+Del') { rfb.sendCtrlAltDel(); return; }
  const k = spec.split('+').map(n => KS[n]).filter(Boolean);
  k.forEach(([s, c]) => rkey(s, c, true)); k.slice().reverse().forEach(([s, c]) => rkey(s, c, false));
}
$('#keys').innerHTML = SHORT.map(([k, d]) => `<button class="chip" data-k="${k}"><b>${k.replace('Super', 'Win')}</b><small>${d || '&nbsp;'}</small></button>`).join('');
$('#keys').onclick = e => {
  const b = e.target.closest('[data-k]'); if (!b) return; let k = b.dataset.k;
  combo(k); toast('Đã gửi ' + k.replace('Super', 'Win')); focusRemote();
};
$('#bRel').onclick = () => { releaseAll(); toast('Đã nhả mọi phím'); focusRemote(); };
addEventListener('blur', releaseAll);
document.addEventListener('visibilitychange', () => { if (document.hidden) releaseAll(); });

/* --- bộ gõ trên trình duyệt: Telex/VNI -> gửi ký tự Unicode qua chính kênh VNC --- */
const eng = new VietnameseImeEngine();
const captured = new Set();
function paintIme() {
  $('#imeOpts').innerHTML = IMES.map(s => `<button class="opt ${s.id === ime ? 'on' : ''}" data-ime="${s.id}"><span class="r"></span><span><b>${s.t}</b><small>${s.d}</small></span></button>`).join('');
  $('#imeState').textContent = ime === 'telex' ? 'TELEX' : ime === 'vni' ? 'VNI' : 'bộ gõ máy bạn';
}
$('#imeOpts').onclick = e => {
  const b = e.target.closest('[data-ime]'); if (!b) return; commitSink(); releaseAll(); ime = b.dataset.ime; store.set('ime2', ime); eng.reset(); if (rfb) rfb.focusOnClick = ime !== 'stream' || coarse; paintIme();
  api('/api/keymap', {}).catch(() => {}); toast('Kiểu gõ: ' + IMES.find(s => s.id === ime).t); setTimeout(focusRemote, 0);
};
function onKeyDown(e) {
  if (!rfb || viewOnly) return;
  if (ime !== 'telex' && ime !== 'vni') return;
  if (e.ctrlKey || e.altKey || e.metaKey || e.isComposing || e.key === 'Process') { eng.reset(); return; }
  const k = e.key;
  if (k === 'Backspace') { eng.backspace(); return; }
  if (k.length > 1) { if (k !== 'Shift' && k !== 'CapsLock') eng.reset(); return; }  // Enter, Tab, mũi tên, F1… đi thẳng noVNC
  if (e.repeat) { eng.reset(); return; }
  const cp = k.codePointAt(0);
  if (cp > 127) { eng.reset(); return; }                                              // ký tự lạ: để noVNC xử lý
  const tx = eng.processChar(k, ime);
  if (tx.backspaces === 0 && tx.text === k) return;                                   // gõ bình thường: noVNC lo (giữ nguyên Shift/Caps)
  e.preventDefault(); e.stopImmediatePropagation(); if (e.code) captured.add(e.code);
  api('/api/keymap', {}).catch(() => {});
  for (let i = 0; i < tx.backspaces; i++) tap(0xFF08, 'Backspace');
  typeText(tx.text);
}
function onKeyUp(e) {
  if (e.code && captured.has(e.code)) { captured.delete(e.code); e.preventDefault(); e.stopImmediatePropagation(); }
  else if (held.size && (e.key.length === 1 || e.key === 'Enter')) setTimeout(releaseLatched, 60);
}
stage.addEventListener('keydown', onKeyDown, true);
stage.addEventListener('keyup', onKeyUp, true);
stage.addEventListener('keypress', e => { if (e.code && captured.has(e.code)) { e.preventDefault(); e.stopImmediatePropagation(); } }, true);
stage.addEventListener('pointerdown', () => { eng.reset(); commitSink(); if (ime === 'stream' && !coarse) setTimeout(focusRemote, 0); }, true);
stage.addEventListener('pointerup', () => { if (held.size) setTimeout(releaseLatched, 120); }, true);
setInterval(() => { if (rfb) api('/api/keymap', {}).catch(() => {}); }, 45000);

/* --- TRUYỀN THẲNG (mặc định) + bàn phím điện thoại ---
   Ô nhập ẩn nhận đúng những gì máy bạn tạo ra (UniKey, EVKey, IME hệ điều hành, Gboard…), tự áp
   Backspace/ký tự thay thế tại chỗ, rồi chỉ gửi phần thay đổi sang desktop. Phím điều khiển gửi trực tiếp. */
const HIDDEN_CHARS = /[​‌ ⁠﻿]/g;      // ký tự "mồi" bộ gõ chèn để chặn gợi ý của trình duyệt
const MODKEYS = {
  ShiftLeft: 0xFFE1, ShiftRight: 0xFFE2, ControlLeft: 0xFFE3, ControlRight: 0xFFE4,
  AltLeft: 0xFFE9, AltRight: 0xFFEA, MetaLeft: 0xFFEB, MetaRight: 0xFFEC
};
const NAMED = Object.assign({ ContextMenu: 0xFF67, Pause: 0xFF13, PrintScreen: 0xFF61 }, SPECIAL);
const pressed = new Map();                    // phím đang giữ trên desktop: id -> [keysym, code]
let prev = '', flushT = null;
const sinkText = () => sink.value.replace(HIDDEN_CHARS, '').normalize('NFC');
function sinkClear() { clearTimeout(flushT); flushT = null; sink.value = ''; prev = ''; }
function flush() {
  clearTimeout(flushT); flushT = null;
  if (!rfb || viewOnly) return;
  const a = Array.from(prev), b = Array.from(sinkText()); let i = 0;
  while (i < a.length && i < b.length && a[i] === b[i]) i++;
  for (let n = i; n < a.length; n++) tap(0xFF08, 'Backspace');
  for (const ch of b.slice(i)) typeChar(ch);
  prev = b.join('');
}
// gom các thay đổi sát nhau (xóa rồi gõ lại của bộ gõ) trong 12 ms
const queueFlush = () => { if (!flushT) flushT = setTimeout(() => { flush(); trimSink(); }, 12); };
function trimSink() {                          // giữ ngữ cảnh ngắn, chỉ cắt ở ranh giới từ
  if (composing || sink.value.length < 80 || !/\s$/.test(sink.value)) return;
  sink.value = sink.value.slice(-24); prev = sinkText();
}
function commitSink() { flush(); sinkClear(); }
let composing = false;
sink.addEventListener('compositionstart', () => { composing = true; });
sink.addEventListener('compositionend', () => { composing = false; queueFlush(); });
sink.addEventListener('input', queueFlush);
function down(id, sym, code) { pressed.set(id, [sym, code]); rkey(sym, code, true); }
function up(id) { const k = pressed.get(id); if (!k) return false; pressed.delete(id); rkey(k[0], k[1], false); return true; }
function releasePressed() { [...pressed.keys()].forEach(up); }
sink.addEventListener('keydown', e => {
  if (!rfb || viewOnly) { if (e.key !== 'Tab') e.preventDefault(); return; }
  const k = e.key, id = e.code || k;
  if (k === 'AltGraph') { up('ControlLeft'); up('AltRight'); return; }
  if (e.isComposing || e.keyCode === 229 || k === 'Process' || k === 'Dead' || k === 'Unidentified') {
    if (k === 'Backspace' && !sink.value) { e.preventDefault(); tap(0xFF08, 'Backspace'); }
    return;
  }
  if (k === 'Control' || k === 'Shift' || k === 'Alt' || k === 'Meta') {
    const code = MODKEYS[e.code] ? e.code : k + 'Left';
    if (k !== 'Shift') e.preventDefault();
    if (!e.repeat) { flush(); down(id, MODKEYS[code], code); }
    return;
  }
  if (k === 'CapsLock' || k === 'NumLock' || k === 'ScrollLock') return;         // ký tự đã phản ánh sẵn trạng thái này
  if (k === 'Insert' && e.shiftKey) return;                                     // vài bộ gõ dán qua Shift+Insert: nhận tại chỗ
  const mod = (e.ctrlKey || e.altKey || e.metaKey) && !e.getModifierState('AltGraph');
  if (k === 'Backspace' && !mod && sink.value) return;                          // để ô nhập tự xóa, flush() sẽ gửi
  const text = k.length <= 2 && [...k].length === 1;
  if (text && !mod) return;                                                     // chữ thường: đi qua sự kiện input
  let sym = NAMED[k];
  if (!sym && text) {                                                           // phím tắt: Ctrl+C, Alt+F…
    const m = /^(?:Key([A-Z])|Digit(\d))$/.exec(e.code);
    sym = keysymOf(e.altKey && m ? (m[1] || m[2]).toLowerCase() : e.shiftKey ? k : k.toLowerCase());
  }
  if (!sym) return;
  e.preventDefault(); commitSink(); down(id, sym, e.code || null);
});
sink.addEventListener('keyup', e => {
  if (up(e.code || e.key)) e.preventDefault();
  if (e.key === 'Meta') releasePressed();                                       // macOS không báo nhả phím khi đang giữ Cmd
  if (held.size && (e.key.length === 1 || e.key === 'Enter')) { commitSink(); setTimeout(releaseLatched, 60); }
});
sink.addEventListener('blur', () => { composing = false; flush(); sinkClear(); releasePressed(); });
// tiêu điểm lạc về trang/canvas thì kéo lại trước khi ký tự được chèn
addEventListener('keydown', e => {
  const a = document.activeElement;
  if (ime === 'stream' && rfb && !viewOnly && !coarse && a !== sink && (a === document.body || stage.contains(a))) { e.stopImmediatePropagation(); sink.focus({ preventScroll: true }); }
}, true);
addEventListener('focus', () => { if (document.activeElement === document.body) focusRemote(); });
$('#bSoft').onclick = () => { sinkWanted = true; sinkClear(); closeDock(); sink.focus({ preventScroll: true }); toast('Đã bật bàn phím ảo'); };

/* ---------------------------------------------------------------- ĐỘ TRỄ */
async function ping() {
  if (document.hidden) return; const t = performance.now(), el = $('#lat');
  try { await fetch('/api/ping', { cache: 'no-store', headers: { 'X-VPS-Src': 'ui' } }); const ms = Math.round(performance.now() - t); el.textContent = ms + ' ms'; el.className = 'lat ' + (ms < 120 ? 'ok' : ms < 300 ? 'warn' : 'bad'); $('#statMs').textContent = ms;
    const pp = $('#pfPing'); if (pp) { pp.textContent = ms + ' ms'; $('#tPing').className = 'tile ' + (ms < 120 ? 'ok' : ms < 300 ? 'warn' : 'bad'); }
    adaptTick(ms); }
  catch (e) { el.textContent = 'mất mạng'; el.className = 'lat bad'; $('#statMs').textContent = '!'; }
}
setInterval(ping, 4000);

/* ---------------------------------------------------------------- CLIPBOARD */
const Clip = { hash: '', seq: -1, pending: null, busy: false, last: null };
async function readLocal() {
  const items = await navigator.clipboard.read();
  for (const it of items) {
    if (it.types.includes('image/png')) return { kind: 'image', buf: await (await it.getType('image/png')).arrayBuffer() };
    if (it.types.includes('text/plain')) { const text = await (await it.getType('text/plain')).text(); return { kind: 'text', text, buf: new TextEncoder().encode(text) }; }
  }
  return null;
}
async function pushLocal(force) {
  if ((!clipOn && !force) || Clip.busy || !rfb || !document.hasFocus()) return;
  Clip.busy = true;
  try {
    const c = await readLocal(); if (!c || !c.buf.byteLength) return;
    const h = c.kind[0] + ':' + await sha1(c.buf); if (h === Clip.hash && !force) return; Clip.hash = h;
    const body = c.kind === 'image' ? { type: 'image', data: toB64(c.buf) } : { type: 'text', data: c.text };
    const r = await fetch('/api/clip', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) });
    if (r.ok) { toast(c.kind === 'image' ? 'Ảnh → XFCE' : 'Văn bản → XFCE'); setLast({ type: c.kind, data: c.kind === 'image' ? toB64(c.buf) : c.text }, 'máy bạn'); }
  } catch (e) { if (force) toast('Trình duyệt chặn đọc clipboard'); } finally { Clip.busy = false; }
}
function setLast(j, src) { Clip.last = { type: j.type, data: j.data, at: new Date(), src }; if (panelOpen === 'clip') paintClip(); }
async function writeLocal(j) {
  if (j.type === 'image') await navigator.clipboard.write([new ClipboardItem({ 'image/png': new Blob([fromB64(j.data)], { type: 'image/png' }) })]);
  else await navigator.clipboard.writeText(j.data);
}
async function applyRemote(j) {
  Clip.busy = true;
  try {
    await writeLocal(j); await sleep(150);
    try { const c = await readLocal(); if (c) Clip.hash = c.kind[0] + ':' + await sha1(c.buf); } catch (e) {}
    toast(j.type === 'image' ? 'Ảnh ← XFCE' : 'Văn bản ← XFCE');
  } finally { Clip.busy = false; }
}
async function pollRemote() {
  for (;;) {
    try {
      const j = await (await fetch('/api/clip/poll?seq=' + Clip.seq, { cache: 'no-store' })).json();
      Clip.seq = j.seq;
      if (j.type !== 'none') {
        setLast(j, 'XFCE');
        if (clipOn) { if (document.hasFocus()) { try { await applyRemote(j); } catch (e) { Clip.pending = j; } } else Clip.pending = j; }
      }
    } catch (e) { await sleep(2000); }
  }
}
function paintClip() {
  const sw = $('#swClip'); sw.classList.toggle('on', clipOn);
  $('#clipLive').textContent = clipOn ? 'Chữ + ảnh, tự động hai chiều' : 'Đang tắt';
  $('#clipPerm').hidden = permOK || !clipOn || !navigator.clipboard?.read;
  const L = Clip.last, pv = $('#clipPrev');
  if (!L) { pv.textContent = 'Chưa có nội dung.'; $('#clipMeta').textContent = ''; return; }
  $('#clipMeta').textContent = `· ${L.src} · ${L.at.toLocaleTimeString('vi-VN')}`;
  if (L.type === 'image') { pv.innerHTML = '<img alt="">'; pv.firstChild.src = 'data:image/png;base64,' + L.data; }
  else pv.textContent = L.data.length > 600 ? L.data.slice(0, 600) + '…' : L.data;
}
async function checkPerm() {
  try { const p = await navigator.permissions.query({ name: 'clipboard-read' }); permOK = p.state === 'granted'; paintClip(); p.onchange = () => { permOK = p.state === 'granted'; paintClip(); }; } catch (e) { paintClip(); }
}
$('#swClip').onclick = () => { clipOn = !clipOn; store.set('clip', clipOn); paintClip(); toast(clipOn ? 'Đã bật đồng bộ clipboard' : 'Đã tắt đồng bộ clipboard'); };
$('#clipGrant').onclick = async () => { try { await navigator.clipboard.read(); } catch (e) {} checkPerm(); pushLocal(true); };
$('#clipToLocal').onclick = async () => { if (!Clip.last) return toast('Chưa có nội dung'); try { await writeLocal(Clip.last); toast('Đã sao chép về máy bạn'); } catch (e) { toast('Trình duyệt chặn ghi clipboard'); } };
$('#clipFromLocal').onclick = () => pushLocal(true);
$('#clipSend').onclick = async () => { const t = $('#clipText').value; if (!t) return; const r = await api('/api/clip', { type: 'text', data: t }); if (r.ok) { setLast({ type: 'text', data: t }, 'bạn nhập'); toast('Đã gửi lên clipboard XFCE'); } };
$('#clipType').onclick = async () => { const t = $('#clipText').value; if (!t) return; closeDock(); api('/api/keymap', {}).catch(() => {}); await sleep(250); await typeText(t); toast('Đã gõ ' + t.length + ' ký tự'); };
addEventListener('pointerdown', async () => { try { await navigator.clipboard.read(); } catch (e) {} checkPerm(); }, { capture: true, once: true });
addEventListener('focus', () => { pushLocal(); if (Clip.pending) { const j = Clip.pending; Clip.pending = null; applyRemote(j).catch(() => { Clip.pending = j; }); } });
setInterval(() => pushLocal(), 600);

/* ---------------------------------------------------------------- TIỆN ÍCH */
$('#apps').innerHTML = APPS.map(([id, i, t]) => `<button class="chip app" data-a="${id}">${svg(i)}${t}</button>`).join('');
async function launch(app, name) {
  try { const j = await api('/api/launch', { app }); toast(j.ok ? 'Đang mở ' + name : 'Không mở được ' + name); } catch (e) { toast('Lỗi máy chủ'); }
}
$('#apps').onclick = e => { const b = e.target.closest('[data-a]'); if (!b) return; launch(b.dataset.a, b.textContent.trim()); closeDock(); };
const sw = (id, on) => $(id).classList.toggle('on', on);
async function refreshPanel() { try { const j = await api('/api/panel'); panelHid = !!j.hidden; } catch (e) {} sw('#swPanel', panelHid); sw('#swView', viewOnly); sw('#swKa', keepOn); }
$('#swView').onclick = () => { viewOnly = !viewOnly; if (rfb) rfb.viewOnly = viewOnly; sw('#swView', viewOnly); toast(viewOnly ? 'Chế độ chỉ xem' : 'Đã bật điều khiển'); };
$('#swPanel').onclick = async () => { panelHid = !panelHid; sw('#swPanel', panelHid); try { const j = await api('/api/panel', { hidden: panelHid }); panelHid = !!j.hidden; sw('#swPanel', panelHid); } catch (e) {} };
function screenshot() { if (!rfb) return; try { const a = document.createElement('a'); a.href = rfb.toDataURL('image/png'); a.download = `xfce-${resW}x${resH}.png`; a.click(); toast('Đã lưu ảnh chụp màn hình'); } catch (e) { toast('Không chụp được'); } }
$('#bShot').onclick = screenshot;
$('#bHealth').onclick = async () => { try { await navigator.clipboard.writeText(location.origin + '/api/health'); toast('Đã sao chép link health'); } catch (e) { toast(location.origin + '/api/health', 4000); } };
$('#bRestart').onclick = async () => {
  holdModal = true; const yes = confirm('Khởi động lại phiên XFCE? Các cửa sổ đang mở sẽ bị đóng.'); holdModal = false; if (!yes) { armIdle(); return; }
  closeDock(); toast('Đang khởi động lại XFCE…', 4000); await api('/api/session/restart', {}).catch(() => {});
};
/* giữ kết nối: ping nền (Worker) + Wake Lock + âm thanh im lặng */
const Ka = { worker: null, ctx: null, lock: null, ok: true, ms: 0, n: 0 };
const WSRC = `let t=null;async function p(u){const s=Date.now();try{const r=await fetch(u+'?t='+s,{cache:'no-store',keepalive:true,headers:{'X-VPS-Src':'ui'}});await r.json();self.postMessage({ok:true,ms:Date.now()-s})}catch(e){self.postMessage({ok:false,ms:Date.now()-s})}}
self.onmessage=e=>{const m=e.data;if(m.t==='start'){clearInterval(t);p(m.u);t=setInterval(()=>p(m.u),10000)}else if(m.t==='stop'){clearInterval(t);t=null}}`;
function kaStart() {
  if (!Ka.worker) {
    try { Ka.worker = new Worker(URL.createObjectURL(new Blob([WSRC], { type: 'text/javascript' })));
      Ka.worker.onmessage = e => { Ka.ok = e.data.ok; Ka.ms = e.data.ms; Ka.n++; if (panelOpen === 'util') paintKa(); if (e.data.ok && !rfb && everConnected) scheduleConnect(0); }; } catch (e) {}
  }
  Ka.worker && Ka.worker.postMessage({ t: 'start', u: location.origin + '/api/health' });
  try { navigator.wakeLock?.request('screen').then(l => { Ka.lock = l; l.onrelease = () => { Ka.lock = null; }; }).catch(() => {}); } catch (e) {}
}
function kaAudio() {
  if (!keepOn || Ka.ctx) return;
  try { const A = window.AudioContext || window.webkitAudioContext; const c = new A(); const b = c.createBuffer(1, c.sampleRate, c.sampleRate); const s = c.createBufferSource(); s.buffer = b; s.loop = true;
    const g = c.createGain(); g.gain.value = 0.0001; s.connect(g); g.connect(c.destination); s.start(); Ka.ctx = c; } catch (e) {}
}
function kaStop() { Ka.worker && Ka.worker.postMessage({ t: 'stop' }); try { Ka.lock?.release(); } catch (e) {} if (Ka.ctx) { Ka.ctx.close().catch(() => {}); Ka.ctx = null; } }
function paintKa() {
  $('#kaStat').innerHTML = keepOn ? `<span>Ping nền: <b>${Ka.n ? (Ka.ok ? 'ổn · ' + Ka.ms + ' ms' : 'lỗi') : 'chờ…'}</b></span><span>Số lần ping: <b>${Ka.n}</b></span><span>Wake Lock: <b>${Ka.lock ? 'đang giữ' : 'không'}</b></span><span>Âm thanh ẩn: <b>${Ka.ctx ? 'đang chạy' : 'chờ chạm'}</b></span>` : '<span>Đang tắt</span>';
}
$('#swKa').onclick = () => { keepOn = !keepOn; store.set('keep', keepOn); sw('#swKa', keepOn); if (keepOn) { kaStart(); kaAudio(); } else kaStop(); paintKa(); };
addEventListener('pointerdown', () => kaAudio(), { once: true, capture: true });
document.addEventListener('visibilitychange', () => { if (!document.hidden && keepOn) { kaStart(); if (!rfb && everConnected) scheduleConnect(0); } });
addEventListener('online', () => { if (!rfb) scheduleConnect(0); });

/* ---------------------------------------------------------------- ping giữ hoạt động từ bên ngoài + giám sát API */
const Ext = { j: null, at: 0, err: false, timer: null, n: 0 };
const escH = s => String(s == null ? '' : s).replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const dur = s => { s = Math.max(0, Math.round(s)); return s < 60 ? s + ' giây' : s < 3600 ? Math.floor(s / 60) + ' phút ' + (s % 60) + ' giây' : Math.floor(s / 3600) + ' giờ ' + Math.floor(s % 3600 / 60) + ' phút'; };
async function extPoll() {
  try { Ext.j = await api('/api/monitor'); Ext.at = performance.now(); Ext.err = false; } catch (e) { Ext.err = true; }
  paintExt();
}
function extStart() {
  extPoll(); Ext.n = 0; clearInterval(Ext.timer);
  Ext.timer = setInterval(() => {
    if (panelOpen !== 'util') { clearInterval(Ext.timer); Ext.timer = null; return; }
    if (++Ext.n % 10 === 0) extPoll(); else paintExt();   // dữ liệu làm mới mỗi 10 giây, đồng hồ nhích mỗi giây
  }, 1000);
}
function paintExt() {
  const T = $('#extT'); if (!T) return;
  const j = Ext.j, pill = (c, t) => { const p = $('#extP'); p.className = 'xpill ' + c; p.textContent = t; };
  if (!j) {
    T.textContent = Ext.err ? 'Không đọc được trạng thái từ server' : 'Đang kiểm tra…';
    $('#extS').textContent = ''; pill(Ext.err ? 'bad' : '', Ext.err ? 'Lỗi' : '…'); return;
  }
  const adv = (performance.now() - Ext.at) / 1000, e = j.ext;
  const since = e.since == null ? null : e.since + adv;
  const st = since == null ? 'none' : since <= e.window ? 'active' : 'stale';
  if (st === 'active') { T.textContent = 'Đang nhận ping từ bên ngoài'; pill('ok', 'Hoạt động'); }
  else if (st === 'stale') { T.textContent = 'Đã lâu chưa có ping từ bên ngoài'; pill('warn', 'Im lặng'); }
  else { T.textContent = 'Chưa thấy ping nào từ bên ngoài'; pill('bad', 'Chưa có'); }
  $('#extS').textContent = since == null ? 'Dán link /api/keepalive vào dịch vụ ping (UptimeRobot, cron-job.org…)'
    : 'Ping gần nhất ' + dur(since) + ' trước · ' + e.path + (e.ua ? ' · ' + e.ua : '');
  const tab = j.tab && j.tab.since != null ? j.tab.since + adv : null;
  $('#extStat').innerHTML =
    `<span>Tổng ping ngoài: <b>${e.total}</b></span>` +
    `<span>10 phút qua: <b>${e.recent}</b></span>` +
    `<span>Chu kỳ ước tính: <b>${e.interval ? '~' + dur(e.interval) : '—'}</b></span>` +
    `<span>Quốc gia nguồn: <b>${e.cc ? escH(e.cc) : '—'}</b></span>` +
    `<span>Tab trình duyệt: <b>${tab != null && tab < 30 ? 'đang ping' : 'không ping'}</b></span>` +
    `<span>Đã theo dõi: <b>${dur(e.tracking + adv)}</b></span>`;
  $('#extChk').textContent = 'tự kiểm tra mỗi ' + j.every + ' giây' + (j.age != null ? ' · vừa xong ' + dur(j.age + adv) + ' trước' : '');
  const base = (j.public || location.origin), rows = [], tn = j.tunnel;
  const row = (cls, label, ms, cp, star) => `<div class="xrow ${cls}"><i class="d"></i><code title="${escH(label)}">${escH(label)}${star ? ' (khuyên dùng)' : ''}</code><span class="ms">${escH(ms)}</span>${cp ? `<button class="xcp" data-cp="${escH(cp)}" aria-label="Sao chép">${svg('copy')}</button>` : ''}</div>`;
  let bad = 0;
  if (!j.ready) rows.push(row('warn', 'Đang kiểm tra lần đầu…', '', ''));
  else {
    rows.push(row(!tn.url ? 'warn' : tn.ok ? 'ok' : 'bad', tn.url ? 'Tunnel: ' + tn.url.replace('https://', '') : 'Cloudflare Tunnel (đang chờ link)', tn.url ? (tn.ok ? tn.ms + ' ms' : 'lỗi ' + (tn.code || '')) : '—', ''));
    rows.push(row(j.x ? 'ok' : 'bad', 'Màn hình ảo (Xvnc)', j.x ? 'ổn' : 'lỗi', ''));
    j.web.forEach(w => rows.push(row(w.ok ? 'ok' : 'bad', w.p, w.ok ? w.ms + ' ms' : 'lỗi ' + (w.code || w.err || ''), base + w.p, w.p === '/api/keepalive')));
    bad = j.web.filter(w => !w.ok).length + (j.x ? 0 : 1) + (tn.url && !tn.ok ? 1 : 0);
  }
  $('#extRows').innerHTML = rows.join('');
  const h = $('#extHint');
  h.className = 'hint' + (bad ? ' bad' : '');
  h.textContent = bad ? `Có ${bad} mục đang lỗi – xem các dòng đỏ ở trên.`
    : !j.public ? 'Chưa có link Cloudflare nên đang dùng địa chỉ hiện tại. Đợi tunnel lên rồi sao chép lại link.'
    : 'Dùng /api/keepalive, gọi GET mỗi 5 phút. Link tunnel đổi mỗi lần tunnel chạy lại – nhớ cập nhật ở dịch vụ ping.';
}
$('#extRows').onclick = async ev => {
  const b = ev.target.closest('[data-cp]'); if (!b) return; const u = b.dataset.cp;
  try { await navigator.clipboard.writeText(u); toast('Đã sao chép: ' + u, 3500); } catch (e) { toast(u, 5000); }
};

/* ---------------------------------------------------------------- ÂM THANH hai chiều */
const PLAY_WORKLET = `class P extends AudioWorkletProcessor{
constructor(){super();this.q=[];this.off=0;this.n=0;this.on=false;this.target=.12;this.t=0;
this.port.onmessage=e=>{const m=e.data;if(m.target!==undefined){this.target=m.target;return}if(m.flush){this.q=[];this.off=0;this.n=0;this.on=false;return}
this.q.push(m);this.n+=m[0].length;const want=this.target*sampleRate;
if(this.n>want*2+sampleRate*.15){while(this.q.length>1&&this.n>want){this.n-=this.q[0][0].length-this.off;this.q.shift();this.off=0}}}}
process(_,outs){const o=outs[0],len=o[0].length;if(!this.on&&this.n>=this.target*sampleRate)this.on=true;
let i=0;while(this.on&&i<len&&this.q.length){const c=this.q[0],k=Math.min(len-i,c[0].length-this.off);
for(let ch=0;ch<o.length;ch++)o[ch].set((c[ch]||c[0]).subarray(this.off,this.off+k),i);
i+=k;this.off+=k;this.n-=k;if(this.off>=c[0].length){this.q.shift();this.off=0}}
if(this.on&&!this.q.length)this.on=false;
if(++this.t%190===0)this.port.postMessage(Math.round(this.n/sampleRate*1000));return true}}
registerProcessor('vps-play',P);`;
const MIC_WORKLET = `class M extends AudioWorkletProcessor{
constructor(){super();this.step=sampleRate/16000;this.acc=0;this.sum=0;this.cnt=0;this.buf=new Int16Array(320);this.n=0;this.peak=0}
process(ins){const c=ins[0]&&ins[0][0];if(!c)return true;
for(let i=0;i<c.length;i++){this.sum+=c[i];this.cnt++;this.acc++;
if(this.acc>=this.step){this.acc-=this.step;const v=Math.max(-1,Math.min(1,this.sum/this.cnt));this.sum=0;this.cnt=0;
this.peak=Math.max(this.peak,Math.abs(v));this.buf[this.n++]=v*32767;
if(this.n===320){const b=this.buf.buffer;this.port.postMessage({pcm:b,peak:this.peak},[b]);this.buf=new Int16Array(320);this.n=0;this.peak=0}}}return true}}
registerProcessor('vps-mic',M);`;
const BUFS = [[60, 'Thấp'], [120, 'Vừa'], [250, 'Cao'], [500, 'Rất cao']];
const au = Object.assign({ spk: true, vol: 100, buf: 120, spkDev: '', micDev: '' }, store.get('audio1', {}));
const saveAu = () => store.set('audio1', au);
const wsUrl = p => (location.protocol === 'https:' ? 'wss://' : 'ws://') + location.host + p;
const modUrl = src => URL.createObjectURL(new Blob([src], { type: 'text/javascript' }));
const Spk = { ctx: null, node: null, gain: null, ws: null, dec: null, codec: '', retry: null, ms: 0, state: 'idle', starting: false, gen: 0, ts: 0, noOpus: false };
const Mic = { on: false, ctx: null, stream: null, ws: null, gen: 0, err: '' };

async function opusOk() {
  if (Spk.noOpus || !window.AudioDecoder) return false;
  try { return (await AudioDecoder.isConfigSupported({ codec: 'opus', sampleRate: 48000, numberOfChannels: 2 })).supported; } catch (e) { return false; }
}
async function spkStart() {
  if (!au.spk || Spk.starting) return;
  if (Spk.ctx) { if (Spk.ctx.state !== 'running') Spk.ctx.resume().then(paintAudio).catch(() => {}); return; }
  Spk.starting = true; const gen = ++Spk.gen;
  try {
    const ctx = new AudioContext({ sampleRate: 48000, latencyHint: 'interactive' });
    ctx.resume().catch(() => {});
    await ctx.audioWorklet.addModule(modUrl(PLAY_WORKLET));
    if (gen !== Spk.gen) { ctx.close(); return; }
    Spk.ctx = ctx; Spk.node = new AudioWorkletNode(ctx, 'vps-play', { numberOfInputs: 0, outputChannelCount: [2] });
    Spk.gain = ctx.createGain(); Spk.gain.gain.value = au.vol / 100; Spk.node.connect(Spk.gain).connect(ctx.destination);
    Spk.node.port.postMessage({ target: au.buf / 1000 }); Spk.node.port.onmessage = e => { Spk.ms = e.data; if (panelOpen === 'audio') paintAudio(); };
    ctx.onstatechange = paintAudio;
    if (au.spkDev && ctx.setSinkId) ctx.setSinkId(au.spkDev).catch(() => {});
    spkConnect(gen);
  } catch (e) { console.error(e); Spk.state = 'unsupported'; } finally { Spk.starting = false; paintAudio(); }
}
async function spkConnect(gen) {
  if (gen !== Spk.gen) return;
  const opus = await opusOk(); if (gen !== Spk.gen) return;
  Spk.codec = opus ? 'opus' : 'pcm'; Spk.ts = 0;
  if (opus) {
    Spk.dec = new AudioDecoder({
      output: d => { try { const ch = []; for (let i = 0; i < 2; i++) { const a = new Float32Array(d.numberOfFrames); d.copyTo(a, { planeIndex: Math.min(i, d.numberOfChannels - 1), format: 'f32-planar' }); ch.push(a); } if (Spk.node) Spk.node.port.postMessage(ch, ch.map(a => a.buffer)); } finally { d.close(); } },
      error: e => { console.error(e); Spk.noOpus = true; Spk.ws && Spk.ws.close(); }
    });
    Spk.dec.configure({ codec: 'opus', sampleRate: 48000, numberOfChannels: 2 });
  }
  const ws = new WebSocket(wsUrl('/audio/out?codec=' + Spk.codec)); ws.binaryType = 'arraybuffer'; Spk.ws = ws; Spk.state = 'connecting';
  ws.onopen = () => { Spk.state = 'on'; paintAudio(); };
  ws.onmessage = e => {
    if (typeof e.data === 'string') { try { const j = JSON.parse(e.data); if (j.codec && j.codec !== Spk.codec) { Spk.noOpus = true; ws.close(); } } catch (x) {} return; }
    if (!Spk.ctx || Spk.ctx.state !== 'running') return;
    if (Spk.codec === 'opus') {
      if (Spk.dec && Spk.dec.state === 'configured') { Spk.dec.decode(new EncodedAudioChunk({ type: 'key', timestamp: Spk.ts, data: e.data })); Spk.ts += 20000; }
    } else {                                   // PCM s16le mono 24 kHz -> 48 kHz
      const s = new Int16Array(e.data), a = new Float32Array(s.length * 2);
      for (let i = 0; i < s.length; i++) { const v = s[i] / 32768, n = (i + 1 < s.length ? s[i + 1] : s[i]) / 32768; a[2 * i] = v; a[2 * i + 1] = (v + n) / 2; }
      Spk.node.port.postMessage([a], [a.buffer]);
    }
  };
  ws.onclose = ev => {
    if (Spk.dec) { try { Spk.dec.close(); } catch (x) {} Spk.dec = null; }
    if (gen !== Spk.gen) return;
    Spk.state = ev.code === 4001 ? 'noserver' : 'connecting'; paintAudio();
    clearTimeout(Spk.retry); Spk.retry = setTimeout(() => spkConnect(gen), ev.code === 4001 ? 15000 : 2000);
  };
}
function spkStop() {
  Spk.gen++; clearTimeout(Spk.retry);
  if (Spk.ws) Spk.ws.close(); if (Spk.ctx) Spk.ctx.close().catch(() => {});
  Spk.ws = Spk.ctx = Spk.node = Spk.gain = null; Spk.state = 'idle';
}
async function micStart() {
  const gen = ++Mic.gen; Mic.on = true; Mic.err = ''; paintAudio();
  try {
    const audio = { echoCancellation: true, noiseSuppression: true, autoGainControl: true, channelCount: 1 };
    if (au.micDev) audio.deviceId = { ideal: au.micDev };
    const stream = await navigator.mediaDevices.getUserMedia({ audio });
    if (gen !== Mic.gen) { stream.getTracks().forEach(t => t.stop()); return; }
    Mic.stream = stream;
    const ctx = new AudioContext(); Mic.ctx = ctx; await ctx.audioWorklet.addModule(modUrl(MIC_WORKLET)); await ctx.resume();
    if (gen !== Mic.gen) return;
    const node = new AudioWorkletNode(ctx, 'vps-mic', { numberOfOutputs: 0 });
    ctx.createMediaStreamSource(stream).connect(node);
    const ws = new WebSocket(wsUrl('/audio/in')); ws.binaryType = 'arraybuffer'; Mic.ws = ws;
    node.port.onmessage = e => { if (ws.readyState === 1 && ws.bufferedAmount < 32000) ws.send(e.data.pcm); $('#micLv').style.width = Math.min(100, Math.sqrt(e.data.peak) * 100) + '%'; };
    ws.onclose = ev => { if (gen === Mic.gen) micStop(ev.code === 4001 ? 'Máy chủ chưa có âm thanh' : 'Mất kết nối micro'); };
    stream.getAudioTracks()[0].onended = () => { if (gen === Mic.gen) micStop('Thiết bị thu đã ngắt'); };
    listDevices(); paintAudio();
  } catch (e) { if (gen === Mic.gen) micStop(e.name === 'NotAllowedError' ? 'Trình duyệt chưa cho phép dùng micro' : 'Không mở được micro'); }
}
function micStop(err) {
  Mic.gen++; Mic.on = false; Mic.err = err || '';
  if (Mic.stream) Mic.stream.getTracks().forEach(t => t.stop());
  if (Mic.ws) Mic.ws.close(); if (Mic.ctx) Mic.ctx.close().catch(() => {});
  Mic.stream = Mic.ws = Mic.ctx = null; $('#micLv').style.width = '0'; if (err) toast(err, 3500); paintAudio();
}
function paintAudio() {
  sw('#swSpk', au.spk); sw('#swMic', Mic.on);
  const v = $('#vol'); v.value = au.vol; $('#volv').textContent = au.vol + '%'; fillRange(v);
  $('#auBuf').innerHTML = BUFS.map(([n, t]) => `<button class="${n === au.buf ? 'on' : ''}" data-b="${n}">${t}<small>${n} ms</small></button>`).join('');
  $('#spkState').textContent = !au.spk ? 'Đang tắt' : Spk.state === 'unsupported' ? 'Trình duyệt không hỗ trợ' : Spk.state === 'noserver' ? 'Máy chủ chưa có âm thanh' : !Spk.ctx || Spk.ctx.state !== 'running' ? 'Bấm vào trang để bắt đầu phát' : Spk.state === 'on' ? `Đang phát từ desktop · đệm ${Spk.ms} ms` : 'Đang kết nối…';
  $('#micState').textContent = Mic.on ? (Mic.ws && Mic.ws.readyState === 1 ? 'Đang gửi tiếng lên desktop' : 'Đang mở…') : Mic.err || 'Đang tắt';
  $('#auFmt').textContent = Spk.codec === 'opus' ? 'Opus 48 kHz stereo' : Spk.codec === 'pcm' ? 'PCM 24 kHz mono' : '—';
}
async function listDevices() {
  if (!navigator.mediaDevices?.enumerateDevices) return;
  let list = []; try { list = await navigator.mediaDevices.enumerateDevices(); } catch (e) { return; }
  const fill = (sel, kind, cur, name) => { const d = list.filter(x => x.kind === kind && x.deviceId && x.deviceId !== 'default'); $(sel).innerHTML = '<option value="">Mặc định của máy bạn</option>' + d.map((x, n) => `<option value="${escH(x.deviceId)}">${escH(x.label || name + ' ' + (n + 1))}</option>`).join(''); $(sel).value = d.some(x => x.deviceId === cur) ? cur : ''; };
  fill('#micDev', 'audioinput', au.micDev, 'Micro');
  $('#sinkBlk').hidden = !('setSinkId' in AudioContext.prototype); fill('#spkDev', 'audiooutput', au.spkDev, 'Loa');
}
$('#swSpk').onclick = () => { au.spk = !au.spk; saveAu(); if (au.spk) spkStart(); else spkStop(); paintAudio(); };
$('#swMic').onclick = () => { if (Mic.on) micStop(); else if (navigator.mediaDevices?.getUserMedia) micStart(); else toast('Cần mở bằng HTTPS để dùng micro'); };
$('#vol').oninput = e => { au.vol = +e.target.value; saveAu(); if (Spk.gain) Spk.gain.gain.value = au.vol / 100; paintAudio(); };
$('#auBuf').onclick = e => { const b = e.target.closest('[data-b]'); if (!b) return; au.buf = +b.dataset.b; saveAu(); if (Spk.node) { Spk.node.port.postMessage({ target: au.buf / 1000 }); Spk.node.port.postMessage({ flush: true }); } paintAudio(); };
$('#spkDev').onchange = e => { au.spkDev = e.target.value; saveAu(); if (Spk.ctx?.setSinkId) Spk.ctx.setSinkId(au.spkDev).catch(() => toast('Không đổi được thiết bị phát')); };
$('#micDev').onchange = e => { au.micDev = e.target.value; saveAu(); if (Mic.on) { micStop(); micStart(); } };
$('#bMixer').onclick = () => launch('mixer', 'bộ trộn âm thanh');
navigator.mediaDevices?.addEventListener?.('devicechange', listDevices);
// trình duyệt chỉ cho phát tiếng sau một thao tác của người dùng
addEventListener('pointerdown', () => spkStart(), true);
addEventListener('keydown', () => spkStart(), true);

async function paintSys() {
  try {
    const j = await api('/api/system'), g = j.gpu || {};
    $('#gpuName').textContent = g.name || 'Không phát hiện GPU';
    $('#gpuMode').textContent = g.active ? (g.session ? 'GPU (VirtualGL) cho cả phiên' : 'GPU (VirtualGL) cho Chrome và ứng dụng mở từ đây') : 'CPU (dựng hình phần mềm)';
    $('#gpuNote').textContent = g.active ? 'GPU tăng tốc OpenGL trong ứng dụng; việc nén hình VNC vẫn chạy trên CPU.' + (g.renderer ? ' Renderer: ' + g.renderer : '') : (g.reason || '');
    $('#auSrv').textContent = j.audio?.ok ? 'PulseAudio đang chạy' : 'Chưa chạy (xem bash vps.sh logs)';
  } catch (e) { $('#gpuName').textContent = 'Không đọc được trạng thái'; }
}

/* ---------------------------------------------------------------- khởi động */
applyUi(); paintAudio(); paintRes(); paintPerf(); paintIme(); paintClip(); checkPerm(); ping(); pollRemote(); sw('#swKa', keepOn); if (keepOn) kaStart();
if (await loadCore()) connect();
</script>
</body>
</html>
HTML_EOF
}

# -----------------------------------------------------------------------------
#  2. Cài đặt (chỉ làm khi thiếu)
# -----------------------------------------------------------------------------
dl_novnc() {
  local tmp="$ROOT/.novnc.tgz"
  mkdir -p "$ROOT/noVNC"
  curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 --progress-bar -o "$tmp" \
    "https://github.com/novnc/noVNC/archive/refs/tags/v${NOVNC_VER}.tar.gz" || return 1
  tar xzf "$tmp" -C "$ROOT/noVNC" --strip-components=1 || return 1
  rm -f "$tmp"
  [ -f "$ROOT/noVNC/core/rfb.js" ]
}

ensure_novnc() {
  if [ -f "$ROOT/noVNC/vnc.html" ] && [ -f "$ROOT/noVNC/core/rfb.js" ]; then
    ok "noVNC đã có sẵn ${c_dim}(bỏ qua)${c_0}"; return 0
  fi
  note "Tải ~1 MB, thường dưới 20 giây."
  run_task "Đang tải noVNC $NOVNC_VER" "novnc" dl_novnc || die "Không tải được noVNC. Kiểm tra mạng rồi chạy lại."
  write_assets   # ghi lại index.html cho chắc (tar có thể ghi đè)
}

dl_cloudflared() {
  local arch; case "$(uname -m)" in aarch64|arm64) arch=arm64;; *) arch=amd64;; esac
  curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 --progress-bar -o "$ROOT/bin/cloudflared" \
    "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-$arch" || return 1
  chmod +x "$ROOT/bin/cloudflared"
}

ensure_cloudflared() {
  if [ -x "$ROOT/bin/cloudflared" ] && "$ROOT/bin/cloudflared" --version >/dev/null 2>&1; then
    ok "cloudflared đã có sẵn ${c_dim}(bỏ qua)${c_0}"; return 0
  fi
  note "Tải ~40 MB, thường dưới 1 phút."
  run_task "Đang tải cloudflared" "cloudflared-dl" dl_cloudflared || die "Không tải được cloudflared."
}

ensure_env() {
  command -v apt-get >/dev/null 2>&1 || die "Không thấy apt-get. Script cần Debian/Ubuntu (ví dụ GitHub Codespaces)."
  if [ -n "$SUDO" ] && ! sudo -n true 2>/dev/null; then
    die "Cần quyền sudo không mật khẩu (Codespaces có sẵn). Hoặc chạy bằng root."
  fi
  local want; want="$(printf '%s\n' "${APT_PKGS[@]}" "${OPT_PKGS[@]}" openjdk gradle-$GRADLE_VER | cksum | cut -d' ' -f1)"
  if env_ready && [ "$(cat "$ENV_STAMP" 2>/dev/null)" = "$want" ]; then
    ok "Môi trường XFCE đã cài sẵn ${c_dim}(bỏ qua)${c_0}"
  else
    warn "Bước LÂU NHẤT: apt tải ~1 GB, khoảng ${c_bold}3–8 phút${c_0}."
    note "Đồng hồ [m:ss] còn nhích + dòng log đổi liên tục = đang chạy bình thường."
    run_task "Đang cài XFCE + TigerVNC + Java + Maven (apt)" "apt" install_packages \
      || die "apt cài gói thất bại (xem log phía trên)."
    echo "$want" > "$ENV_STAMP"
  fi
  ensure_xvnc_name
  ensure_pybin
  ensure_gradle
}

# Web server chạy bằng Python HỆ THỐNG (PATH của sandbox có thể trỏ tới python khác, thiếu aiohttp)
PYBIN=/usr/bin/python3
[ -x "$PYBIN" ] || PYBIN="$(command -v python3 2>/dev/null)"
has_aiohttp() { "$PYBIN" -c 'import aiohttp' >/dev/null 2>&1; }
inst_aiohttp() {
  apt_do install -y --no-install-recommends python3-aiohttp && has_aiohttp && return 0
  "$PYBIN" -m pip install -q --break-system-packages aiohttp 2>&1 \
    || "$PYBIN" -m pip install -q aiohttp
}
ensure_pybin() {
  has_aiohttp && return 0
  run_task "Đang cài aiohttp cho Python" "aiohttp" inst_aiohttp || true
  has_aiohttp || die "Python ($PYBIN) vẫn thiếu aiohttp. Thử: $PYBIN -m pip install aiohttp"
}

# Một số bản Debian/Ubuntu chỉ có Xtigervnc: tạo tên Xvnc cho script
ensure_xvnc_name() {
  command -v Xvnc >/dev/null 2>&1 && return 0
  local x; x="$(command -v Xtigervnc 2>/dev/null)" || return 0
  ln -sf "$x" "$ROOT/bin/Xvnc"
}

dl_gradle() {
  curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 --progress-bar -o "$ROOT/.gradle.zip" \
    "https://services.gradle.org/distributions/gradle-${GRADLE_VER}-bin.zip" || return 1
  rm -rf "$ROOT/gradle"; mkdir -p "$ROOT/gradle"
  unzip -q "$ROOT/.gradle.zip" -d "$ROOT/gradle" || return 1
  rm -f "$ROOT/.gradle.zip"
  [ -x "$ROOT/gradle/gradle-$GRADLE_VER/bin/gradle" ]
}

ensure_gradle() {
  if [ -x "$ROOT/gradle/gradle-$GRADLE_VER/bin/gradle" ]; then
    ok "Gradle $GRADLE_VER đã có sẵn ${c_dim}(bỏ qua)${c_0}"; return 0
  fi
  run_task "Đang tải Gradle $GRADLE_VER" "gradle" dl_gradle \
    || warn "Không tải được Gradle – dự án có gradlew vẫn chạy bình thường."
  return 0
}

dl_chrome() {
  local arch; arch="$(dpkg --print-architecture 2>/dev/null || echo amd64)"
  [ "$arch" = "amd64" ] || { echo "Google Chrome chỉ có bản .deb cho amd64 (máy này: $arch)"; return 1; }
  curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 --progress-bar -o "$ROOT/.chrome.deb" \
    "https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb" || return 1
  apt_do install -y "$ROOT/.chrome.deb" || { rm -f "$ROOT/.chrome.deb"; return 1; }
  rm -f "$ROOT/.chrome.deb"
  command -v google-chrome-stable >/dev/null 2>&1
}

ensure_chrome() {
  if [ "${FORCE_CHROME:-0}" != 1 ] && command -v google-chrome-stable >/dev/null 2>&1; then
    ok "Chrome đã có sẵn ${c_dim}(bỏ qua)${c_0}"; return 0
  fi
  note "Tải ~120 MB, thường 1–3 phút."
  if ! run_task "Đang cài Google Chrome Stable" "chrome" dl_chrome; then
    warn "Cài Chrome thất bại – desktop vẫn chạy được. Thử lại sau: bash vps.sh update-chrome"
    return 1
  fi
}

# -----------------------------------------------------------------------------
#  3. Môi trường chạy + file cấu hình người dùng
# -----------------------------------------------------------------------------
load_env() {
  export PATH="$ROOT/bin:$PATH"
  [ -d "$ROOT/gradle/gradle-$GRADLE_VER/bin" ] && export PATH="$ROOT/gradle/gradle-$GRADLE_VER/bin:$PATH"
  export HOME="$HOME_DIR"
  export XDG_CONFIG_HOME="$HOME/.config" XDG_CACHE_HOME="$HOME/.cache"
  export XDG_DATA_HOME="$HOME/.local/share" XDG_STATE_HOME="$HOME/.local/state"
  export XDG_CONFIG_DIRS="/etc/xdg"
  export XDG_DATA_DIRS="/usr/local/share:/usr/share"
  export XDG_RUNTIME_DIR="$RUN"
  export XDG_CURRENT_DESKTOP=XFCE XDG_SESSION_DESKTOP=xfce XDG_SESSION_TYPE=x11
  export ICEAUTHORITY="$RUN/ICEauthority"
  export SHELL=/bin/bash
  export LANG=C.UTF-8
  export DBUS_SESSION_BUS_ADDRESS="unix:path=$RUN/bus"
  # Bộ gõ tiếng Việt chạy ở trình duyệt -> KHÔNG dùng XIM/fcitx/ibus trong desktop
  unset XMODIFIERS GTK_IM_MODULE QT_IM_MODULE QT_IM_MODULES SDL_IM_MODULE CLUTTER_IM_MODULE
  local j; j="$(command -v java 2>/dev/null)" && export JAVA_HOME="$(dirname "$(dirname "$(readlink -f "$j")")")"
  export GRADLE_USER_HOME="$HOME/.gradle"
  export VPS_CHROME="$ROOT/bin/chrome"
  export PULSE_SERVER="unix:$RUN/pulse.sock"
  export VPS_RUN="$RUN" VPS_GPURUN="$ROOT/bin/gpurun" VPS_DESKTOP="$ROOT/bin/start-desktop"
  export VPS_WEB="$ROOT/noVNC" VPS_PORT="$WEB_PORT" VPS_VNC_PORT="$VNC_PORT" VPS_LOG="$LOG"
  mkdir -p "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$HOME/Desktop" "$HOME/Downloads"
}

# XFCE thuần + sửa nút thu nhỏ / phóng to / đóng không hiện:
#  - xfwm4: theme có thật (Default) + bố cục nút rõ ràng, tắt compositing (Xvnc không có GL)
#  - GTK:   theme/icon Adwaita + DecorationLayout đủ 3 nút (cho app tự vẽ thanh tiêu đề)
#  - Chrome: dùng thanh tiêu đề của XFCE
apply_xfce_plain() {
  local cfg="$XDG_CONFIG_HOME" xml="$XDG_CONFIG_HOME/xfce4/xfconf/xfce-perchannel-xml" t XFWM_T="Default"
  mkdir -p "$xml"

  # Dọn cấu hình Yaru / Plank / hình nền của bản trước để về XFCE gốc
  rm -f "$cfg/autostart/plank.desktop" "$cfg/glib-2.0/settings/keyfile" "$cfg/.vps-theme" "$cfg/.vps-wmfix"
  rm -rf "$cfg/plank" "$cfg/xfce4/panel"
  rm -f "$xml/xfce4-panel.xml" "$xml/xfce4-desktop.xml"

  for t in Default Default-hdpi Default-xhdpi; do
    if [ -d "/usr/share/themes/$t/xfwm4" ] || [ -d "$HOME/.themes/$t/xfwm4" ]; then XFWM_T="$t"; break; fi
  done
  local GTK_T=Adwaita ICON_T=Adwaita
  [ -d "/usr/share/themes/Adwaita" ] || GTK_T=Default
  [ -d "/usr/share/icons/Adwaita" ]  || ICON_T=hicolor

  cat > "$xml/xfwm4.xml" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xfwm4" version="1.0">
  <property name="general" type="empty">
    <property name="use_compositing" type="bool" value="false"/>
    <property name="theme" type="string" value="$XFWM_T"/>
    <property name="button_layout" type="string" value="O|HMC"/>
    <property name="title_alignment" type="string" value="center"/>
    <property name="easy_click" type="string" value="Alt"/>
  </property>
</channel>
EOF

  cat > "$xml/xsettings.xml" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xsettings" version="1.0">
  <property name="Net" type="empty">
    <property name="ThemeName" type="string" value="$GTK_T"/>
    <property name="IconThemeName" type="string" value="$ICON_T"/>
  </property>
  <property name="Gtk" type="empty">
    <property name="DecorationLayout" type="string" value="menu:minimize,maximize,close"/>
  </property>
</channel>
EOF

  # Bố cục bàn phím chuẩn US: tránh xfsettingsd đổi layout làm mất keymap tiếng Việt
  cat > "$xml/keyboard-layout.xml" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<channel name="keyboard-layout" version="1.0">
  <property name="Default" type="empty">
    <property name="XkbDisable" type="bool" value="true"/>
  </property>
</channel>
EOF

  # Chrome dùng thanh tiêu đề hệ thống (có nút - □ ×)
  local pf="$cfg/google-chrome/Default/Preferences"
  mkdir -p "$(dirname "$pf")"
  python3 - "$pf" <<'PYEOF' || true
import json, sys
p = sys.argv[1]
try:
    d = json.load(open(p))
except Exception:
    d = {}
d.setdefault("browser", {})["custom_chrome_frame"] = False
json.dump(d, open(p, "w"))
PYEOF
  info "XFCE thuần: xfwm4 '$XFWM_T' · nút O|HMC · GTK $GTK_T"
}

write_user_files() {
  local cfg="$XDG_CONFIG_HOME" apps="$XDG_DATA_HOME/applications"
  mkdir -p "$apps" "$cfg/xfce4/xfconf/xfce-perchannel-xml" \
           "$XDG_DATA_HOME/xfce4/helpers" "$HOME/Desktop"

  # Dọn dấu vết fcitx5/Unikey của bản cũ (gây lỗi gõ phím)
  rm -f "$cfg/autostart/fcitx5.desktop" "$cfg/autostart/org.fcitx.Fcitx5.desktop"

  # Chrome: wrapper (container không có sandbox/GPU -> cần các cờ này)
  cat > "$ROOT/bin/chrome" <<EOF
#!/usr/bin/env bash
unset XMODIFIERS GTK_IM_MODULE QT_IM_MODULE
if [ -s "$RUN/gpu.dev" ]; then
  GPU_FLAGS="--ignore-gpu-blocklist --use-gl=angle --use-angle=gl-egl --disable-gpu-sandbox"
else
  GPU_FLAGS="--disable-gpu"
fi
exec "$ROOT/bin/gpurun" google-chrome-stable --no-sandbox \$GPU_FLAGS --disable-dev-shm-usage \\
  --no-first-run --no-default-browser-check --password-store=basic \${VPS_CHROME_FLAGS:-} "\$@"
EOF
  chmod +x "$ROOT/bin/chrome"

  cat > "$apps/google-chrome.desktop" <<EOF
[Desktop Entry]
Version=1.0
Type=Application
Name=Google Chrome
GenericName=Web Browser
Comment=Google Chrome Stable
Exec=$ROOT/bin/chrome %U
Terminal=false
Icon=google-chrome
Categories=Network;WebBrowser;
MimeType=text/html;x-scheme-handler/http;x-scheme-handler/https;x-scheme-handler/about;x-scheme-handler/unknown;
StartupWMClass=Google-chrome
EOF
  cp -f "$apps/google-chrome.desktop" "$HOME/Desktop/Google Chrome.desktop"
  chmod +x "$HOME/Desktop/Google Chrome.desktop"

  # Trình duyệt mặc định
  [ -f "$cfg/mimeapps.list" ] || cat > "$cfg/mimeapps.list" <<'EOF'
[Default Applications]
text/html=google-chrome.desktop
x-scheme-handler/http=google-chrome.desktop
x-scheme-handler/https=google-chrome.desktop
x-scheme-handler/about=google-chrome.desktop
x-scheme-handler/unknown=google-chrome.desktop
EOF
  [ -f "$cfg/xfce4/helpers.rc" ] || echo "WebBrowser=custom-WebBrowser" > "$cfg/xfce4/helpers.rc"
  cat > "$XDG_DATA_HOME/xfce4/helpers/custom-WebBrowser.desktop" <<EOF
[Desktop Entry]
NoDisplay=true
Version=1.0
Type=X-XFCE-Helper
X-XFCE-Category=WebBrowser
X-XFCE-CommandsWithParameter=$ROOT/bin/chrome "%s"
X-XFCE-Commands=$ROOT/bin/chrome
Icon=google-chrome
Name=Google Chrome
EOF

  # Áp 1 lần cho mỗi WM_FIX_VER (để không ghi đè chỉnh sửa của bạn về sau)
  if [ "$(cat "$cfg/.vps-xfce-plain" 2>/dev/null)" != "$WM_FIX_VER" ]; then
    apply_xfce_plain && echo "$WM_FIX_VER" > "$cfg/.vps-xfce-plain"
  fi

  [ -f "$HOME/.bashrc" ] || cat > "$HOME/.bashrc" <<'EOF'
export PS1='\[\e[32m\]\u@vps\[\e[0m\]:\[\e[34m\]\w\[\e[0m\]\$ '
alias ll='ls -alF'
EOF
  [ -f "$HOME/.profile" ] || echo '[ -f ~/.bashrc ] && . ~/.bashrc' > "$HOME/.profile"
}

# -----------------------------------------------------------------------------
#  4. Dịch vụ
# -----------------------------------------------------------------------------
is_up()  { pgrep -f -- "$1" >/dev/null 2>&1; }
detach() { local n="$1"; shift; ( setsid nohup "$@" >>"$LOG/$n.log" 2>&1 < /dev/null & ); }

xvnc_ready() { xset q >/dev/null 2>&1; }
xfce_ready() { is_up "[x]fce4-session"; }
xfce_gpu_ready() { is_up "[x]fce4-session" && is_up "[x]fwm4"; }
web_ready()  { curl -fs -m 2 -o /dev/null "http://127.0.0.1:$WEB_PORT/"; }
tunnel_url() {
  grep -aoE 'https://[a-z0-9-]+\.trycloudflare\.com' "$LOG/cloudflared.log" 2>/dev/null \
    | grep -v '^https://api\.' | head -n 1
}

# cloudflared đã đăng ký kết nối với Cloudflare chưa (endpoint /ready, dự phòng bằng log)
tunnel_conn_ok() {
  local p code
  p="$(cat "$RUN/cf.port" 2>/dev/null)"
  code="$(curl -s -o /dev/null -m 3 -w '%{http_code}' "http://127.0.0.1:${p:-0}/ready" 2>/dev/null)"
  case "$code" in
    200) return 0 ;;
    000|"") grep -aq 'Registered tunnel connection' "$LOG/cloudflared.log" 2>/dev/null ;;
    *) return 1 ;;
  esac
}

tunnel_ready() { [ -n "$(tunnel_url)" ] && tunnel_conn_ok; }

# Dừng chờ sớm nếu cloudflared đã chết (bị rate-limit, lỗi mạng...)
tunnel_ready_or_dead() { tunnel_ready || ! is_up "[c]loudflared.*--url"; }

# Mã HTTP của link công khai (000 = không phân giải/nối được từ máy này, chưa chắc là link hỏng)
link_code() {
  local u; u="$(tunnel_url)"; [ -n "$u" ] || { echo 000; return; }
  curl -s -o /dev/null -m 6 -w '%{http_code}' -H 'X-VPS-Src: self' "$u/api/keepalive" 2>/dev/null || echo 000
}
link_ok() { [ "$(link_code)" = "200" ]; }
# Link chắc chắn hỏng: Cloudflare trả 530/502/... (tunnel không có kết nối phía sau)
link_bad() {
  case "$(link_code)" in 200|000|"") return 1 ;; *) return 0 ;; esac
}

start_xvnc() {
  if is_up "[X]vnc.* :$DNUM "; then ok "Màn hình ảo TigerVNC ${c_dim}(đã chạy sẵn)${c_0}"; return 0; fi
  rm -f "/tmp/.X${DNUM}-lock" "/tmp/.X11-unix/X${DNUM}" "$RUN/gpu.json"   # màn hình mới -> dò lại GPU
  detach xvnc Xvnc ":$DNUM" -geometry "$GEOMETRY" -depth 24 -dpi 96 \
    -rfbport "$VNC_PORT" -localhost -SecurityTypes None -AlwaysShared -ac \
    -desktop "XFCE" -FrameRate 60
  if wait_for "Đang bật màn hình ảo (Xvnc)" 30 "" xvnc_ready; then
    xset s off -dpms >/dev/null 2>&1 || true
    xset r on >/dev/null 2>&1 || true
    ok "Màn hình ảo TigerVNC  ${c_dim}:$DNUM · $GEOMETRY${c_0}"
  else
    warn "Xvnc chưa lên – xem $LOG/xvnc.log"; return 1
  fi
}

# -----------------------------------------------------------------------------
#  GPU: phát hiện mỗi lần boot -> VirtualGL (EGL) -> kiểm chứng -> không được thì dùng CPU
#  Tắt hẳn: VPS_GPU=off bash vps.sh restart
# -----------------------------------------------------------------------------
VGL_BIN=/opt/VirtualGL/bin

gpu_name() {
  local n=""
  if command -v nvidia-smi >/dev/null 2>&1; then
    n="$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1)"
    nvidia-smi -L >/dev/null 2>&1 || n=""
  fi
  if [ -z "$n" ] && compgen -G "/dev/dri/renderD*" >/dev/null; then n="GPU (/dev/dri)"; fi
  echo "$n"
}

gpu_save() {   # active(0/1) tên renderer lý_do session(0/1)
  "$PYBIN" - "$RUN/gpu.json" "$@" <<'PY' || true
import json, sys
p, active, name, renderer, reason, session = sys.argv[1:7]
json.dump({"active": active == "1", "name": name, "renderer": renderer, "reason": reason,
           "session": session == "1"}, open(p, "w", encoding="utf-8"), ensure_ascii=False)
PY
}

dl_virtualgl() {
  local arch; arch="$(dpkg --print-architecture 2>/dev/null || echo amd64)"
  local deb="$ROOT/.virtualgl.deb"
  curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 --progress-bar -o "$deb" \
    "https://github.com/VirtualGL/virtualgl/releases/download/${VGL_VER}/virtualgl_${VGL_VER}_${arch}.deb" || return 1
  apt_do install -y --no-install-recommends libegl1 libgl1 libglu1-mesa libxv1 libxtst6 "$deb" || return 1
  rm -f "$deb"
  [ -x "$VGL_BIN/vglrun" ]
}

# NVIDIA trong container thường thiếu thư viện EGL hoặc file khai báo cho libglvnd
prepare_nvidia_egl() {
  command -v nvidia-smi >/dev/null 2>&1 || return 0
  local drv pkg
  if ! ldconfig -p | grep -q 'libEGL_nvidia\.so' && ! compgen -G "/usr/lib64-nvidia/libEGL_nvidia.so*" >/dev/null; then
    drv="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1)"
    pkg="libnvidia-gl-${drv%%.*}"
    # chỉ cài khi apt có đúng phiên bản driver đang chạy, tránh làm hỏng CUDA
    local ver; ver="$(apt-cache madison "$pkg" 2>/dev/null | awk -v d="$drv" 'index($3, d "-") == 1 {print $3; exit}')"
    [ -n "$ver" ] && apt_do install -y --no-install-recommends "$pkg=$ver"
  fi
  if ! grep -qs 'libEGL_nvidia' /usr/share/glvnd/egl_vendor.d/*.json /etc/glvnd/egl_vendor.d/*.json; then
    $SUDO mkdir -p /usr/share/glvnd/egl_vendor.d
    echo '{"file_format_version":"1.0.0","ICD":{"library_path":"libEGL_nvidia.so.0"}}' \
      | $SUDO tee /usr/share/glvnd/egl_vendor.d/10_nvidia.json >/dev/null
  fi
}

# Cần Xvnc đang chạy. Chỉ chạy một lần mỗi lần boot màn hình ảo.
detect_gpu() {
  [ -s "$RUN/gpu.json" ] && return 0
  rm -f "$RUN/gpu.dev" "$RUN/gpu.nosession"
  local name dev out r reason="Không phát hiện GPU, dựng hình bằng CPU."
  name="$(gpu_name)"
  if [ "${VPS_GPU:-auto}" = off ]; then
    gpu_save 0 "$name" "" "Đã tắt bằng VPS_GPU=off." 0; info "GPU: đã tắt theo VPS_GPU=off"; return 0
  fi
  if [ -z "$name" ]; then
    gpu_save 0 "" "" "$reason" 0; ok "Không thấy GPU ${c_dim}→ dùng CPU${c_0}"; return 0
  fi
  info "Phát hiện GPU: ${c_bold}$name${c_0}"
  if [ ! -x "$VGL_BIN/vglrun" ] && ! run_task "Đang cài VirtualGL $VGL_VER" "virtualgl" dl_virtualgl; then
    gpu_save 0 "$name" "" "Không cài được VirtualGL (xem virtualgl.log)." 0; warn "Không cài được VirtualGL → dùng CPU"; return 0
  fi
  run_task "Đang chuẩn bị thư viện EGL" "egl" prepare_nvidia_egl || true
  : > "$LOG/gpu.log"
  for dev in egl0 egl1 /dev/dri/card0 /dev/dri/card1; do
    case "$dev" in /dev/*) [ -e "$dev" ] || continue;; esac
    out="$(timeout 20 "$VGL_BIN/vglrun" -d "$dev" "$VGL_BIN/glxinfo" 2>&1)"
    { echo "=== $dev"; echo "$out" | grep -iE 'renderer|vendor|error|\[VGL\]'; } >>"$LOG/gpu.log"
    r="$(echo "$out" | sed -n 's/^OpenGL renderer string: *//p' | head -1)"
    if [ -n "$r" ] && ! echo "$r" | grep -qiE 'llvmpipe|softpipe|swrast|swiftshader|software'; then
      echo "$dev" > "$RUN/gpu.dev"
      gpu_save 1 "$name" "$r" "" 0
      ok "Dựng hình bằng GPU  ${c_dim}$r · $dev${c_0}"; return 0
    fi
  done
  gpu_save 0 "$name" "" "Có GPU nhưng OpenGL/EGL không dùng được (xem gpu.log)." 0
  warn "Có GPU nhưng không khởi tạo được EGL → dùng CPU. Xem: $LOG/gpu.log"
}

mark_gpu_session() {   # 1 = cả phiên XFCE chạy qua VirtualGL
  "$PYBIN" - "$RUN/gpu.json" "$1" <<'PY' || true
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
d["session"] = sys.argv[2] == "1"
json.dump(d, open(p, "w", encoding="utf-8"), ensure_ascii=False)
PY
}

# Các script phụ: đọc trạng thái GPU lúc CHẠY nên luôn đúng sau mỗi lần boot
write_gpu_wrappers() {
  cat > "$ROOT/bin/gpurun" <<EOF
#!/bin/sh
# Chạy lệnh qua VirtualGL nếu GPU dùng được; nếu không thì chạy thường.
case "\${LD_PRELOAD:-}" in *vglfaker*) exec "\$@";; esac
if [ -s "$RUN/gpu.dev" ]; then exec $VGL_BIN/vglrun -d "\$(cat "$RUN/gpu.dev")" "\$@"; fi
exec "\$@"
EOF
  cat > "$ROOT/bin/start-desktop" <<EOF
#!/bin/sh
if [ -e "$RUN/gpu.nosession" ]; then exec startxfce4; fi
exec "$ROOT/bin/gpurun" startxfce4
EOF
  chmod +x "$ROOT/bin/gpurun" "$ROOT/bin/start-desktop"
}

# -----------------------------------------------------------------------------
#  Âm thanh: PulseAudio riêng của desktop (loa ảo + micro ảo)
# -----------------------------------------------------------------------------
audio_ready() { pactl info >/dev/null 2>&1; }

start_audio() {
  if ! command -v pulseaudio >/dev/null 2>&1; then
    warn "Chưa có PulseAudio → không có âm thanh. Thử: bash vps.sh reinstall"; return 0
  fi
  if audio_ready; then ok "Âm thanh PulseAudio ${c_dim}(đã chạy sẵn)${c_0}"; return 0; fi
  pkill -f "[p]ulseaudio.*$ROOT/pulse.pa" 2>/dev/null || true
  rm -f "$RUN/pulse.sock"
  cat > "$ROOT/pulse.pa" <<EOF
load-module module-native-protocol-unix socket=$RUN/pulse.sock auth-anonymous=1
load-module module-null-sink sink_name=vps_speaker rate=48000 sink_properties=device.description=VPS-Speaker
load-module module-null-sink sink_name=vps_mic_sink rate=48000 sink_properties=device.description=VPS-Mic-Input
load-module module-remap-source source_name=vps_mic master=vps_mic_sink.monitor source_properties=device.description=VPS-Mic
set-default-sink vps_speaker
set-default-source vps_mic
EOF
  detach pulse env -u PULSE_SERVER pulseaudio -n -F "$ROOT/pulse.pa" --daemonize=no \
    --exit-idle-time=-1 --use-pid-file=no
  if wait_for "Đang bật âm thanh" 15 "" audio_ready; then
    ok "Âm thanh PulseAudio  ${c_dim}loa ảo + micro ảo${c_0}"
  else
    warn "PulseAudio chưa lên – xem $LOG/pulse.log (desktop vẫn chạy, chỉ thiếu tiếng)"
  fi
}

start_dbus() {
  if is_up "[d]bus-daemon.*$RUN/bus" && [ -S "$RUN/bus" ]; then ok "D-Bus session ${c_dim}(đã chạy sẵn)${c_0}"; return 0; fi
  pkill -f "[d]bus-daemon.*$RUN/bus" 2>/dev/null || true
  rm -f "$RUN/bus"
  local conf=/usr/share/dbus-1/session.conf
  dbus-daemon --config-file="$conf" --fork --address="unix:path=$RUN/bus" >>"$LOG/dbus.log" 2>&1 \
    || { warn "dbus-daemon lỗi – xem $LOG/dbus.log"; return 1; }
  ok "D-Bus session"
}

start_xfce() {
  if is_up "[x]fce4-session"; then ok "Desktop XFCE ${c_dim}(đã chạy sẵn)${c_0}"; return 0; fi
  # Dự phòng: bật xfconfd nếu D-Bus activation không tự lên
  local xc; xc="$(find /usr/lib /usr/libexec -maxdepth 4 -name xfconfd -type f 2>/dev/null | head -1)"
  if [ -n "$xc" ] && ! is_up "[x]fconfd"; then detach xfconfd "$xc"; sleep 1; fi
  write_gpu_wrappers
  detach xfce "$ROOT/bin/start-desktop"
  if [ -s "$RUN/gpu.dev" ] && [ ! -e "$RUN/gpu.nosession" ]; then
    if wait_for "Đang nạp desktop XFCE trên GPU" 30 "" xfce_gpu_ready && sleep 4 && xfce_gpu_ready; then
      mark_gpu_session 1; ok "Desktop XFCE  ${c_dim}(VirtualGL)${c_0}"; return 0
    fi
    warn "XFCE không ổn định qua VirtualGL → chạy lại phiên thường (Chrome vẫn dùng GPU)."
    touch "$RUN/gpu.nosession"; mark_gpu_session 0
    local p
    for p in "[x]fce4-session" "[x]fce4-panel" "[x]fwm4" "[x]fdesktop"; do pkill -f "$p" 2>/dev/null || true; done
    sleep 2
    detach xfce "$ROOT/bin/start-desktop"
  fi
  if wait_for "Đang nạp desktop XFCE" 40 "Thường 5–15 giây." xfce_ready; then
    ok "Desktop XFCE  ${c_dim}($(fmt_time "$WAITED"))${c_0}"
  else
    warn "XFCE chưa lên – xem $LOG/xfce.log"
  fi
}

start_web() {
  local sum; sum="$(cksum < "$ROOT/server.py" | cut -d' ' -f1)"
  if is_up "$ROOT/server.py"; then
    local alive=0 i
    for i in 1 2 3; do web_ready && { alive=1; break; }; sleep 1; done
    if [ "$alive" = 1 ] && [ "$(cat "$RUN/server.sum" 2>/dev/null)" = "$sum" ]; then
      ok "Web server + clipboard ${c_dim}(đã chạy sẵn)${c_0}"; return 0
    fi
    note "Web server treo hoặc có bản mới → khởi động lại."
    pkill -f -- "$ROOT/server.py" 2>/dev/null || true; sleep 1
    pkill -9 -f -- "$ROOT/server.py" 2>/dev/null || true
  fi
  echo "$sum" > "$RUN/server.sum"
  detach web "$PYBIN" "$ROOT/server.py"
  if wait_for "Đang bật web server" 20 "" web_ready; then
    ok "Web server + clipboard + bàn phím Việt  ${c_dim}:$WEB_PORT · gzip · cache${c_0}"
  else
    warn "Web server chưa lên – xem $LOG/web.log"; return 1
  fi
}

stop_tunnel_proc() {
  pkill -f "[c]loudflared.*--url" 2>/dev/null || true
  sleep 1
  pkill -9 -f "[c]loudflared.*--url" 2>/dev/null || true
}

launch_tunnel() {
  local proto="$1" mp=20241
  while port_busy "$mp"; do mp=$((mp + 1)); done
  echo "$mp" > "$RUN/cf.port"
  : > "$LOG/cloudflared.log"
  detach cloudflared "$ROOT/bin/cloudflared" tunnel --no-autoupdate \
    --protocol "$proto" --edge-ip-version 4 \
    --metrics "127.0.0.1:$mp" --url "http://127.0.0.1:$WEB_PORT"
}

# Chỉ trả về 0 khi tunnel đã kết nối thật (và link mở được, hoặc không kiểm tra được từ máy này)
start_tunnel() {
  if is_up "[c]loudflared.*--url" && tunnel_ready && ! link_bad; then
    ok "Cloudflare tunnel ${c_dim}(đã chạy sẵn, đang kết nối)${c_0}"; return 0
  fi
  rm -f "$ROOT/url.txt"
  local try proto
  for try in 1 2 3 4; do
    proto=http2; [ "$try" -ge 3 ] && proto=auto        # 2 lần đầu http2 (ổn định), sau đó thử QUIC
    stop_tunnel_proc
    if [ "$try" -gt 1 ]; then
      local extra=0
      grep -aqiE 'too many requests|429|1015|failed to request quick tunnel' "$LOG/cloudflared.log" 2>/dev/null && extra=20
      sleep $((try * 4 + extra))                        # chờ lâu hơn khi bị giới hạn tần suất
    fi
    launch_tunnel "$proto"
    wait_for "Đang xin link Cloudflare (lần $try/4, $proto)" 60 \
      "Thường 5–20 giây. Chỉ in link khi tunnel đã kết nối thật." tunnel_ready_or_dead || true
    if ! tunnel_ready; then
      warn "Lần $try: tunnel chưa kết nối được → thử lại"
      note "$(tail_line "$LOG/cloudflared.log")"
      continue
    fi
    ok "Tunnel đã kết nối ${c_dim}($(fmt_time "$WAITED"))${c_0}"
    if wait_for "Đang chờ link mở được (DNS lan truyền)" 75 \
         "Thêm 5–30 giây để link vào được." link_ok; then
      ok "Link đã mở được ${c_dim}($(fmt_time "$WAITED"))${c_0}"; return 0
    fi
    if link_bad; then
      warn "Lần $try: Cloudflare báo lỗi ($(link_code)) → tạo tunnel mới"; continue
    fi
    # Không phân giải được từ chính máy này nhưng tunnel đã đăng ký → link thường vẫn vào được từ ngoài
    warn "Máy này chưa phân giải được link, nhưng tunnel đã kết nối – thường vẫn mở được từ trình duyệt."
    return 0
  done
  stop_tunnel_proc
  warn "Không tạo được tunnel ổn định sau 4 lần. Xem $LOG/cloudflared.log"
  return 1
}

show_url() {
  local u; u="$(tunnel_url)"
  [ -n "$u" ] || { warn "Chưa có link tunnel."; return 1; }
  echo "$u" > "$ROOT/url.txt"
  echo
  echo "${c_g}${RULE}${c_0}"
  echo "  ${c_bold}${c_g}🎉  DESKTOP ĐÃ SẴN SÀNG!${c_0}"
  echo
  echo "  ${c_bold}🔗  Mở link này trên trình duyệt:${c_0}"
  echo
  echo "      ${c_bold}${c_b}$u${c_0}"
  echo
  echo "  ${c_dim}• Không cần mật khẩu · link đổi mỗi khi tunnel chạy lại${c_0}"
  echo "  ${c_dim}• Gặp lỗi 530/1033: đợi ~10 giây rồi F5 (script tự dựng lại tunnel nếu rớt)${c_0}"
  echo "  ${c_dim}• Link để dịch vụ ngoài ping giữ hoạt động: ${c_0}${c_b}$u/api/keepalive${c_0}"
  echo "  ${c_dim}• Thanh công cụ: bấm tay kéo ở mép PHẢI (Ctrl+Alt+M) · đổi vị trí trong Tùy biến${c_0}"
  echo "  ${c_dim}• Gõ tiếng Việt bằng bộ gõ máy bạn (UniKey…), Telex/VNI của web ở mục Bàn phím${c_0}"
  echo "  ${c_dim}• Xem lại link: bash vps.sh url   ·   Tắt: bash vps.sh stop${c_0}"
  echo "${c_g}${RULE}${c_0}"
}

ensure_services() {
  pkill -f "bin/fcitx5" 2>/dev/null || true     # dọn bộ gõ cũ nếu còn sót
  pkill -f "[p]lank" 2>/dev/null || true        # dọn dock Plank của bản Yaru nếu còn sót
  start_xvnc || return 1
  write_gpu_wrappers
  detect_gpu
  start_dbus || return 1
  start_audio
  start_xfce
  start_web
}


stop_all() {
  local p
  for p in "[c]loudflared.*--url" "$ROOT/server.py" "[p]lank" "[x]fce4-session" "[x]fconfd" "[p]ulseaudio.*$ROOT/pulse.pa" "bin/fcitx5" "[d]bus-daemon.*$RUN/bus" "[X]vnc.* :$DNUM "; do
    pkill -f -- "$p" 2>/dev/null || true
  done
  sleep 1
  rm -f "/tmp/.X${DNUM}-lock" "/tmp/.X11-unix/X${DNUM}" "$RUN/bus" "$RUN/server.sum" "$RUN/pulse.sock" "$RUN/gpu.json" "$RUN/gpu.dev" "$RUN/gpu.nosession" "$RUN/cf.port" "$ROOT/url.txt"
}

status() {
  local n
  echo
  echo "  ${c_bold}Trạng thái dịch vụ${c_0}"
  for n in "Màn hình ảo (Xvnc)|[X]vnc.* :$DNUM " "D-Bus|[d]bus-daemon.*$RUN/bus" "Desktop XFCE|[x]fce4-session" "Âm thanh (PulseAudio)|[p]ulseaudio.*$ROOT/pulse.pa" "Web + clipboard|$ROOT/server.py" "Cloudflare tunnel|[c]loudflared.*--url"; do
    if is_up "${n#*|}"; then echo "  ${c_g}●${c_0} ${n%%|*}  ${c_dim}đang chạy${c_0}"; else echo "  ${c_r}○${c_0} ${n%%|*}  ${c_dim}đã tắt${c_0}"; fi
  done
  show_url || true
}

tunnel_healthy() {
  is_up "[c]loudflared.*--url" || return 1
  tunnel_conn_ok || return 1
  link_bad && { sleep 3; link_bad && return 1; }      # cho phép 1 lần chập chờn
  return 0
}

monitor() {
  local last cur n=0 t0=$SECONDS bad=0
  last="$(tunnel_url)"
  trap 'spin_end; echo; ok "Đã thoát màn hình theo dõi. Desktop vẫn chạy nền."; note "Dừng hẳn: bash vps.sh stop"; exit 0' INT TERM
  echo
  info "Đang giữ desktop chạy, tự sửa dịch vụ và tunnel nếu bị lỗi."
  note "Ctrl+C chỉ thoát màn hình này, desktop vẫn chạy nền."
  [ "$IS_TTY" = 1 ] && printf '\e[?25l'
  while true; do
    if [ "$IS_TTY" = 1 ]; then
      printf '\r\e[2K  %s●%s Đang chạy  %s· %s ·  giám sát mỗi 20 giây%s' "$c_g" "$c_0" "$c_dim" "$(fmt_time $((SECONDS - t0)))" "$c_0"
    fi
    sleep 1; n=$((n + 1))
    if (( n % 20 == 0 )); then
      ensure_services >/dev/null 2>&1 || true
      if tunnel_healthy; then bad=0; else bad=$((bad + 1)); fi
      if (( bad >= 2 )); then                          # hỏng 2 lần liên tiếp (~40 giây) → dựng lại
        bad=0; spin_end
        warn "Tunnel mất kết nối / link lỗi → đang tạo lại…"
        start_tunnel >/dev/null 2>&1 || true
        [ "$IS_TTY" = 1 ] && printf '\e[?25l'
      fi
      cur="$(tunnel_url)"
      if [ -n "$cur" ] && [ "$cur" != "$last" ] && tunnel_conn_ok; then
        last="$cur"; spin_end; [ "$IS_TTY" = 1 ] && printf '\e[?25l'
        warn "Tunnel đổi link!"; show_url
      fi
    fi
  done
}

# -----------------------------------------------------------------------------
#  Main
# -----------------------------------------------------------------------------
cmd="${1:-start}"

case "$cmd" in
  stop)
    env_ready && load_env
    stop_all; ok "Đã tắt mọi thứ"; exit 0 ;;
  logs)
    ls "$LOG" 2>/dev/null
    for f in "$LOG"/*.log; do echo "${c_bold}───── $f${c_0}"; tail -n 15 "$f"; done; exit 0 ;;
  update-chrome)
    write_assets; FORCE_CHROME=1 ensure_chrome; exit $? ;;
  fix-novnc)
    pkill -f "$ROOT/server.py" 2>/dev/null || true
    rm -rf "$ROOT/noVNC/core" "$ROOT/noVNC/vendor" "$ROOT/noVNC/vnc.html"
    info "Đã xóa lõi noVNC cũ – sẽ tải lại ngay bên dưới." ;;
  gpu)
    cat "$RUN/gpu.json" 2>/dev/null; echo; cat "$LOG/gpu.log" 2>/dev/null; exit 0 ;;
  reinstall)
    rm -f "$ENV_STAMP" ;;
  url|status)
    env_ready || die "Chưa cài. Chạy: bash vps.sh"
    load_env; status; exit 0 ;;
  restart)
    env_ready && { load_env; stop_all; } ;;
  start|"") ;;
  *) die "Lệnh không hợp lệ: $cmd (start|stop|restart|status|url|logs|gpu|update-chrome|fix-novnc|reinstall)" ;;
esac

# Nếu đang chạy bản Yaru/Plank cũ (chưa áp XFCE thuần) thì tắt trước để nạp cấu hình sạch
if [ "$cmd" = "start" ] && env_ready \
   && [ "$(cat "$HOME_DIR/.config/.vps-xfce-plain" 2>/dev/null)" != "$WM_FIX_VER" ]; then
  ( load_env; stop_all ) >/dev/null 2>&1
fi

banner

step "Chuẩn bị thành phần"
write_assets
ok "Đã ghi web server và giao diện web"

step "Giao diện web (noVNC)"
ensure_novnc

step "Cloudflare Tunnel (tạo link công khai)"
ensure_cloudflared

step "Môi trường XFCE (apt)"
ensure_env

step "Google Chrome"
ensure_chrome || true

load_env
write_user_files

step "Khởi động desktop"
ensure_services || die "Khởi động thất bại. Chạy: bash vps.sh logs"

step "Tạo link truy cập"
if start_tunnel; then
  show_url
else
  warn "Chưa có link ổn định – đang giữ desktop chạy và tự thử lại tunnel trong nền."
fi
monitor
