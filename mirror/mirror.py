"""Shows this computer's screen on the iPad, inside EngiNote, so the iPad's screen recording picks it up.

Run it (start-mirror.bat), then tap the monitor button in EngiNote: the iPad finds this computer by itself (Bonjour).
The iPad and this computer must be on the same Wi-Fi (or both on a phone hotspot).
Only the address with the secret in it works, and the screen is only captured while the iPad is watching.
"""
import ctypes, io, os, secrets, socket, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import mss
from zeroconf import ServiceInfo, Zeroconf
from PIL import Image, ImageDraw

PORT = 8765
FPS = 20          # frames a second, at most
WIDTH = 1920      # wider screens are shrunk to this
QUALITY = 70      # JPEG quality: lower is lighter on the network, higher is crisper text
MONITOR = 1       # 1 = the main screen; 2, 3... = the others

HERE = os.path.dirname(os.path.abspath(__file__))
TOKEN_FILE = os.path.join(HERE, "token.txt")  # kept, so the address the iPad saved keeps working
if os.path.exists(TOKEN_FILE):
    TOKEN = open(TOKEN_FILE).read().strip()
else:
    TOKEN = secrets.token_urlsafe(6)
    open(TOKEN_FILE, "w").write(TOKEN)

VIEWER = b"""<!doctype html><meta name=viewport content="width=device-width,initial-scale=1">
<style>html,body{margin:0;height:100%;background:#000}img{display:block;width:100%;height:100%;object-fit:contain}</style>
<img id=v alt="">
<script>
const v = document.getElementById('v');
function go() { v.src = 'stream?' + Date.now(); }
v.onerror = () => setTimeout(go, 1000);
addEventListener('load', () => setTimeout(go, 50)); // after the page has loaded, so the app does not wait on the stream
</script>"""

cond = threading.Condition()
frame, seq, viewers = b"", 0, 0


def cursor_at(mon):
    """Where the mouse is on the captured screen, or None. (Screen grabs leave the pointer out.)"""
    class P(ctypes.Structure):
        _fields_ = [("x", ctypes.c_long), ("y", ctypes.c_long)]
    p = P()
    ctypes.windll.user32.GetCursorPos(ctypes.byref(p))
    x, y = p.x - mon["left"], p.y - mon["top"]
    return (x, y) if 0 <= x < mon["width"] and 0 <= y < mon["height"] else None


def capture():
    global frame, seq
    with getattr(mss, "MSS", mss.mss)() as sct:  # made here: mss keeps its screen handles per thread
        mon = sct.monitors[MONITOR]
        while True:
            with cond:
                cond.wait_for(lambda: viewers > 0)
            t0 = time.time()
            shot = sct.grab(mon)
            img = Image.frombytes("RGB", shot.size, shot.bgra, "raw", "BGRX")
            at = cursor_at(mon)
            if at:
                x, y = at
                k = img.width / 1920 * 1.4 + 0.6  # bigger on bigger screens, so it still reads after shrinking
                arrow = [(0, 0), (0, 17), (4, 13), (7, 20), (10, 19), (7, 12), (12, 12)]
                ImageDraw.Draw(img).polygon([(x + a * k, y + b * k) for a, b in arrow], fill="white", outline="black")
            if img.width > WIDTH:
                img = img.resize((WIDTH, round(img.height * WIDTH / img.width)), Image.BILINEAR)
            out = io.BytesIO()
            img.save(out, "JPEG", quality=QUALITY)
            with cond:
                frame, seq = out.getvalue(), seq + 1
                cond.notify_all()
            time.sleep(max(0, 1 / FPS - (time.time() - t0)))


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        global viewers
        path = self.path.split("?")[0]
        if path == f"/{TOKEN}":  # no trailing slash: the page's 'stream' then means /stream
            self.send_response(301)
            self.send_header("Location", f"/{TOKEN}/")
            self.end_headers()
        elif path == f"/{TOKEN}/":
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(VIEWER)))
            self.end_headers()
            self.wfile.write(VIEWER)
        elif path == f"/{TOKEN}/stream":
            self.send_response(200)
            self.send_header("Content-Type", "multipart/x-mixed-replace; boundary=f")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            with cond:
                viewers += 1
                cond.notify_all()
            print(f"{time.strftime('%H:%M:%S')}  {self.client_address[0]} is watching your screen")
            last = 0
            try:
                while True:
                    with cond:
                        if not cond.wait_for(lambda: seq != last, timeout=10):
                            continue
                        jpg, last = frame, seq
                    self.wfile.write(b"--f\r\nContent-Type: image/jpeg\r\nContent-Length: %d\r\n\r\n" % len(jpg) + jpg + b"\r\n")
            except OSError:  # the iPad went away
                pass
            finally:
                with cond:
                    viewers -= 1
        else:
            self.send_error(404)

    def log_message(self, *args):
        pass


def announce():
    """Tell the network this screen is available, so the iPad can find it without typing. The secret rides along."""
    info = ServiceInfo(
        "_enginote-mirror._tcp.local.", "EngiNote PC._enginote-mirror._tcp.local.",
        addresses=[socket.inet_aton(ip) for ip in addresses()], port=PORT, properties={"t": TOKEN},
    )
    zc = Zeroconf()
    zc.register_service(info)
    return zc


def addresses():
    found = set()
    for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
        found.add(info[4][0])
    return sorted(ip for ip in found if not ip.startswith("127."))


if __name__ == "__main__":
    if sys.platform == "win32":
        ctypes.windll.user32.SetProcessDPIAware()  # real pixels, and the mouse where it really is
    threading.Thread(target=capture, daemon=True).start()
    announce()
    print("\nYour screen is ready. On the iPad, open EngiNote and tap the monitor button: it finds this computer by itself.")
    print("(Windows may ask to let Python through the firewall: allow it on private networks.)")
    print("Anyone on the same Wi-Fi can find it while this window is open. Close the window to stop sharing.")
    print("If the iPad cannot find it, type one of these in the iPad's address bar:")
    for ip in addresses():
        print(f"    http://{ip}:{PORT}/{TOKEN}")
    print()
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
