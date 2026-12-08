#!/usr/bin/env python3
"""Native GTK/RFB window for one authenticated Assist browser attachment."""
from __future__ import annotations

import hashlib
import json
import os
import re
import socket
import ssl
import sys
import threading
from urllib.parse import urlsplit

import requests


class Connection:
    """Keep credentials in memory and send them only to the configured origin."""

    def __init__(self, config):
        parsed = urlsplit(config["api"])
        if (parsed.scheme != "https" or not parsed.hostname or parsed.username
                or parsed.password or parsed.query or parsed.fragment):
            raise ValueError("Invalid Assist API origin")
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}", config["thread"]):
            raise ValueError("Invalid Assist thread")
        self.base = config["api"].rstrip("/") + "/threads/" + config["thread"] + "/browser/native"
        self.headers = {"Authorization": "Bearer " + config["token"]}
        self.ca = config.get("ca") or True
        self.expected = config["generation"]
        self.viewer = None
        self.session = requests.Session()
        self.session.trust_env = False
        self.stopped = threading.Event()
        self.remote = None
        self.pipe = None

    def request(self, action, **body):
        response = self.session.post(self.base + "/" + action,
            json={"generation": self.expected, "viewer": self.viewer, **body},
            headers=self.headers, verify=self.ca, timeout=(5, 10), allow_redirects=False)
        if response.status_code != 200:
            raise RuntimeError("Browser control request failed (HTTP %s)" % response.status_code)
        return response.json()

    def open(self, notify, attach):
        if self.stopped.is_set():
            return
        try:
            result = self.request("takeover")
            self.viewer = result["viewer"]
            while result["state"] == "pending" and not self.stopped.wait(0.2):
                result = self.request("status")
            if self.stopped.is_set():
                return
            if result["state"] != "human":
                raise RuntimeError("This browser is no longer available")
            from websockets.sync.client import connect
            context = ssl.create_default_context(cafile=self.ca if isinstance(self.ca, str) else None)
            address = self.base.replace("https://", "wss://", 1) + "/stream"
            headers = {**self.headers, "X-Browser-Attachment": result["attachment"]}
            with connect(address, additional_headers=headers, ssl=context, proxy=None,
                         compression=None, max_size=65536, open_timeout=10) as remote:
                self.remote = remote
                display, self.pipe = socket.socketpair()
                attach(display.detach())

                def send():
                    try:
                        while data := self.pipe.recv(65536):
                            remote.send(data)
                    except Exception:
                        pass
                    finally:
                        remote.close()

                sender = threading.Thread(target=send, daemon=True)
                sender.start()
                try:
                    for data in remote:
                        if not isinstance(data, bytes):
                            raise RuntimeError("Invalid browser stream")
                        self.pipe.sendall(data)
                finally:
                    self.pipe.close()
                    sender.join(timeout=2)
            if not self.stopped.is_set():
                notify("Connection lost; browser control may still be held.")
        except Exception as error:
            if not self.stopped.is_set():
                # HTTP and stream payloads, credentials and private diagnostics stay private.
                notify(str(error) if isinstance(error, RuntimeError) else
                       "Browser connection failed; control may still be held.")

    def disconnect(self):
        self.stopped.set()
        if self.pipe is not None:
            try:
                self.pipe.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            self.pipe.close()
        if self.remote is not None:
            self.remote.close()

    def handback(self):
        result = self.request("return")
        if result["state"] != "returned":
            raise RuntimeError("Browser control has not been returned.")
        self.disconnect()


def main():
    raw = sys.stdin.buffer.readline(8193)
    if len(raw) > 8192 or not raw.endswith(b"\n"):
        raise ValueError("Invalid browser startup request")
    config = json.loads(raw)
    import gi
    gi.require_version("Gtk", "3.0")
    gi.require_version("Gdk", "3.0")
    gi.require_version("GtkVnc", "2.0")
    gi.require_version("GVnc", "1.0")
    from gi.repository import Gdk, GLib, Gtk, GtkVnc, GVnc

    # GtkVnc 1.4 lossless defaults, using keysyms instead of fixed XT keycodes.
    # Wayland virtual keyboards replace their keymaps and can emit modifiers
    # as state changes without corresponding modifier-key press events.
    encodings = [getattr(GVnc.ConnectionEncoding, name) for name in (
        "TIGHT", "XVP", "LED_STATE", "EXTENDED_DESKTOP_RESIZE", "DESKTOP_RESIZE",
        "DESKTOP_NAME", "LAST_RECT", "WMVI", "AUDIO", "ALPHA_CURSOR", "RICH_CURSOR",
        "XCURSOR", "POINTER_CHANGE", "ZRLE", "HEXTILE", "RRE", "COPY_RECT", "RAW")]
    modifiers = (
        (Gdk.ModifierType.CONTROL_MASK, Gdk.KEY_Control_L, (Gdk.KEY_Control_L, Gdk.KEY_Control_R)),
        (Gdk.ModifierType.SHIFT_MASK, Gdk.KEY_Shift_L, (Gdk.KEY_Shift_L, Gdk.KEY_Shift_R)),
        (Gdk.ModifierType.MOD1_MASK, Gdk.KEY_Alt_L, (Gdk.KEY_Alt_L, Gdk.KEY_Alt_R)),
        (Gdk.ModifierType.SUPER_MASK, Gdk.KEY_Super_L, (Gdk.KEY_Super_L, Gdk.KEY_Super_R)),
        (Gdk.ModifierType.MOD5_MASK, Gdk.KEY_ISO_Level3_Shift, (Gdk.KEY_ISO_Level3_Shift,)),
    )

    class Viewer(Gtk.Application):
        def __init__(self):
            origin = urlsplit(config["api"])
            identity = (origin.scheme, origin.hostname, origin.port or 443,
                        config["thread"], config["generation"])
            suffix = hashlib.sha256(json.dumps(identity).encode()).hexdigest()[:16]
            super().__init__(application_id="org.emacsos.Browser.Thread" + suffix)
            self.connection = Connection(config)
            self.mode = "Pointer"
            self.gesture = None
            self.mouse_buttons = 0
            self.pressed_keys = {}
            self.modifiers = set()
            self.last = (0, 0)
            self.zoom = 100
            self.fitting = True
            self.returning = False
            self.negotiation_started = False

        def do_activate(self):
            if hasattr(self, "window"):
                self.window.present()
                return
            self.window = Gtk.ApplicationWindow(application=self, title="Hermes browser")
            self.window.set_default_size(360, 420)
            self.window.connect("delete-event", self.return_control)
            column = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
            self.window.add(column)
            toolbar = Gtk.Box(spacing=4)
            column.pack_start(toolbar, False, False, 0)
            for title, action in (("Return", self.return_control), ("Pointer", self.toggle_mode),
                                  ("Fit", self.fit), ("+", lambda *_: self.change_zoom(25)),
                                  ("−", lambda *_: self.change_zoom(-25))):
                button = Gtk.Button(label=title)
                button.set_size_request(-1, 44)
                button.connect("clicked", action)
                toolbar.pack_start(button, title == "Return", title == "Return", 0)
            connection_bar = Gtk.Box(spacing=4)
            reconnect = Gtk.Button(label="Reconnect")
            reconnect.set_size_request(-1, 44)
            reconnect.connect("clicked", self.reconnect)
            connection_bar.pack_start(reconnect, False, False, 0)
            self.notice = Gtk.Label(label="Waiting for the current operation…")
            self.notice.set_line_wrap(True)
            connection_bar.pack_start(self.notice, True, True, 0)
            column.pack_start(connection_bar, False, False, 0)
            self.viewport = Gtk.ScrolledWindow()
            self.screen_holder = Gtk.Box()
            self.viewport.add(self.screen_holder)
            column.pack_start(self.viewport, True, True, 0)
            self.start_connection()
            self.window.show_all()

        def start_connection(self, previous=None):
            self.negotiation_started = False
            self.fitting, self.zoom = True, 100
            connection = self.connection
            self.screen = GtkVnc.Display.new()
            self.screen.set_read_only(True)
            self.screen.set_scaling(True)
            self.screen.set_keep_aspect_ratio(True)
            self.screen.set_keyboard_grab(False)
            self.screen.set_pointer_grab(False)
            self.screen.add_events(Gdk.EventMask.TOUCH_MASK)
            self.screen.connect("touch-event", self.touch)
            self.screen.connect("button-press-event", self.mouse)
            self.screen.connect("button-release-event", self.mouse)
            self.screen.connect("motion-notify-event", self.mouse)
            self.screen.connect("scroll-event", self.wheel)
            self.screen.connect("key-press-event", self.key)
            self.screen.connect("key-release-event", self.key)
            self.screen.connect("focus-out-event", self.unfocused)
            self.screen.connect("size-allocate",
                                lambda screen, *_: self.release() if screen is self.screen else None)
            self.screen.connect("vnc-initialized", self.initialized)
            self.screen_holder.pack_start(self.screen, True, True, 0)
            screen = self.screen
            screen.get_connection().connect("vnc-framebuffer-update",
                lambda connection, *_: self.received_screen(screen, connection))
            screen.show()
            def connect():
                if previous is not None:
                    old, worker = previous
                    old.disconnect()
                    worker.join(timeout=20)
                    if worker.is_alive():
                        GLib.idle_add(self.report, connection,
                            "Previous connection cleanup is not confirmed. Reconnect to retry.")
                        return
                connection.open(
                    lambda text: GLib.idle_add(self.report, connection, text),
                    lambda fd: GLib.idle_add(self.attach, connection, screen, fd))
            self.connector = threading.Thread(target=connect, daemon=True)
            self.connector.start()

        def report(self, connection, text):
            if connection is self.connection and not self.returning:
                self.release()
                self.screen.set_read_only(True)
                self.notice.set_text(text)
            return False

        def reconnect(self, *_):
            if self.returning:
                return
            self.release()
            old = self.connection
            previous = (old, self.connector)
            old.stopped.set()
            self.screen.set_read_only(True)
            self.screen.close()
            self.screen.destroy()
            self.connection = Connection(config)
            self.notice.set_text("Reconnecting…")
            # An explicit takeover fences any old stream before new input.
            self.start_connection(previous)

        def attach(self, connection, screen, fd):
            if self.returning or connection is not self.connection:
                os.close(fd)
            else:
                screen.open_fd(fd)
            # open_fd returns True on success, which would repeat an idle callback.
            return False

        def initialized(self, screen):
            if screen is not self.screen or self.returning:
                screen.close()
                return
            self.notice.set_text("Waiting for the browser screen…")

        def received_screen(self, screen, connection):
            if screen is not self.screen or self.returning or self.negotiation_started:
                return
            # Xvnc sends the capability acknowledgment before real pixels.
            # Withdrawing earlier can invalidate its pending acknowledgment.
            if not connection.get_ext_key_event():
                return
            self.negotiation_started = True
            if not connection.set_encodings(encodings):
                self.notice.set_text("Browser input negotiation failed; control may still be held.")
                return
            screen.set_read_only(False)
            self.notice.set_text("You control this browser.")
            screen.grab_focus()

        def release(self):
            if self.gesture is not None or self.mouse_buttons:
                self.screen.send_pointer(*self.last, 0)
                self.gesture = None
                self.mouse_buttons = 0
            for keyval in (*self.pressed_keys.values(), *self.modifiers):
                self.send_key(False, keyval)
            self.pressed_keys.clear()
            self.modifiers.clear()

        def unfocused(self, screen, *_):
            if screen is self.screen:
                self.release()
            return False

        def send_key(self, down, keyval):
            connection = self.screen.get_connection()
            # Resetting can synchronously read an old negotiation reply.
            # Recheck after each reset; key_event serializes its chosen message
            # before yielding, so a classic message cannot become extended.
            while connection.get_ext_key_event():
                if not connection.set_encodings(encodings):
                    return
            connection.key_event(down, keyval, 0)

        def sync_modifiers(self, event):
            wanted = {keyval for mask, keyval, _aliases in modifiers if event.state & mask}
            modifier = None
            if event.type in (Gdk.EventType.KEY_PRESS, Gdk.EventType.KEY_RELEASE):
                modifier = next((keyval for _mask, keyval, aliases in modifiers
                                 if event.keyval in aliases), None)
                if modifier is not None:
                    if event.type == Gdk.EventType.KEY_PRESS:
                        wanted.add(modifier)
                    else:
                        wanted.discard(modifier)
            for keyval in self.modifiers - wanted:
                self.send_key(False, keyval)
            for keyval in wanted - self.modifiers:
                self.send_key(True, keyval)
            self.modifiers = wanted
            return modifier is not None

        def mouse(self, screen, event):
            if screen is not self.screen or self.returning or screen.get_read_only():
                return True
            point = self.point(event.x, event.y)
            if event.type == Gdk.EventType.BUTTON_RELEASE:
                self.mouse_buttons &= ~(1 << (event.button - 1))
                if point is None:
                    point = self.last
            elif event.type == Gdk.EventType.BUTTON_PRESS and point is not None:
                self.mouse_buttons |= 1 << (event.button - 1)
                screen.grab_focus()
            if point is not None:
                self.sync_modifiers(event)
                self.last = point
                screen.send_pointer(*point, self.mouse_buttons)
            return True

        def wheel(self, screen, event):
            if screen is not self.screen or self.returning or screen.get_read_only():
                return True
            mask = {Gdk.ScrollDirection.UP: 8, Gdk.ScrollDirection.DOWN: 16,
                    Gdk.ScrollDirection.LEFT: 32, Gdk.ScrollDirection.RIGHT: 64}.get(event.direction)
            if mask is None:
                return False
            point = self.point(event.x, event.y)
            if point is not None:
                self.sync_modifiers(event)
                self.last = point
                screen.send_pointer(*point, self.mouse_buttons | mask)
                screen.send_pointer(*point, self.mouse_buttons)
            return True

        def key(self, screen, event):
            if screen is not self.screen or self.returning or screen.get_read_only():
                return True
            if self.sync_modifiers(event):
                return True
            if event.type == Gdk.EventType.KEY_PRESS:
                keyval = Gdk.KEY_Tab if event.keyval == Gdk.KEY_ISO_Left_Tab else event.keyval
                self.pressed_keys[event.hardware_keycode] = keyval
            else:
                keyval = self.pressed_keys.pop(event.hardware_keycode, event.keyval)
            self.send_key(event.type == Gdk.EventType.KEY_PRESS, keyval)
            return True

        def toggle_mode(self, button):
            self.release()
            self.mode = "Scroll" if self.mode == "Pointer" else "Pointer"
            button.set_label(self.mode)
            self.screen.grab_focus()

        def fit(self, *_):
            self.release()
            self.fitting = True
            self.screen.set_scaling(True)
            self.screen.grab_focus()

        def change_zoom(self, delta):
            self.release()
            self.fitting = False
            self.zoom = max(25, min(200, self.zoom + delta))
            self.screen.set_scaling(False)
            self.screen.set_zoom_level(self.zoom)
            self.screen.grab_focus()

        def point(self, x, y):
            width, height = self.screen.get_width(), self.screen.get_height()
            if not width or not height:
                return None
            aw, ah = self.screen.get_allocated_width(), self.screen.get_allocated_height()
            scale = min(aw / width, ah / height) if self.fitting else self.zoom / 100
            ox, oy = max(0, (aw - width * scale) / 2), max(0, (ah - height * scale) / 2)
            rx, ry = (x - ox) / scale, (y - oy) / scale
            return (int(rx), int(ry)) if 0 <= rx < width and 0 <= ry < height else None

        def touch(self, _screen, event):
            if _screen is not self.screen or self.returning or self.screen.get_read_only():
                return True
            point = self.point(event.x, event.y)
            if event.type == Gdk.EventType.TOUCH_BEGIN and self.gesture is None and point:
                self.sync_modifiers(event)
                self.gesture = event.sequence
                self.last = point
                self.screen.grab_focus()
                if self.mode == "Pointer":
                    self.screen.send_pointer(*point, 1)
            elif self.gesture == event.sequence:
                if event.type in (Gdk.EventType.TOUCH_END, Gdk.EventType.TOUCH_CANCEL):
                    self.release()
                elif event.type == Gdk.EventType.TOUCH_UPDATE and point:
                    if self.mode == "Pointer":
                        self.screen.send_pointer(*point, 1)
                        self.last = point
                    elif abs(point[1] - self.last[1]) >= 16:
                        self.screen.send_pointer(*point, 8 if point[1] > self.last[1] else 16)
                        self.screen.send_pointer(*point, 0)
                        self.last = point
            return True

        def return_control(self, *_):
            if self.returning:
                return True
            self.release()
            self.returning = True
            self.screen.set_read_only(True)
            self.notice.set_text("Returning control…")

            def finish():
                try:
                    self.connection.handback()
                    print(json.dumps({"returned": True}), flush=True)
                    GLib.idle_add(self.quit)
                except Exception:
                    self.returning = False
                    GLib.idle_add(self.notice.set_text,
                        "Return was not confirmed. Tap Return to retry.")
            threading.Thread(target=finish, daemon=True).start()
            return True

    return Viewer().run([])


if __name__ == "__main__":
    raise SystemExit(main())
