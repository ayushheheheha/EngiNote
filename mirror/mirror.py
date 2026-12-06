"""Shows this computer's screen on the iPad, inside EngiNote, through the USB cable (no Wi-Fi), so the iPad's screen
recording picks it up.

It starts by itself when you sign in to Windows (a shortcut in the Startup folder, run without a window), so there is
nothing to open: plug the iPad in and tap the monitor button in EngiNote, and the picture starts at once and stops
when you close that view. Needs iTunes (Apple's driver) on this computer, as AltStore does.
Run without a window, what it says goes to mirror.log beside this file.
"""
import ctypes, os, plistlib, queue, socket, struct, sys, threading, time

import cv2
import dxcam
import numpy as np

PORT = 8766       # the port EngiNote (MirrorPane.swift) listens on, on the iPad, for this cable only
FPS = 60          # frames a second, at most: the iPad shows 60
WIDTH = 1920      # wider screens are shrunk to this
QUALITY = 80      # JPEG quality: the cable has room for crisp text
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
    """(socket, "") once connected to EngiNote on the iPad; else (None, why): "driver" (Apple's USB service is not
    there), "cable" (no iPad on the cable) or "app" (the iPad is there but its PC screen view is not open)."""
    try:
        sock = socket.create_connection(MUXD, timeout=3)
        devices = mux(sock, {"MessageType": "ListDevices", "ClientVersionString": "enginote", "ProgName": "enginote"})["DeviceList"]
        sock.close()
    except OSError:
        return None, "driver"
    usb = [d for d in devices if d["Properties"].get("ConnectionType") == "USB"]
    if not usb:
        return None, "cable"
    try:
        sock = socket.create_connection(MUXD, timeout=3)
        answer = mux(sock, {"MessageType": "Connect", "ClientVersionString": "enginote", "ProgName": "enginote",
                            "DeviceID": usb[0]["DeviceID"], "PortNumber": socket.htons(PORT)})
    except OSError:
        return None, "cable"
    if answer.get("Number") != 0:  # 3: nothing is listening yet
        sock.close()
        return None, "app"
    sock.settimeout(None)
    return sock, ""


WAITING = {
    "driver": "Apple's USB driver is missing or not running. Install iTunes (it comes with AltStore's setup), then run this again.",
    "cable": "Waiting for the iPad: plug it in with the cable and unlock it.",
    "app": "iPad found. Now open EngiNote on it, open a note and tap the monitor button.",
}


class Point(ctypes.Structure):
    _fields_ = [("x", ctypes.c_long), ("y", ctypes.c_long)]


def cursor():
    """Where the mouse is. (Screen grabs leave the pointer out, so it is drawn in.)"""
    p = Point()
    ctypes.windll.user32.GetCursorPos(ctypes.byref(p))
    return p.x, p.y


ARROW = np.array([(0, 0), (0, 17), (4, 13), (7, 20), (10, 19), (7, 12), (12, 12)], dtype=np.float32)


def jpeg(bgra, at):
    img = cv2.cvtColor(bgra, cv2.COLOR_BGRA2BGR)
    h, w = img.shape[:2]
    if 0 <= at[0] < w and 0 <= at[1] < h:
        arrow = (ARROW * (w / 1920 * 1.4 + 0.6) + at).astype(np.int32)  # bigger on bigger screens, so it still reads after shrinking
        cv2.fillPoly(img, [arrow], (255, 255, 255))
        cv2.polylines(img, [arrow], True, (0, 0, 0), 1, cv2.LINE_AA)
    if w > WIDTH:
        img = cv2.resize(img, (WIDTH, round(h * WIDTH / w)), interpolation=cv2.INTER_AREA)
    return cv2.imencode(".jpg", img, [cv2.IMWRITE_JPEG_QUALITY, QUALITY])[1].tobytes()


def stream(sock, cam):
    """Send the screen, each picture after a 4-byte length, until the iPad closes the view. Capturing and sending
    are separate, and a picture the cable has not yet taken is replaced by a newer one, so it never falls behind."""
    newest = queue.Queue(maxsize=1)
    broken = threading.Event()

    def send():
        try:
            while not broken.is_set():
                try:
                    data = newest.get(timeout=0.5)
                except queue.Empty:
                    continue
                sock.sendall(struct.pack(">I", len(data)) + data)
        except OSError:
            pass
        broken.set()

    threading.Thread(target=send, daemon=True).start()
    frame, shown, sent_at = None, None, 0
    while not broken.is_set():
        fresh = cam.grab()  # None while nothing on the screen has changed
        if fresh is not None:
            frame = fresh
        at = cursor()
        # Send when the picture or the pointer changed, and now and then anyway, so the iPad is never left with a stale one.
        late = time.time() - sent_at
        if frame is None or late < 1 / FPS or (fresh is None and at == shown and late < 0.5):
            time.sleep(0.002)
            continue
        data = jpeg(frame, at)
        shown, sent_at = at, time.time()
        try:
            newest.get_nowait()  # the last one has not gone yet: it is stale
        except queue.Empty:
            pass
        newest.put(data)
    sock.close()


if __name__ == "__main__":
    if sys.stdout is None:  # started without a window (pythonw): keep what it says in a file
        sys.stdout = sys.stderr = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "mirror.log"), "w", buffering=1)
    if sys.platform == "win32":
        ctypes.windll.user32.SetProcessDPIAware()  # real pixels, and the mouse where it really is
    print("\nPlug the iPad in with the cable, open EngiNote and tap the monitor button.")
    print("Close this window to stop sharing.\n")
    one_copy = socket.socket()  # held while running: a second window would take the iPad's picture from the first, back and forth
    try:
        one_copy.bind(("127.0.0.1", PORT + 1))
    except OSError:
        sys.exit("Already running in another window: close this one.")
    told = ""
    while True:
        sock, why = connect_to_ipad()
        if not sock:
            if why != told:  # said once each time it changes, not every second
                print(time.strftime("%H:%M:%S"), WAITING[why])
                told = why
            time.sleep(1)  # the capture only runs while the iPad is watching
            continue
        told = ""
        print(time.strftime("%H:%M:%S"), "iPad is watching")
        cam = dxcam.create(output_color="BGRA")  # the main screen, read from the graphics card; held only while watched
        try:
            stream(sock, cam)
        finally:
            cam.release()
        print(time.strftime("%H:%M:%S"), "iPad stopped watching")
