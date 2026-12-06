"""Shows this computer's screen on the iPad, inside EngiNote, through the USB cable (no Wi-Fi), so the iPad's screen
recording picks it up.

Leave this window open with the iPad plugged in. In EngiNote tap the monitor button: the picture starts at once,
and stops when you close that view. Needs iTunes (Apple's driver) on this computer, as AltStore does.
"""
import ctypes, io, plistlib, socket, struct, sys, time

import mss
from PIL import Image, ImageDraw

PORT = 8766       # the port EngiNote (MirrorPane.swift) listens on, on the iPad, for this cable only
FPS = 30          # frames a second, at most (the computer may manage fewer)
WIDTH = 1920      # wider screens are shrunk to this
QUALITY = 80      # JPEG quality: the cable has room for crisp text
MONITOR = 1       # 1 = the main screen; 2, 3... = the others
MUXD = ("127.0.0.1", 27015)  # Apple Mobile Device Service, which talks to the iPad over the cable


def mux(sock, message):
    """One request to the USB service, and its answer."""
    body = plistlib.dumps(message)
    sock.sendall(struct.pack("<IIII", 16 + len(body), 1, 8, 1) + body)
    head = sock.recv(4)
    size = struct.unpack("<I", head)[0]
    rest = b""
    while len(rest) < size - 4:
        chunk = sock.recv(size - 4 - len(rest))
        if not chunk:
            raise OSError("USB service closed")
        rest += chunk
    return plistlib.loads(rest[12:])


def connect_to_ipad():
    """A socket straight to EngiNote's port on the iPad, or None (not plugged in, or the view is not open)."""
    try:
        sock = socket.create_connection(MUXD, timeout=3)
        devices = mux(sock, {"MessageType": "ListDevices", "ClientVersionString": "enginote", "ProgName": "enginote"})["DeviceList"]
        sock.close()
        usb = [d for d in devices if d["Properties"].get("ConnectionType") == "USB"]
        if not usb:
            return None
        sock = socket.create_connection(MUXD, timeout=3)
        answer = mux(sock, {"MessageType": "Connect", "ClientVersionString": "enginote", "ProgName": "enginote",
                            "DeviceID": usb[0]["DeviceID"], "PortNumber": socket.htons(PORT)})
        if answer.get("Number") != 0:  # 3: nothing is listening yet
            sock.close()
            return None
        sock.settimeout(None)
        return sock
    except OSError:
        return None


def cursor_at(mon):
    """Where the mouse is on the captured screen, or None. (Screen grabs leave the pointer out.)"""
    class P(ctypes.Structure):
        _fields_ = [("x", ctypes.c_long), ("y", ctypes.c_long)]
    p = P()
    ctypes.windll.user32.GetCursorPos(ctypes.byref(p))
    x, y = p.x - mon["left"], p.y - mon["top"]
    return (x, y) if 0 <= x < mon["width"] and 0 <= y < mon["height"] else None


def jpeg(sct, mon):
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
    return out.getvalue()


def stream(sock, sct, mon):
    """Send the screen, each picture after a 4-byte length, until the iPad closes the view."""
    while True:
        t0 = time.time()
        data = jpeg(sct, mon)
        sock.sendall(struct.pack(">I", len(data)) + data)
        time.sleep(max(0, 1 / FPS - (time.time() - t0)))


if __name__ == "__main__":
    if sys.platform == "win32":
        ctypes.windll.user32.SetProcessDPIAware()  # real pixels, and the mouse where it really is
    print("\nPlug the iPad in with the cable, open EngiNote and tap the monitor button.")
    print("Close this window to stop sharing.\n")
    waiting = True
    with getattr(mss, "MSS", mss.mss)() as sct:
        mon = sct.monitors[MONITOR]
        while True:
            sock = connect_to_ipad()
            if not sock:
                time.sleep(1)  # the capture only runs while the iPad is watching
                continue
            print(time.strftime("%H:%M:%S"), "iPad is watching")
            try:
                stream(sock, sct, mon)
            except OSError:
                pass
            sock.close()
            print(time.strftime("%H:%M:%S"), "iPad stopped watching")
