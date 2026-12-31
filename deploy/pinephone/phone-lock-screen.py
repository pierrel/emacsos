#!/usr/bin/python3
"""Restricted Wayland lock surface controlled through its parent's private pipe.

No code, account password, notification or ordinary application UI enters this
process. Exiting without an authenticated release leaves the compositor locked.
"""

import json
import os
import sys


def main():
    import gi
    gi.require_version('Gdk', '3.0')
    gi.require_version('Gtk', '3.0')
    gi.require_version('GtkSessionLock', '0.1')
    from gi.repository import Gdk, GLib, Gtk, GtkSessionLock

    if len(sys.argv) != 1:
        raise ValueError('lock surface takes no arguments')
    if not GtkSessionLock.is_supported():
        raise RuntimeError('compositor session locking is unavailable')

    display = Gdk.Display.get_default()
    lock = GtkSessionLock.prepare_lock()
    windows = {}
    state = 'blank'
    generation = 0
    armed = None
    pending = False
    locked = False
    packet = bytearray()

    style = Gtk.CssProvider()
    style.load_from_data(b'''
        window, box { background: #000; color: #fff; }
        label { font-size: 24px; margin: 16px; }
        button { font-size: 24px; min-height: 68px; margin: 12px 24px;
                 background: #243442; color: #fff; }
        button:disabled { color: #aaa; }
    ''')
    Gtk.StyleContext.add_provider_for_screen(
        Gdk.Screen.get_default(), style, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)

    def emit(event, **fields):
        print(json.dumps({'event': event, **fields}, separators=(',', ':')), flush=True)

    def clicked(_button, action):
        nonlocal armed, pending
        if pending or state == 'blank':
            return
        if action in ('answer', 'hangup') and armed != action:
            armed = action
            render()
            return
        armed = None
        pending = True
        emit('action', action=action, generation=generation)
        render()

    def unrelated_input(_window, event):
        nonlocal armed
        if event.type in (Gdk.EventType.BUTTON_PRESS, Gdk.EventType.TOUCH_BEGIN):
            widget = Gtk.get_event_widget(event)
            if widget is not None and (isinstance(widget, Gtk.Button)
                                       or widget.get_ancestor(Gtk.Button) is not None):
                return False  # Preserve button activation.
        elif event.type not in (Gdk.EventType.KEY_PRESS, Gdk.EventType.SCROLL):
            return False
        if armed is not None:
            armed = None
            render()
        return event.type == Gdk.EventType.KEY_PRESS

    def render():
        for window in windows.values():
            child = window.get_child()
            if child is not None:
                window.remove(child)
            box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
            box.set_valign(Gtk.Align.CENTER)
            window.add(box)
            if state != 'blank':
                box.add(Gtk.Label(label='Incoming call' if state == 'incoming' else 'Call in progress'))
                actions = (('answer', 'Answer'), ('decline', 'Decline')) if state == 'incoming' else (('hangup', 'Hang up'),)
                for action, label in actions:
                    button = Gtk.Button(label=('Confirm ' + label.lower() + '?') if armed == action else label)
                    button.set_sensitive(not pending)
                    button.connect('clicked', clicked, action)
                    box.add(button)
            window.show_all()
            window.queue_draw()

    def painted(_clock):
        if locked:
            emit('painted', screen=state, generation=generation)

    def add_monitor(_display, monitor):
        window = Gtk.Window()
        window.set_title('Locked call controls')
        window.set_decorated(False)
        window.connect('delete-event', lambda *_: True)
        window.add_events(Gdk.EventMask.BUTTON_PRESS_MASK | Gdk.EventMask.TOUCH_MASK
                          | Gdk.EventMask.KEY_PRESS_MASK | Gdk.EventMask.SCROLL_MASK)
        for signal in ('button-press-event', 'touch-event', 'key-press-event', 'scroll-event'):
            window.connect(signal, unrelated_input)
        # The library must assign the lock-surface role before realization.
        lock.new_surface(window, monitor)
        windows[monitor] = window
        window.show_all()
        window.get_frame_clock().connect('after-paint', painted)
        render()

    def remove_monitor(_display, monitor):
        window = windows.pop(monitor)
        window.destroy()

    def on_locked(*_):
        nonlocal locked
        locked = True
        emit('locked')

    def on_finished(*_):
        # In particular, do not send unlock when acquisition was refused.
        os._exit(1)

    def command(message):
        nonlocal state, generation, armed, pending
        if not isinstance(message, dict):
            raise ValueError('invalid lock control packet')
        screen = message.get('screen')
        if screen == 'release' and set(message) == {'screen'}:
            if not locked:
                raise ValueError('release before compositor lock acknowledgment')
            # Only the privileged owner may authenticate and send this command.
            lock.unlock_and_destroy()
            display.sync()
            emit('released')
            Gtk.main_quit()
            return
        if (screen not in ('blank', 'incoming', 'active')
                or set(message) != {'screen', 'generation'}
                or type(message['generation']) is not int
                or not 0 <= message['generation'] < 2**63):
            raise ValueError('invalid restricted screen request')
        state = screen
        generation = message['generation']
        armed = None
        pending = False
        render()

    def receive(_fd, flags):
        try:
            if flags & (GLib.IO_ERR | GLib.IO_NVAL):
                os._exit(1)
            data = os.read(0, 4096)
            if not data:
                os._exit(1)  # Parent death cannot authorize the compositor.
            packet.extend(data)
            while b'\n' in packet:
                line, _, rest = packet.partition(b'\n')
                if len(line) > 1024:
                    raise ValueError('lock control packet is too large')
                packet[:] = rest
                command(json.loads(line))
            if len(packet) > 1024:
                raise ValueError('lock control packet is too large')
        except BlockingIOError:
            pass
        except (OSError, ValueError, TypeError):
            os._exit(1)
        return True

    lock.connect('locked', on_locked)
    lock.connect('finished', on_finished)
    lock.lock_lock()
    for index in range(display.get_n_monitors()):
        add_monitor(display, display.get_monitor(index))
    display.connect('monitor-added', add_monitor)
    display.connect('monitor-removed', remove_monitor)
    os.set_blocking(0, False)
    GLib.io_add_watch(0, GLib.IO_IN | GLib.IO_HUP | GLib.IO_ERR | GLib.IO_NVAL, receive)
    Gtk.main()


if __name__ == '__main__':
    main()
