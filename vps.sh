#!/usr/bin/env bash
# =============================================================================
#  vps.sh  -  XFCE Remote Console cho GitHub Codespaces / Debian / Ubuntu
#             (TigerVNC + noVNC + Cloudflare) - cài bằng apt
#             Desktop: XFCE thuần (có đủ nút thu nhỏ / phóng to / đóng)
#             Web: giao diện điều khiển + bộ gõ Telex/VNI chạy trên trình duyệt
#
#  Cách dùng:
#     bash vps.sh                 # cài (nếu chưa có) + chạy + in link tunnel
#     bash vps.sh status          # xem trạng thái + link
#     bash vps.sh url             # in link hiện tại
#     bash vps.sh logs            # xem log
#     bash vps.sh restart         # tắt rồi chạy lại mọi thứ (mất cửa sổ đang mở)
#     bash vps.sh stop            # tắt mọi thứ
#     bash vps.sh update-chrome   # cài lại Chrome bản mới nhất
#     bash vps.sh fix-novnc       # tải lại lõi noVNC (khi web báo lỗi core)
#     bash vps.sh reinstall       # cài lại gói hệ thống bằng apt (dữ liệu vẫn giữ)
#
#  Dữ liệu ($HOME của desktop) nằm ở: <thư mục script>/vps/home  -> bền vững.
#
#  Bàn phím: bộ gõ Telex/VNI chạy NGAY TRÊN TRÌNH DUYỆT rồi gửi ký tự Unicode qua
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

# Gói tùy chọn (vncconfig để đổi FPS lúc chạy) - thiếu cũng không sao
OPT_PKGS=(tigervnc-tools tigervnc-common)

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
import asyncio, base64, gzip, hashlib, os, re, socket, subprocess, sys, time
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
}


async def api_launch(request):
    try:
        j = await request.json()
        cmd = APPS[j.get("app")]
    except Exception:
        return web.json_response({"ok": False}, status=400)
    return web.json_response({"ok": await asyncio.to_thread(spawn, cmd)})


def restart_session():
    for p in ("xfce4-panel", "xfwm4", "xfdesktop", "xfce4-session"):
        run(["pkill", "-f", p], timeout=3)
    time.sleep(1.5)
    spawn(["startxfce4"])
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
TUN_RE = re.compile(rb"https://[a-z0-9-]+\.trycloudflare\.com")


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
    global cond, xlock
    cond, xlock = asyncio.Condition(), asyncio.Lock()
    app["watcher"] = asyncio.create_task(watcher())
    app["keymap"] = asyncio.create_task(keymap_task())
    app["monitor"] = asyncio.create_task(monitor_task())


def main():
    app = web.Application(client_max_size=80 * 1024 * 1024, middlewares=[track])
    r = app.router
    r.add_get("/websockify", ws_proxy)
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
<meta name="theme-color" content="#111622">
<title>XFCE Remote Console</title>
<link rel="preconnect" href="https://fonts.googleapis.com">
<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
<link href="https://fonts.googleapis.com/css2?family=DM+Sans:wght@400;500;600;700&family=JetBrains+Mono:wght@400;500&family=Plus+Jakarta+Sans:wght@500;600;700&display=swap" rel="stylesheet">
<link rel="modulepreload" href="./core/rfb.js">
<style>
:root{--bg:#080B10;--bar:#111622;--panel:#131926;--card:rgba(15,23,42,.7);--line:#1e293b;--line2:rgba(51,65,85,.8);
 --txt:#e2e8f0;--wht:#fff;--mut:#94a3b8;--mut2:#64748b;--acc:#E95420;--acc2:#d64817;--ok:#34d399;--warn:#fbbf24;--bad:#fb7185;--sky:#38bdf8;
 --fd:'Plus Jakarta Sans',system-ui,-apple-system,sans-serif;--fs:'DM Sans',system-ui,-apple-system,sans-serif;--fm:'JetBrains Mono',ui-monospace,monospace;--bh:48px}
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
html,body{margin:0;height:100%;overflow:hidden;background:var(--bg);color:var(--txt);font:13px/1.45 var(--fs)}
::selection{background:rgba(233,84,32,.3);color:#ffe9de}
button,input,textarea{font:inherit;color:inherit}button{cursor:pointer}[hidden]{display:none!important}
svg.i{width:14px;height:14px;fill:none;stroke:currentColor;stroke-width:2;stroke-linecap:round;stroke-linejoin:round;flex:none}

/* ---------- thanh trên cùng ---------- */
header{position:fixed;top:0;left:0;right:0;height:var(--bh);z-index:30;background:var(--bar);border-bottom:1px solid rgba(30,41,59,.9);
 display:flex;align-items:center;justify-content:space-between;gap:12px;padding:0 16px;user-select:none;transition:transform .22s}
.left{display:flex;align-items:center;gap:10px;min-width:0;flex:1;overflow:hidden;white-space:nowrap}
.brand{font:600 14px var(--fd);color:#fff;letter-spacing:-.2px}
.sl{color:#334155}
.st{display:flex;align-items:center;gap:6px;font-size:12px;font-weight:500}
.st.ok{color:var(--ok)}.st.warn{color:var(--warn)}.st.bad{color:var(--bad)}
.st .sp{width:12px;height:12px;border-radius:50%;border:2px solid rgba(251,191,36,.3);border-top-color:var(--warn);animation:sp .8s linear infinite}
.mono{font:12px var(--fm);color:var(--mut)}
.lat{font:11px var(--fm);padding:2px 8px;border-radius:99px;border:1px solid var(--line);color:var(--mut)}
.lat.ok{color:var(--ok)}.lat.warn{color:var(--warn)}.lat.bad{color:var(--bad)}
nav{display:flex;align-items:center;gap:6px;flex:none}
.tb{display:inline-flex;align-items:center;gap:6px;padding:6px 10px;border-radius:8px;font-size:12px;font-weight:500;white-space:nowrap;
 background:rgba(15,23,42,.7);border:1px solid var(--line);color:var(--txt);transition:.15s}
.tb:hover{background:#1e293b;border-color:#334155}
.tb.on{background:rgba(233,84,32,.15);border-color:rgba(233,84,32,.7);color:#fff}
.tb.pri{background:var(--acc);border-color:var(--acc);color:#fff;font-weight:600}.tb.pri:hover{background:var(--acc2)}
.tb .a{color:var(--acc)}.tb .g{color:var(--ok)}.tb .s{color:var(--sky)}
#stage{position:fixed;left:0;right:0;bottom:0;top:var(--bh);background:#000}
body.fs header{transform:translateY(-100%);box-shadow:0 12px 40px rgba(0,0,0,.6)}
body.fs.bar header{transform:none}
body.fs #stage{top:0}
body.fs .hide-fs{display:none}
#stage>div{background:#000!important}

/* ---------- bảng thả xuống ---------- */
#scrim{position:fixed;inset:0;z-index:40;display:none}
#scrim.on{display:block;background:rgba(0,0,0,.28)}
.panel{position:fixed;top:calc(var(--bh) + 8px);right:16px;z-index:50;width:430px;max-width:calc(100vw - 24px);max-height:calc(100vh - 72px);overflow:auto;
 background:var(--panel);border:1px solid var(--line2);border-radius:12px;box-shadow:0 25px 60px rgba(0,0,0,.6);padding:16px;display:none}
.panel.on{display:block;animation:pop .16s ease-out}
body.fs .panel{top:calc(var(--bh) + 8px)}
@keyframes pop{from{opacity:0;transform:translateY(-6px)}}
.ph{display:flex;align-items:center;justify-content:space-between;padding-bottom:12px;margin-bottom:12px;border-bottom:1px solid var(--line)}
.ph h2{margin:0;display:flex;align-items:center;gap:8px;font:600 14px var(--fd);color:#fff}
.ph h2 svg{color:var(--acc);width:16px;height:16px}
.lnk{background:none;border:0;color:var(--mut);font-size:12px;padding:2px 4px}.lnk:hover{color:#fff}
.lab{display:block;margin:0 0 6px;color:var(--mut);font-size:12px;font-weight:500}
.blk{margin-bottom:14px}.blk:last-child{margin-bottom:0}
.opt{display:flex;width:100%;text-align:left;gap:10px;align-items:flex-start;padding:9px 11px;margin-bottom:6px;border-radius:9px;
 background:var(--card);border:1px solid var(--line);transition:.15s}
.opt:hover{border-color:#334155}
.opt.on{border-color:rgba(233,84,32,.75);background:rgba(233,84,32,.1)}
.opt .r{flex:none;width:14px;height:14px;margin-top:2px;border-radius:50%;border:2px solid #475569}
.opt.on .r{border-color:var(--acc);background:radial-gradient(var(--acc) 40%,transparent 45%)}
.opt b{display:block;font-size:12.5px;font-weight:600;color:#fff}.opt small{color:var(--mut);font-size:11.5px;display:block}
.grid{display:grid;gap:6px}.g2{grid-template-columns:1fr 1fr}.g3{grid-template-columns:repeat(3,1fr)}
.chip{padding:8px 6px;border-radius:9px;background:var(--card);border:1px solid var(--line);text-align:center;transition:.15s;font-size:12px}
.chip:hover{border-color:#334155;background:#1e293b}
.chip.on{border-color:rgba(233,84,32,.75);background:rgba(233,84,32,.12);color:#fff}
.chip b{display:block;font:500 12px var(--fm)}.chip small{display:block;color:var(--mut);font-size:10.5px}
.chip.app{padding:11px 6px;display:flex;flex-direction:column;align-items:center;gap:5px}.chip.app .e{font-size:20px;line-height:1}
.row{display:flex;gap:8px;align-items:center}
.inp{width:100%;padding:7px 9px;border-radius:8px;background:rgba(2,6,23,.6);border:1px solid var(--line);color:#fff;font:12.5px var(--fm);outline:none}
.inp:focus{border-color:var(--acc)}
textarea.inp{resize:vertical;min-height:64px;font-family:var(--fs)}
.btn{padding:7px 12px;border-radius:8px;border:1px solid var(--line);background:#1e293b;color:var(--txt);font-size:12px;font-weight:600;transition:.15s;white-space:nowrap}
.btn:hover{background:#334155}.btn.pri{background:var(--acc);border-color:var(--acc);color:#fff}.btn.pri:hover{background:var(--acc2)}
.btn.w{width:100%}.btn.bad{color:var(--bad)}
.tog{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:10px 12px;border-radius:9px;background:var(--card);border:1px solid var(--line);margin-bottom:6px}
.tog b{display:block;font-size:12.5px;color:#fff}.tog small{color:var(--mut);font-size:11.5px}
.sw{flex:none;width:38px;height:22px;border-radius:99px;border:0;background:#334155;position:relative;transition:.2s;padding:0}
.sw:after{content:"";position:absolute;top:3px;left:3px;width:16px;height:16px;border-radius:50%;background:#fff;transition:.2s}
.sw.on{background:var(--acc)}.sw.on:after{transform:translateX(16px)}
.note{padding:8px 10px;border-radius:9px;font-size:11.5px;line-height:1.4;margin-bottom:10px;background:rgba(245,158,11,.1);border:1px solid rgba(245,158,11,.3);color:#fde68a}
.note.ok{background:rgba(52,211,153,.08);border-color:rgba(52,211,153,.3);color:#a7f3d0}
.prev{max-height:110px;overflow:auto;padding:9px;border-radius:9px;background:rgba(2,6,23,.6);border:1px solid var(--line);font:12px var(--fm);white-space:pre-wrap;word-break:break-all;color:var(--txt)}
.prev img{max-width:100%;max-height:100px;display:block;border-radius:6px}
.kmods{display:grid;grid-template-columns:repeat(4,1fr);gap:6px}
.kmods .chip{font:600 12px var(--fm);padding:9px 4px}
kbd{padding:1px 6px;border-radius:5px;border:1px solid #334155;background:#1e293b;font:11px var(--fm)}
.stat{display:grid;grid-template-columns:1fr 1fr;gap:6px;font-size:11.5px;color:var(--mut)}.stat span b{color:var(--txt);font-weight:500}

/* ---------- màn hình chờ ---------- */
#splash{position:fixed;inset:0;z-index:80;display:grid;place-items:center;transition:opacity .4s,visibility .4s;
 background:radial-gradient(1000px 640px at 15% 10%,#1c2540 0,transparent 60%),radial-gradient(900px 600px at 90% 95%,#3a1b12 0,transparent 55%),var(--bg)}
#splash.hide{opacity:0;visibility:hidden;pointer-events:none}
.card{width:min(400px,90vw);padding:28px;border-radius:16px;background:var(--panel);border:1px solid var(--line2);text-align:center;box-shadow:0 30px 80px rgba(0,0,0,.6)}
.logo{width:52px;height:52px;margin:0 auto 12px;border-radius:50%;display:grid;place-items:center;background:var(--acc);box-shadow:0 8px 28px rgba(233,84,32,.4)}
.logo svg{width:26px;height:26px;stroke:#fff;fill:none;stroke-width:2}
.card h1{margin:0 0 4px;font:700 19px var(--fd);color:#fff}.card p{margin:0 0 16px;color:var(--mut)}
.steps{list-style:none;margin:0 0 16px;padding:0;text-align:left;display:grid;gap:6px}
.steps li{display:flex;align-items:center;gap:10px;padding:8px 11px;border-radius:9px;background:var(--card);border:1px solid var(--line);color:var(--mut)}
.steps li i{width:9px;height:9px;border-radius:50%;background:#334155;flex:none}
.steps li.run{color:var(--txt)}.steps li.run i{background:var(--warn);animation:pl 1s infinite}
.steps li.done{color:var(--txt)}.steps li.done i{background:var(--ok)}.steps li.err i{background:var(--bad)}
@keyframes pl{50%{opacity:.3}}@keyframes sp{to{transform:rotate(360deg)}}
.spin{width:24px;height:24px;margin:0 auto;border-radius:50%;border:3px solid #1e293b;border-top-color:var(--acc);animation:sp .9s linear infinite}
#err{margin-top:8px;padding:12px;border-radius:10px;background:rgba(251,113,133,.08);border:1px solid rgba(251,113,133,.35);text-align:left}
#err b{display:block;color:var(--bad);margin-bottom:3px}#err span{display:block;color:var(--mut);margin-bottom:10px}
#recon{position:fixed;top:calc(var(--bh) + 10px);left:50%;transform:translateX(-50%);z-index:35;padding:6px 14px;border-radius:99px;background:var(--panel);border:1px solid rgba(251,191,36,.5);color:var(--warn);font-size:12px;display:flex;gap:8px;align-items:center}
body.fs #recon{top:10px}
#toast{position:fixed;left:50%;bottom:22px;z-index:90;max-width:90vw;padding:8px 16px;border-radius:99px;background:var(--panel);border:1px solid var(--line2);
 opacity:0;transform:translate(-50%,10px);transition:.22s;pointer-events:none;font-size:12.5px;color:#fff}
#toast.show{opacity:1;transform:translate(-50%,0)}
#sink{position:fixed;left:0;bottom:0;width:1px;height:1px;opacity:0;border:0;padding:0;resize:none;z-index:-1}
#fsbtn{position:fixed;top:0;left:50%;transform:translateX(-50%);z-index:29;width:60px;height:6px;border-radius:0 0 6px 6px;background:rgba(233,84,32,.55);display:none}
body.fs #fsbtn{display:block}body.fs.bar #fsbtn{display:none}

/* ---------- làm đẹp bảng cài đặt ---------- */
.panel{width:460px;padding:18px;border-radius:18px;background:linear-gradient(180deg,rgba(25,32,50,.97),rgba(14,19,32,.97));
 -webkit-backdrop-filter:blur(18px);backdrop-filter:blur(18px);border:1px solid rgba(71,85,105,.55);
 box-shadow:0 30px 80px rgba(0,0,0,.65),inset 0 1px 0 rgba(255,255,255,.05);scrollbar-width:thin;scrollbar-color:#334155 transparent}
.panel::-webkit-scrollbar{width:8px}.panel::-webkit-scrollbar-thumb{background:#334155;border-radius:99px}
.ph{padding-bottom:14px;margin-bottom:14px}
.ph h2{gap:10px;font-size:15px}
.ph h2 svg{width:30px;height:30px;padding:7px;border-radius:9px;background:linear-gradient(135deg,rgba(233,84,32,.28),rgba(233,84,32,.08));
 border:1px solid rgba(233,84,32,.35);color:#ff8a5c}
.lnk{padding:5px 10px;border-radius:8px;border:1px solid var(--line);background:rgba(15,23,42,.6)}.lnk:hover{background:#1e293b}
.panel .blk{padding:13px;border-radius:14px;background:rgba(2,6,23,.38);border:1px solid rgba(51,65,85,.5);margin-bottom:12px}
.panel .blk:last-child{margin-bottom:0}
.lab{margin:0 0 10px;font:600 10.5px var(--fd);letter-spacing:.08em;text-transform:uppercase;color:#8da2c0}
.lab em{font-style:normal;margin-left:8px;padding:1px 7px;border-radius:99px;background:rgba(233,84,32,.16);color:#ffa27d;letter-spacing:0;text-transform:none;font-weight:600}
.opt,.tog,.chip{transition:border-color .15s,background .15s,box-shadow .15s,transform .1s}
.opt:hover,.chip:hover{border-color:#475569}.chip:active,.opt:active,.seg button:active{transform:scale(.98)}
.opt.on,.chip.on{box-shadow:0 0 0 1px rgba(233,84,32,.45) inset,0 6px 18px rgba(233,84,32,.12)}
.panel .tog{background:rgba(15,23,42,.55)}
.hint{margin-top:8px;font-size:11.5px;line-height:1.45;color:var(--mut)}.hint.bad{color:#fda4af}.hint.ok{color:#86efac}
.seg{display:flex;gap:3px;padding:3px;border-radius:12px;background:rgba(2,6,23,.7);border:1px solid var(--line)}
.seg button{flex:1;min-width:0;padding:8px 4px;border:0;border-radius:9px;background:transparent;color:var(--mut);font:600 12.5px var(--fm);transition:.15s;text-align:center;line-height:1.15}
.seg button:hover{color:#fff;background:rgba(51,65,85,.35)}
.seg button.on{background:linear-gradient(180deg,#f06a37,var(--acc2));color:#fff;box-shadow:0 5px 16px rgba(233,84,32,.38)}
.seg button small{display:block;margin-top:2px;font:500 9.5px var(--fs);opacity:.75}
.rng-row{display:flex;align-items:center;gap:12px}
input.rng{-webkit-appearance:none;appearance:none;flex:1;height:6px;border-radius:99px;outline:none;cursor:pointer;
 background:linear-gradient(90deg,var(--acc) var(--p,50%),#243049 var(--p,50%))}
input.rng::-webkit-slider-thumb{-webkit-appearance:none;width:20px;height:20px;border-radius:50%;background:#fff;border:4px solid var(--acc);box-shadow:0 3px 10px rgba(0,0,0,.55)}
input.rng::-moz-range-thumb{width:12px;height:12px;border-radius:50%;background:#fff;border:4px solid var(--acc);box-shadow:0 3px 10px rgba(0,0,0,.55)}
.rng-val{min-width:30px;padding:4px 7px;text-align:center;border-radius:8px;background:#1e293b;border:1px solid var(--line);font:600 12.5px var(--fm);color:#fff}
.tiles{display:grid;grid-template-columns:repeat(3,1fr);gap:8px;margin-bottom:12px}
.tile{padding:11px 6px;border-radius:13px;text-align:center;background:linear-gradient(180deg,rgba(30,41,59,.6),rgba(15,23,42,.6));border:1px solid var(--line)}
.tile b{display:block;font:700 17px var(--fd);color:#fff;white-space:nowrap}
.tile span{display:block;margin-top:2px;font-size:10px;letter-spacing:.07em;text-transform:uppercase;color:var(--mut)}
.tile.ok b{color:var(--ok)}.tile.warn b{color:var(--warn)}.tile.bad b{color:var(--bad)}

/* ---------- ping giữ hoạt động từ bên ngoài ---------- */
.xpill{flex:none;padding:3px 10px;border-radius:99px;font:600 11px var(--fd);background:rgba(148,163,184,.08);color:var(--mut);border:1px solid var(--line)}
.xpill.ok,.xpill.warn,.xpill.bad{border-color:currentColor}
.xpill.ok{color:var(--ok)}.xpill.warn{color:var(--warn)}.xpill.bad{color:var(--bad)}
.xrow{display:flex;align-items:center;gap:8px;padding:7px 9px;border-radius:9px;margin-bottom:5px;background:rgba(15,23,42,.55);border:1px solid var(--line);font-size:11.5px}
.xrow .d{flex:none;width:8px;height:8px;border-radius:50%;background:#64748b}
.xrow.ok .d{background:var(--ok)}.xrow.warn .d{background:var(--warn)}.xrow.bad .d{background:var(--bad)}
.xrow code{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;font:500 11.5px var(--fm);color:var(--txt)}
.xrow .ms{flex:none;color:var(--mut);font:11px var(--fm)}
.xrow.bad .ms{color:var(--bad)}
.xcp{flex:none;padding:3px 8px;border-radius:7px;font-size:11px;cursor:pointer;background:#1e293b;color:var(--txt);border:1px solid var(--line)}
.xcp:hover{border-color:var(--acc)}

@media(max-width:700px){
 .brand~.sl,.mono,.hide-m,.tb .t{display:none}
 .tb{padding:7px 9px}
 .panel{left:0;right:0;top:auto;bottom:0;width:100%;max-width:none;max-height:82vh;border-radius:16px 16px 0 0;padding-bottom:max(16px,env(safe-area-inset-bottom))}
 header{padding:0 10px}
}
</style>
</head>
<body>
<div id="stage"></div>
<textarea id="sink" autocapitalize="off" autocomplete="off" autocorrect="off" spellcheck="false" aria-hidden="true" tabindex="-1"></textarea>
<div id="fsbtn"></div>

<header>
  <div class="left">
    <span class="brand">XFCE Desktop</span><span class="sl">/</span>
    <div class="st" id="st"><span class="sp"></span><span id="stT">Đang khởi động…</span></div>
    <span class="mono hide-m" id="resTxt"></span>
    <span class="lat hide-m" id="lat">— ms</span>
  </div>
  <nav>
    <button class="tb" data-tab="res"><svg class="i a" data-i="monitor"></svg><span class="t">Độ phân giải</span></button>
    <button class="tb" data-tab="perf"><svg class="i" data-i="gauge" style="color:#fbbf24"></svg><span class="t">Hiệu năng</span></button>
    <button class="tb" data-tab="clip"><svg class="i g" data-i="clip"></svg><span class="t">Clipboard</span></button>
    <button class="tb" data-tab="kbd"><svg class="i" data-i="kbd" style="color:#c4b5fd"></svg><span class="t">Bàn phím</span></button>
    <button class="tb" data-tab="util"><svg class="i" data-i="sliders"></svg><span class="t">Tiện ích</span></button>
    <button class="tb hide-m" id="bChrome" title="Mở Google Chrome"><svg class="i s" data-i="globe"></svg><span class="t">Chrome</span></button>
    <button class="tb" id="bRe" title="Kết nối lại"><svg class="i" data-i="refresh"></svg></button>
    <button class="tb pri" id="bFs" title="Toàn màn hình"><svg class="i" data-i="max"></svg><span class="t">Full Screen</span></button>
  </nav>
</header>
<div id="scrim"></div>

<!-- Độ phân giải -->
<div class="panel" id="p-res" role="dialog" aria-label="Độ phân giải">
  <div class="ph"><h2><svg class="i" data-i="monitor"></svg>Độ phân giải &amp; hiển thị</h2><button class="lnk" data-close>Đóng</button></div>
  <div class="blk"><span class="lab">Chế độ hiển thị</span><div id="scaleOpts"></div></div>
  <div class="blk"><span class="lab">Độ phân giải có sẵn</span><div class="grid g3" id="presets"></div></div>
  <div class="blk"><span class="lab">Tùy chỉnh (rộng × cao)</span>
    <div class="row"><input class="inp" id="cw" inputmode="numeric"><span>×</span><input class="inp" id="ch" inputmode="numeric">
    <button class="btn pri" id="cApply">Áp dụng</button></div>
    <div class="mono" style="margin-top:6px" id="vpInfo"></div></div>
</div>

<!-- Hiệu năng -->
<div class="panel" id="p-perf" role="dialog" aria-label="Hiệu năng">
  <div class="ph"><h2><svg class="i" data-i="gauge"></svg>Hiệu năng &amp; độ trễ</h2><button class="lnk" data-close>Đóng</button></div>
  <div class="tiles">
    <div class="tile" id="tPing"><b id="pfPing">—</b><span>Ping</span></div>
    <div class="tile"><b id="pfFpsT">60</b><span>FPS</span></div>
    <div class="tile"><b id="pfRes">—</b><span>Độ phân giải</span></div>
  </div>
  <div class="blk"><span class="lab">Cấu hình nhanh</span><div class="grid g3" id="pfProfiles"></div><div class="hint" id="pfDesc"></div></div>
  <div class="blk"><span class="lab">Tốc độ khung hình <em>mặc định 60</em></span><div class="seg" id="pfFps"></div><div class="hint" id="pfFpsNote"></div></div>
  <div class="blk">
    <span class="lab">Chất lượng ảnh</span>
    <div class="rng-row"><input class="rng" id="rq" type="range" min="0" max="9" step="1"><span class="rng-val" id="rqv"></span></div>
    <div class="hint">Cao = nét hơn nhưng nặng hơn. Giảm khi bị giật / lag.</div>
    <span class="lab" style="margin-top:14px">Mức nén</span>
    <div class="rng-row"><input class="rng" id="rc" type="range" min="0" max="9" step="1"><span class="rng-val" id="rcv"></span></div>
    <div class="hint">Cao = ít băng thông hơn nhưng tốn CPU máy chủ hơn.</div>
  </div>
  <div class="blk"><span class="lab">Giới hạn độ phân giải</span><div class="seg" id="pfCap"></div><div class="hint" id="pfCapNote"></div></div>
  <div class="tog"><div><b>Tự giảm chất lượng khi mạng chậm</b><small>Theo ping, tự tăng lại khi mạng ổn · không đổi FPS</small></div><button class="sw" id="swAdapt" role="switch"></button></div>
  <button class="btn w" id="pfReset" style="margin-top:8px">↺ Về mặc định (60 FPS · Cân bằng)</button>
</div>

<!-- Clipboard -->
<div class="panel" id="p-clip" role="dialog" aria-label="Clipboard">
  <div class="ph"><h2><svg class="i" data-i="clip"></svg>Clipboard (chữ &amp; ảnh)</h2><button class="lnk" data-close>Đóng</button></div>
  <div class="tog"><div><b>Tự động đồng bộ 2 chiều</b><small id="clipLive"></small></div><button class="sw" id="swClip" role="switch"></button></div>
  <div class="note" id="clipPerm" hidden>Cấp quyền đọc clipboard để tự gửi chữ/ảnh từ máy bạn lên XFCE khi quay lại tab.
    <button class="btn" style="margin-top:6px" id="clipGrant">Cấp quyền</button></div>
  <div class="blk"><span class="lab">Nội dung mới nhất <span id="clipMeta" class="mono"></span></span>
    <div class="prev" id="clipPrev">Chưa có nội dung.</div>
    <div class="row" style="margin-top:8px"><button class="btn w" id="clipToLocal">Sao chép về máy bạn</button>
    <button class="btn w" id="clipFromLocal">Dán từ máy → XFCE</button></div></div>
  <div class="blk"><span class="lab">Gửi chữ lên XFCE</span><textarea class="inp" id="clipText" placeholder="Nhập hoặc dán văn bản…"></textarea>
    <div class="row" style="margin-top:8px"><button class="btn pri w" id="clipSend">Gửi lên clipboard XFCE</button>
    <button class="btn w" id="clipType">Gõ thẳng vào ứng dụng</button></div>
    <div class="mono" style="margin-top:6px">“Gõ thẳng” nhập từng ký tự (hữu ích khi không dán được).</div></div>
</div>

<!-- Bàn phím -->
<div class="panel" id="p-kbd" role="dialog" aria-label="Bàn phím">
  <div class="ph"><h2><svg class="i" data-i="kbd"></svg>Bàn phím &amp; bộ gõ</h2><button class="lnk" data-close>Đóng</button></div>
  <div class="blk"><span class="lab">Kiểu gõ tiếng Việt <span class="mono" id="imeState"></span></span><div id="imeOpts"></div></div>
  <div class="blk"><span class="lab">Phím giữ (bấm trước, rồi gõ/bấm chuột)</span>
    <div class="kmods" id="mods"><button class="chip" data-m="Ctrl">Ctrl</button><button class="chip" data-m="Alt">Alt</button><button class="chip" data-m="Shift">Shift</button><button class="chip" data-m="Super">Win</button></div></div>
  <div class="blk"><span class="lab">Phím tắt nhanh</span><div class="grid g3" id="keys"></div></div>
  <div class="blk grid g2"><button class="btn" id="bSoft">⌨ Bàn phím điện thoại</button><button class="btn" id="bRel">Nhả mọi phím kẹt</button></div>
</div>

<!-- Tiện ích -->
<div class="panel" id="p-util" role="dialog" aria-label="Tiện ích">
  <div class="ph"><h2><svg class="i" data-i="sliders"></svg>Tiện ích</h2><button class="lnk" data-close>Đóng</button></div>
  <div class="blk"><span class="lab">Mở nhanh ứng dụng</span><div class="grid g3" id="apps"></div></div>
  <div class="blk">
    <div class="tog"><div><b>Chỉ xem (khóa điều khiển)</b><small>Chặn chuột &amp; bàn phím gửi lên desktop</small></div><button class="sw" id="swView"></button></div>
    <div class="tog"><div><b>Ẩn thanh panel XFCE</b><small>Tự ẩn thanh panel của desktop</small></div><button class="sw" id="swPanel"></button></div>
    <div class="tog"><div><b>Giữ kết nối (chống ngủ)</b><small id="kaDesc">Ping nền + Wake Lock + âm thanh im lặng</small></div><button class="sw" id="swKa"></button></div>
  </div>
  <div class="blk"><div class="stat" id="kaStat"></div></div>
  <div class="blk" id="extBlk">
    <span class="lab">Ping giữ hoạt động từ bên ngoài <em>qua Cloudflare Tunnel</em></span>
    <div class="tog"><div><b id="extT">Đang kiểm tra…</b><small id="extS"></small></div><span class="xpill" id="extP">…</span></div>
    <div class="stat" id="extStat"></div>
    <span class="lab" style="margin-top:14px">Trạng thái API <em id="extChk"></em></span>
    <div id="extRows"></div>
    <div class="hint" id="extHint"></div>
  </div>
  <div class="grid g2">
    <button class="btn" id="bShot">📷 Chụp màn hình</button>
    <button class="btn" id="bHealth">🔗 Sao chép link health</button>
    <button class="btn bad" id="bRestart" style="grid-column:span 2">↻ Khởi động lại phiên XFCE</button>
  </div>
</div>

<div id="recon" hidden><span class="sp" style="width:12px;height:12px;border-radius:50%;border:2px solid rgba(251,191,36,.3);border-top-color:var(--warn);animation:sp .8s linear infinite"></span>Mất kết nối – đang tự nối lại…</div>

<div id="splash"><div class="card">
  <div class="logo"><svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="3"/><circle cx="12" cy="4" r="1.6"/><circle cx="5" cy="16" r="1.6"/><circle cx="19" cy="16" r="1.6"/></svg></div>
  <h1>XFCE Desktop</h1><p id="sub">Đang khởi động…</p>
  <ul class="steps"><li id="s1"><i></i>Tải lõi noVNC</li><li id="s2"><i></i>Kết nối máy chủ</li><li id="s3"><i></i>Vào desktop</li></ul>
  <div class="spin" id="spin"></div>
  <div id="err" hidden><b id="errT"></b><span id="errM"></span><button class="btn pri w" id="errRe">Thử lại</button></div>
</div></div>
<div id="toast"></div>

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
  monitor: '<rect width="20" height="14" x="2" y="3" rx="2"/><path d="M8 21h8M12 17v4"/>',
  clip: '<rect width="8" height="4" x="8" y="2" rx="1"/><path d="M16 4h2a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2h2"/>',
  kbd: '<rect width="20" height="14" x="2" y="5" rx="2"/><path d="M6 9h.01M10 9h.01M14 9h.01M18 9h.01M8 13h8"/>',
  sliders: '<path d="M4 21v-7M4 10V3M12 21v-9M12 8V3M20 21v-5M20 12V3M1 14h6M9 8h6M17 16h6"/>',
  globe: '<circle cx="12" cy="12" r="10"/><path d="M2 12h20M12 2a15 15 0 0 1 0 20 15 15 0 0 1 0-20"/>',
  refresh: '<path d="M3 12a9 9 0 0 1 15-6.7L21 8M21 3v5h-5M21 12a9 9 0 0 1-15 6.7L3 16M3 21v-5h5"/>',
  max: '<path d="M15 3h6v6M9 21H3v-6M21 3l-7 7M3 21l7-7"/>',
  gauge: '<path d="M3.3 18a10 10 0 1 1 17.4 0"/><path d="M12 14l4-5"/><circle cx="12" cy="14" r="1.4"/>'
};
$$('svg[data-i]').forEach(s => { s.setAttribute('viewBox', '0 0 24 24'); s.innerHTML = ICONS[s.dataset.i] || ''; });

/* ---------------------------------------------------------------- hằng số */
const SCALES = [
  { id: 'auto', t: 'Tự động vừa khít', d: 'Desktop tự đổi độ phân giải theo cửa sổ / toàn màn hình – không viền đen (khuyên dùng)' },
  { id: 'fit', t: 'Giữ tỉ lệ (có thể có viền đen)', d: 'Độ phân giải cố định, co giãn vừa khung' },
  { id: 'remote', t: 'Đồng bộ 1:1 (không giới hạn)', d: 'Theo cửa sổ, pixel thật – nét nhất nhưng nặng nhất' },
  { id: 'native', t: 'Kích thước gốc', d: 'Giữ nguyên pixel thật, cuộn nếu lớn hơn màn hình' }
];
const RES = [[1920, 1080, 'Full HD'], [1600, 900, 'HD+'], [1440, 900, '16:10'], [1366, 768, 'Laptop'], [1280, 720, 'HD'], [1024, 768, '4:3']];
const IMES = [
  { id: 'telex', t: 'Telex giản lược', d: 'aa ee oo aw ow uw dd · sắc s, huyền f, hỏi r, ngã x, nặng j. Giữ nguyên “w” đầu từ (web, word).' },
  { id: 'vni', t: 'VNI', d: 'Gõ số: 1–5 là dấu, 6 mũ, 7 móc, 8 trăng, 9 là đ, 0 xóa dấu.' },
  { id: 'direct', t: 'Gõ thẳng (UniKey/EVKey máy bạn)', d: 'Không xử lý gì thêm – dùng khi máy bạn đã có bộ gõ tiếng Việt riêng.' },
  { id: 'os', t: 'Bộ gõ hệ điều hành (macOS/IBus/Gboard)', d: 'Nhập qua ô ẩn để IME của máy hoạt động; phím đặc biệt vẫn gửi bình thường.' }
];
const SHORT = [
  ['Alt+Tab', 'Đổi cửa sổ'], ['Super', 'Menu ứng dụng'], ['Esc', ''], ['Tab', ''], ['Ctrl+Alt+T', 'Terminal'], ['Alt+F4', 'Đóng cửa sổ'],
  ['Ctrl+C', 'Sao chép'], ['Ctrl+V', 'Dán'], ['Ctrl+Z', 'Hoàn tác'], ['Print', 'Chụp màn hình'], ['Ctrl+Alt+Del', ''], ['Ctrl+Shift+Esc', 'Task manager']
];
const APPS = [['terminal', '⌨️', 'Terminal'], ['chrome', '🌐', 'Chrome'], ['files', '📁', 'Tệp'], ['editor', '📝', 'Soạn thảo'], ['monitor', '📈', 'htop'], ['settings', '⚙️', 'Cài đặt']];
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
let ime = store.get('ime', 'telex'); if (!IMES.some(s => s.id === ime)) ime = 'telex';
let clipOn = store.get('clip', true), viewOnly = false, keepOn = store.get('keep', true), panelHid = false, permOK = false;
let resW = 0, resH = 0;
const coarse = matchMedia('(pointer:coarse)').matches;

/* ---------------------------------------------------------------- tiện ích UI */
let toastT;
function toast(t, ms = 1800) { const e = $('#toast'); e.textContent = t; e.classList.add('show'); clearTimeout(toastT); toastT = setTimeout(() => e.classList.remove('show'), ms); }
function setStatus(t, cls) {
  const st = $('#st'); st.className = 'st ' + (cls || 'warn');
  st.innerHTML = cls === 'ok' ? '<svg class="i" viewBox="0 0 24 24"><path d="M5 12.5 10 17.5 19 7"/></svg><span></span>' : cls === 'bad' ? '<svg class="i" viewBox="0 0 24 24"><path d="M6 6l12 12M18 6 6 18"/></svg><span></span>' : '<span class="sp"></span><span></span>';
  st.lastChild.textContent = t;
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
const focusRemote = () => { if (ime === 'os' || (coarse && sinkWanted)) sink.focus({ preventScroll: true }); else rfb && rfb.focus(); };
// nút bấm không cướp focus của màn hình điều khiển
document.addEventListener('mousedown', e => { if (e.target.closest('header button, .chip, .opt, .sw, .btn, .lnk, .seg button')) e.preventDefault(); });

/* ---------------------------------------------------------------- bảng điều khiển */
function openPanel(id) {
  panelOpen = id === panelOpen ? null : id;
  $$('.panel').forEach(p => p.classList.toggle('on', p.id === 'p-' + panelOpen));
  $$('[data-tab]').forEach(b => b.classList.toggle('on', b.dataset.tab === panelOpen));
  $('#scrim').classList.toggle('on', !!panelOpen);
  if (panelOpen === 'res') { syncRes(); paintRes(); }
  if (panelOpen === 'perf') paintPerf();
  if (panelOpen === 'util') { refreshPanel(); paintKa(); extStart(); }
  if (panelOpen === 'clip') paintClip();
  if (!panelOpen) focusRemote();
}
$$('[data-tab]').forEach(b => b.onclick = () => openPanel(b.dataset.tab));
$$('[data-close]').forEach(b => b.onclick = () => openPanel(panelOpen));
$('#scrim').onclick = () => openPanel(panelOpen);
addEventListener('keydown', e => {
  if (e.key === 'Escape' && panelOpen) { e.preventDefault(); e.stopPropagation(); openPanel(panelOpen); }
  if (e.ctrlKey && e.altKey && !e.shiftKey && e.code === 'KeyM') { e.preventDefault(); e.stopPropagation(); document.body.classList.toggle('bar'); }
}, true);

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
  ultra: { t: 'Siêu nét', e: '💎', q: 9, c: 0, cap: 'none', d: 'LAN / mạng rất tốt: nét tối đa, tốn băng thông nhất.' },
  high: { t: 'Nét cao', e: '✨', q: 8, c: 1, cap: 'fhd', d: 'Mạng tốt: hình rất nét, vẫn khá mượt.' },
  balanced: { t: 'Cân bằng', e: '⚖️', q: 6, c: 4, cap: 'fhd', d: 'Khuyên dùng: mượt và đủ nét qua tunnel Cloudflare.' },
  low: { t: 'Tiết kiệm', e: '🍃', q: 3, c: 7, cap: 'hd', d: 'Mạng yếu / 4G: ít dữ liệu hơn, giảm lag rõ rệt.' },
  min: { t: 'Siêu tiết kiệm', e: '🐢', q: 1, c: 9, cap: 'qhd', d: 'Mạng rất chậm: ưu tiên phản hồi nhanh, hình hơi mềm.' }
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
  pg.innerHTML = LADDER.map(k => `<button class="chip app ${k === perf.profile ? 'on' : ''}" data-p="${k}"><span class="e">${PROFILES[k].e}</span>${PROFILES[k].t}</button>`).join('')
    + `<button class="chip app ${perf.profile === 'custom' ? 'on' : ''}" data-p="custom" style="opacity:${perf.profile === 'custom' ? 1 : .45}"><span class="e">🎛️</span>Tùy chỉnh</button>`;
  $('#pfDesc').textContent = perf.profile === 'custom' ? 'Tùy chỉnh: bạn đang tự đặt chất lượng / nén / giới hạn độ phân giải.' : PROFILES[perf.profile].d;
  $('#pfFps').innerHTML = FPSES.map(n => `<button class="${n === perf.fps ? 'on' : ''}" data-f="${n}">${n}${n === 60 ? '<small>mặc định</small>' : ''}</button>`).join('');
  const fn = $('#pfFpsNote');
  fn.className = 'hint ' + (fpsState === 'fail' ? 'bad' : fpsState === 'ok' ? 'ok' : '');
  fn.textContent = fpsState === 'fail' ? 'Máy chủ chưa đổi được FPS. Cài tigervnc-tools rồi chạy: bash vps.sh reinstall' : fpsState === 'ok' ? 'Đã áp dụng trên máy chủ. FPS thấp = ít dữ liệu, đỡ lag khi mạng yếu.' : 'FPS thấp = ít dữ liệu, đỡ lag khi mạng yếu.';
  for (const [r, v, k] of [['#rq', '#rqv', 'q'], ['#rc', '#rcv', 'c']]) { $(r).value = perf[k]; $(v).textContent = perf[k]; $(r).style.setProperty('--p', (perf[k] / 9 * 100) + '%'); }
  $('#pfCap').innerHTML = Object.entries(CAPS).map(([k, v]) => `<button class="${k === perf.cap ? 'on' : ''}" data-c="${k}">${v.t}<small>${v.s}</small></button>`).join('');
  $('#pfCapNote').textContent = scale === 'auto' ? 'Desktop tự co theo cửa sổ nhưng không vượt mức này – giảm mức này là cách bớt lag hiệu quả nhất.' : 'Chỉ có tác dụng ở chế độ “Tự động vừa khít” (tab Độ phân giải).';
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
  rfb.background = '#080B10'; rfb.showDotCursor = false; rfb.viewOnly = viewOnly; rfb.focusOnClick = true;
  applyScale(); applyQual();
  slowT = setTimeout(() => sub('Lâu hơn bình thường… vẫn đang thử, bạn đợi chút nhé.'), 15000);
  rfb.addEventListener('connect', () => {
    clearTimeout(slowT); fails = 0; everConnected = true; mark(2, 'done'); mark(3, 'done');
    setStatus('Đã kết nối', 'ok'); $('#splash').classList.add('hide'); $('#recon').hidden = true;
    api('/api/keymap', {}).catch(() => {}); syncRes().then(() => autoFit(true)); applyFps(); focusRemote();
    if (!store.get('hinted2', false)) { store.set('hinted2', true); toast('Gõ tiếng Việt: Telex đã bật sẵn · đổi ở tab “Bàn phím”', 5000); }
  });
  rfb.addEventListener('disconnect', () => {
    clearTimeout(slowT); rfb = null; fails++; releaseAll();
    setStatus('Mất kết nối – đang thử lại…', 'bad');
    if (everConnected) $('#recon').hidden = false; else { mark(2, 'err'); sub('Mất kết nối – đang thử lại…'); $('#splash').classList.remove('hide'); }
    scheduleConnect(Math.min(800 * 2 ** Math.min(fails, 3), 6000));
  });
  rfb.addEventListener('credentialsrequired', () => rfb.sendCredentials({ password: '' }));
}
$('#bRe').onclick = () => { if (rfb) rfb.disconnect(); else { fails = 0; scheduleConnect(0); } };
$('#errRe').onclick = async () => { if (await loadCore()) { fails = 0; scheduleConnect(0); } };

/* ---------------------------------------------------------------- toàn màn hình */
let barT = null;
async function toggleFs() {
  if (!document.fullscreenElement) {
    try { await document.documentElement.requestFullscreen({ navigationUI: 'hide' }); } catch (e) {}
    try { await navigator.keyboard?.lock?.(['Escape', 'Tab', 'MetaLeft', 'MetaRight', 'AltLeft', 'AltRight', 'KeyW', 'KeyT', 'KeyN']); } catch (e) {}
    document.body.classList.add('fs');
  } else { try { navigator.keyboard?.unlock?.(); } catch (e) {} try { await document.exitFullscreen(); } catch (e) {} }
  openPanel(null); focusRemote();
}
document.addEventListener('fullscreenchange', () => {
  const on = !!document.fullscreenElement;
  document.body.classList.toggle('fs', on); if (!on) document.body.classList.remove('bar');
  $('#bFs').lastElementChild.textContent = on ? 'Thoát' : 'Full Screen';
});
$('#bFs').onclick = toggleFs;
addEventListener('mousemove', e => {
  if (!document.body.classList.contains('fs')) return;
  if (e.clientY <= 8) { if (!barT) barT = setTimeout(() => { document.body.classList.add('bar'); barT = null; setTimeout(nudgeAway, 220); }, 180); }
  else if (e.clientY > 64 && !panelOpen) { clearTimeout(barT); barT = null; document.body.classList.remove('bar'); }
});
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
$('#fsbtn').onclick = () => document.body.classList.add('bar');
$('#fsbtn').ontouchstart = () => document.body.classList.add('bar');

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
  $('#imeState').textContent = ime === 'telex' ? '· TELEX' : ime === 'vni' ? '· VNI' : ime === 'os' ? '· IME máy' : '· Gõ thẳng';
}
$('#imeOpts').onclick = e => {
  const b = e.target.closest('[data-ime]'); if (!b) return; ime = b.dataset.ime; store.set('ime', ime); eng.reset(); paintIme();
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
stage.addEventListener('pointerdown', () => { eng.reset(); if (coarse || ime === 'os') { if (ime === 'os') setTimeout(() => sink.focus({ preventScroll: true }), 0); } }, true);
stage.addEventListener('pointerup', () => { if (held.size) setTimeout(releaseLatched, 120); }, true);
setInterval(() => { if (rfb && (ime === 'telex' || ime === 'vni')) api('/api/keymap', {}).catch(() => {}); }, 45000);

/* --- ô nhập ẩn: bàn phím điện thoại + IME hệ điều hành (Gboard, macOS, IBus…) --- */
let prev = '', composing = false;
function sinkClear() { sink.value = ''; prev = ''; }
sink.addEventListener('compositionstart', () => { composing = true; });
sink.addEventListener('compositionend', () => { composing = false; flush(); if (sink.value.length > 48) sinkClear(); });
function flush() {
  if (!rfb || viewOnly) return;
  const cur = sink.value; let i = 0; const m = Math.min(prev.length, cur.length);
  while (i < m && prev[i] === cur[i]) i++;
  const del = [...prev.slice(i)].length;
  for (let n = 0; n < del; n++) tap(0xFF08, 'Backspace');
  typeText(cur.slice(i)); prev = cur;
}
sink.addEventListener('input', () => { flush(); if (!composing && sink.value.length > 48) sinkClear(); });
sink.addEventListener('keydown', e => {
  if (!rfb || viewOnly) return;
  if (e.isComposing || e.keyCode === 229) { if (e.key === 'Backspace' && !sink.value) tap(0xFF08, 'Backspace'); return; }
  const mod = e.ctrlKey || e.altKey || e.metaKey;
  const sp = SPECIAL[e.key];
  if (mod || (sp && e.key !== 'Backspace') || (e.key === 'Backspace' && !sink.value)) {
    const sym = sp || (e.key.length === 1 ? keysymOf(e.key.toLowerCase()) : 0); if (!sym) return;
    e.preventDefault(); sinkClear();
    const ms = []; if (e.ctrlKey) ms.push(KS.Ctrl); if (e.altKey) ms.push(KS.Alt); if (e.metaKey) ms.push(KS.Super); if (e.shiftKey && (sp || mod)) ms.push(KS.Shift);
    ms.forEach(([s, c]) => rkey(s, c, true)); tap(sym, e.code); ms.reverse().forEach(([s, c]) => rkey(s, c, false));
  }
});
sink.addEventListener('blur', () => { composing = false; sinkClear(); });
$('#bSoft').onclick = () => { sinkWanted = true; sinkClear(); sink.focus({ preventScroll: true }); openPanel(null); toast('Đã bật bàn phím điện thoại'); };

/* ---------------------------------------------------------------- ĐỘ TRỄ */
async function ping() {
  if (document.hidden) return; const t = performance.now(), el = $('#lat');
  try { await fetch('/api/ping', { cache: 'no-store', headers: { 'X-VPS-Src': 'ui' } }); const ms = Math.round(performance.now() - t); el.textContent = ms + ' ms'; el.className = 'lat hide-m ' + (ms < 120 ? 'ok' : ms < 300 ? 'warn' : 'bad');
    const pp = $('#pfPing'); if (pp) { pp.textContent = ms + ' ms'; $('#tPing').className = 'tile ' + (ms < 120 ? 'ok' : ms < 300 ? 'warn' : 'bad'); }
    adaptTick(ms); }
  catch (e) { el.textContent = 'mất mạng'; el.className = 'lat hide-m bad'; }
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
$('#clipType').onclick = async () => { const t = $('#clipText').value; if (!t) return; openPanel(null); api('/api/keymap', {}).catch(() => {}); await sleep(250); await typeText(t); toast('Đã gõ ' + t.length + ' ký tự'); };
addEventListener('pointerdown', async () => { try { await navigator.clipboard.read(); } catch (e) {} checkPerm(); }, { capture: true, once: true });
addEventListener('focus', () => { pushLocal(); if (Clip.pending) { const j = Clip.pending; Clip.pending = null; applyRemote(j).catch(() => { Clip.pending = j; }); } });
setInterval(() => pushLocal(), 600);

/* ---------------------------------------------------------------- TIỆN ÍCH */
$('#apps').innerHTML = APPS.map(([id, e, t]) => `<button class="chip app" data-a="${id}"><span class="e">${e}</span>${t}</button>`).join('');
$('#apps').onclick = async e => { const b = e.target.closest('[data-a]'); if (!b) return; await api('/api/launch', { app: b.dataset.a }).catch(() => {}); toast('Đang mở ' + b.textContent.trim()); openPanel(null); };
$('#bChrome').onclick = () => { api('/api/launch', { app: 'chrome' }).catch(() => {}); toast('Đang mở Google Chrome'); focusRemote(); };
const sw = (id, on) => $(id).classList.toggle('on', on);
async function refreshPanel() { try { const j = await api('/api/panel'); panelHid = !!j.hidden; } catch (e) {} sw('#swPanel', panelHid); sw('#swView', viewOnly); sw('#swKa', keepOn); }
$('#swView').onclick = () => { viewOnly = !viewOnly; if (rfb) rfb.viewOnly = viewOnly; sw('#swView', viewOnly); toast(viewOnly ? 'Chế độ chỉ xem' : 'Đã bật điều khiển'); };
$('#swPanel').onclick = async () => { panelHid = !panelHid; sw('#swPanel', panelHid); try { const j = await api('/api/panel', { hidden: panelHid }); panelHid = !!j.hidden; sw('#swPanel', panelHid); } catch (e) {} };
$('#bShot').onclick = () => { if (!rfb) return; try { const a = document.createElement('a'); a.href = rfb.toDataURL('image/png'); a.download = `xfce-${resW}x${resH}.png`; a.click(); toast('Đã lưu ảnh chụp màn hình'); } catch (e) { toast('Không chụp được'); } };
$('#bHealth').onclick = async () => { try { await navigator.clipboard.writeText(location.origin + '/api/health'); toast('Đã sao chép link health'); } catch (e) { toast(location.origin + '/api/health', 4000); } };
$('#bRestart').onclick = async () => {
  if (!confirm('Khởi động lại phiên XFCE? Các cửa sổ đang mở sẽ bị đóng.')) return;
  openPanel(null); toast('Đang khởi động lại XFCE…', 4000); await api('/api/session/restart', {}).catch(() => {});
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
  const row = (cls, label, ms, cp, star) => `<div class="xrow ${cls}"><i class="d"></i><code title="${escH(label)}">${escH(label)}${star ? ' ★' : ''}</code><span class="ms">${escH(ms)}</span>${cp ? `<button class="xcp" data-cp="${escH(cp)}">Sao chép</button>` : ''}</div>`;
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
    : '★ Dùng /api/keepalive, gọi GET mỗi 5 phút. Link tunnel đổi mỗi lần tunnel chạy lại – nhớ cập nhật ở dịch vụ ping.';
}
$('#extRows').onclick = async ev => {
  const b = ev.target.closest('[data-cp]'); if (!b) return; const u = b.dataset.cp;
  try { await navigator.clipboard.writeText(u); toast('Đã sao chép: ' + u, 3500); } catch (e) { toast(u, 5000); }
};

/* ---------------------------------------------------------------- khởi động */
paintRes(); paintPerf(); paintIme(); paintClip(); checkPerm(); ping(); pollRemote(); sw('#swKa', keepOn); if (keepOn) kaStart();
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
exec google-chrome-stable --no-sandbox --disable-gpu --disable-dev-shm-usage \\
  --no-first-run --no-default-browser-check --password-store=basic "\$@"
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
web_ready()  { curl -fs -m 2 -o /dev/null "http://127.0.0.1:$WEB_PORT/"; }
tunnel_url() { grep -aoE 'https://[a-z0-9-]+\.trycloudflare\.com' "$LOG/cloudflared.log" 2>/dev/null | head -1; }
tunnel_ready() { [ -n "$(tunnel_url)" ]; }
link_ok() {
  local u; u="$(tunnel_url)"; [ -n "$u" ] || return 1
  [ "$(curl -s -o /dev/null -m 4 -w '%{http_code}' "$u/" 2>/dev/null)" = "200" ]
}

start_xvnc() {
  if is_up "[X]vnc.* :$DNUM "; then ok "Màn hình ảo TigerVNC ${c_dim}(đã chạy sẵn)${c_0}"; return 0; fi
  rm -f "/tmp/.X${DNUM}-lock" "/tmp/.X11-unix/X${DNUM}"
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
  detach xfce startxfce4
  if wait_for "Đang nạp desktop XFCE" 40 "Thường 5–15 giây." xfce_ready; then
    ok "Desktop XFCE  ${c_dim}($(fmt_time "$WAITED"))${c_0}"
  else
    warn "XFCE chưa lên – xem $LOG/xfce.log"
  fi
}

start_web() {
  local sum; sum="$(cksum < "$ROOT/server.py" | cut -d' ' -f1)"
  if is_up "$ROOT/server.py"; then
    if [ "$(cat "$RUN/server.sum" 2>/dev/null)" = "$sum" ]; then
      ok "Web server + clipboard ${c_dim}(đã chạy sẵn)${c_0}"; return 0
    fi
    note "Phát hiện server.py mới → khởi động lại web server."
    pkill -f -- "$ROOT/server.py" 2>/dev/null || true; sleep 1
  fi
  echo "$sum" > "$RUN/server.sum"
  detach web "$PYBIN" "$ROOT/server.py"
  if wait_for "Đang bật web server" 20 "" web_ready; then
    ok "Web server + clipboard + bàn phím Việt  ${c_dim}:$WEB_PORT · gzip · cache${c_0}"
  else
    warn "Web server chưa lên – xem $LOG/web.log"; return 1
  fi
}

start_tunnel() {
  if is_up "[c]loudflared.*--url" && tunnel_ready; then ok "Cloudflare tunnel ${c_dim}(đã chạy sẵn)${c_0}"; return 0; fi
  pkill -f "[c]loudflared.*--url" 2>/dev/null || true
  sleep 1
  : > "$LOG/cloudflared.log"
  detach cloudflared "$ROOT/bin/cloudflared" tunnel --no-autoupdate --url "http://127.0.0.1:$WEB_PORT"
  if ! wait_for "Đang xin link công khai từ Cloudflare" 90 \
       "Chưa có link lúc này là BÌNH THƯỜNG – thường mất 5–20 giây, cứ đợi." tunnel_ready; then
    warn "Quá 90 giây chưa có link – xem $LOG/cloudflared.log hoặc chạy: bash vps.sh restart"
    return 1
  fi
  ok "Đã nhận link từ Cloudflare ${c_dim}($(fmt_time "$WAITED"))${c_0}"
  if wait_for "Đang chờ link mở được (DNS lan truyền)" 60 \
       "Thêm 5–30 giây để trình duyệt vào được link." link_ok; then
    ok "Link đã mở được ${c_dim}($(fmt_time "$WAITED"))${c_0}"
  else
    warn "Link chưa phản hồi 200 – vẫn thử mở sau ít giây nữa, thường là được."
  fi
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
  echo "  ${c_dim}• Link để dịch vụ ngoài ping giữ hoạt động: ${c_0}${c_b}$u/api/keepalive${c_0}"
  echo "  ${c_dim}• Thanh trên cùng: Độ phân giải · Clipboard · Bàn phím · Tiện ích · Full Screen${c_0}"
  echo "  ${c_dim}• Gõ tiếng Việt: Telex bật sẵn, đổi VNI/OS ở tab Bàn phím${c_0}"
  echo "  ${c_dim}• Xem lại link: bash vps.sh url   ·   Tắt: bash vps.sh stop${c_0}"
  echo "${c_g}${RULE}${c_0}"
}

ensure_services() {
  pkill -f "bin/fcitx5" 2>/dev/null || true     # dọn bộ gõ cũ nếu còn sót
  pkill -f "[p]lank" 2>/dev/null || true        # dọn dock Plank của bản Yaru nếu còn sót
  start_xvnc || return 1
  start_dbus || return 1
  start_xfce
  start_web
}

ensure_all() { ensure_services || return 1; start_tunnel; }

stop_all() {
  local p
  for p in "[c]loudflared.*--url" "$ROOT/server.py" "[p]lank" "[x]fce4-session" "[x]fconfd" "bin/fcitx5" "[d]bus-daemon.*$RUN/bus" "[X]vnc.* :$DNUM "; do
    pkill -f -- "$p" 2>/dev/null || true
  done
  sleep 1
  rm -f "/tmp/.X${DNUM}-lock" "/tmp/.X11-unix/X${DNUM}" "$RUN/bus" "$RUN/server.sum"
}

status() {
  local n
  echo
  echo "  ${c_bold}Trạng thái dịch vụ${c_0}"
  for n in "Màn hình ảo (Xvnc)|[X]vnc.* :$DNUM " "D-Bus|[d]bus-daemon.*$RUN/bus" "Desktop XFCE|[x]fce4-session" "Web + clipboard|$ROOT/server.py" "Cloudflare tunnel|[c]loudflared.*--url"; do
    if is_up "${n#*|}"; then echo "  ${c_g}●${c_0} ${n%%|*}  ${c_dim}đang chạy${c_0}"; else echo "  ${c_r}○${c_0} ${n%%|*}  ${c_dim}đã tắt${c_0}"; fi
  done
  show_url || true
}

monitor() {
  local last cur n=0 t0=$SECONDS
  last="$(tunnel_url)"
  trap 'spin_end; echo; ok "Đã thoát màn hình theo dõi. Desktop vẫn chạy nền."; note "Dừng hẳn: bash vps.sh stop"; exit 0' INT TERM
  echo
  info "Đang giữ desktop chạy và tự khởi động lại dịch vụ nếu bị tắt."
  note "Ctrl+C chỉ thoát màn hình này, desktop vẫn chạy nền."
  [ "$IS_TTY" = 1 ] && printf '\e[?25l'
  while true; do
    if [ "$IS_TTY" = 1 ]; then
      printf '\r\e[2K  %s●%s Đang chạy  %s· %s ·  giám sát mỗi 15 giây%s' "$c_g" "$c_0" "$c_dim" "$(fmt_time $((SECONDS - t0)))" "$c_0"
    fi
    sleep 1; n=$((n + 1))
    if (( n % 15 == 0 )); then
      ensure_all >/dev/null 2>&1
      cur="$(tunnel_url)"
      if [ -n "$cur" ] && [ "$cur" != "$last" ]; then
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
  reinstall)
    rm -f "$ENV_STAMP" ;;
  url|status)
    env_ready || die "Chưa cài. Chạy: bash vps.sh"
    load_env; status; exit 0 ;;
  restart)
    env_ready && { load_env; stop_all; } ;;
  start|"") ;;
  *) die "Lệnh không hợp lệ: $cmd (start|stop|restart|status|url|logs|update-chrome|fix-novnc|reinstall)" ;;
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
start_tunnel
show_url
monitor
