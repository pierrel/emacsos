"""Replay observed GTK input contracts without starting a display or network."""
import importlib.util
import io
import json
from pathlib import Path
import sys
from types import SimpleNamespace

import pytest


@pytest.fixture
def viewer(monkeypatch):
    events = SimpleNamespace(**{name: name for name in (
        'KEY_PRESS', 'KEY_RELEASE', 'BUTTON_PRESS', 'BUTTON_RELEASE', 'MOTION_NOTIFY',
        'TOUCH_BEGIN', 'TOUCH_UPDATE', 'TOUCH_END', 'TOUCH_CANCEL')})
    gdk = SimpleNamespace(EventType=events,
        ScrollDirection=SimpleNamespace(UP=0, DOWN=1, LEFT=2, RIGHT=3), ModifierType=SimpleNamespace(
        CONTROL_MASK=4, SHIFT_MASK=1, MOD1_MASK=8, SUPER_MASK=1 << 26, MOD5_MASK=128),
        KEY_Control_L=0xffe3, KEY_Control_R=0xffe4, KEY_Shift_L=0xffe1, KEY_Shift_R=0xffe2,
        KEY_Alt_L=0xffe9, KEY_Alt_R=0xffea, KEY_Super_L=0xffeb, KEY_Super_R=0xffec,
        KEY_ISO_Level3_Shift=0xfe03, KEY_Tab=0xff09, KEY_ISO_Left_Tab=0xfe20)
    encoding = SimpleNamespace(TIGHT=7, XVP=-309, LED_STATE=-261, EXTENDED_DESKTOP_RESIZE=-308,
        DESKTOP_RESIZE=-223, DESKTOP_NAME=-307, LAST_RECT=-224, WMVI=0x574d5669,
        AUDIO=-259, ALPHA_CURSOR=-314, RICH_CURSOR=-239, XCURSOR=-240, POINTER_CHANGE=-257,
        ZRLE=16, HEXTILE=5, RRE=2, COPY_RECT=1, RAW=0)
    class Application:
        def __init__(self, **kwargs): self.application_id = kwargs["application_id"]
        def run(self, _args): return self
    repository = SimpleNamespace(Gdk=gdk, Gtk=SimpleNamespace(Application=Application),
        GLib=SimpleNamespace(), GtkVnc=SimpleNamespace(),
        GVnc=SimpleNamespace(ConnectionEncoding=encoding))
    monkeypatch.setitem(sys.modules, 'gi', SimpleNamespace(require_version=lambda *_: None))
    monkeypatch.setitem(sys.modules, 'gi.repository', repository)
    config = {'api': 'https://fixture.invalid/api/v1/phone', 'thread': 'thread',
              'generation': 'generation', 'token': 'synthetic'}
    monkeypatch.setattr(sys, 'stdin', SimpleNamespace(buffer=io.BytesIO(
        (json.dumps(config) + '\n').encode())))
    spec = importlib.util.spec_from_file_location('native_browser_client',
        Path(__file__).parents[1] / 'phone-browser.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    instance = module.main()
    instance.fixture_main = module.main
    class Connection:
        extended = True
        late_ack_on_reset = False
        log = []
        def get_ext_key_event(self): return self.extended
        def set_encodings(self, values):
            assert -258 not in values and 7 in values and 0 in values
            self.log.append(('encodings', tuple(values)))
            self.extended = self.late_ack_on_reset
            self.late_ack_on_reset = False
            return True
        def key_event(self, down, keysym, scancode):
            assert not self.extended, 'Xvnc rejects extended events with keycode zero'
            assert scancode == 0
            self.log.append(('key', down, keysym))
            return True
    class Screen:
        readonly = False
        pointers = []
        connection = Connection()
        def get_width(self): return 720
        def get_height(self): return 900
        def get_allocated_width(self): return 360
        def get_allocated_height(self): return 270
        def get_read_only(self): return self.readonly
        def set_read_only(self, value): self.readonly = value
        def get_connection(self): return self.connection
        def grab_focus(self): pass
        def send_pointer(self, x, y, mask): self.pointers.append((x, y, mask))
    instance.screen = Screen()
    instance.notices = []
    instance.notice = SimpleNamespace(set_text=instance.notices.append)
    return instance, gdk


def event(kind, **values):
    return SimpleNamespace(type=kind, state=0, **values)


def test_aspect_fit_mouse_drag_uses_visible_slider_coordinates_and_releases_outside(viewer):
    app, _gdk = viewer
    screen = app.screen
    app.mouse(screen, event('BUTTON_PRESS', x=95.5, y=126.5, button=1))
    app.mouse(screen, event('MOTION_NOTIFY', x=215, y=126.5))
    app.mouse(screen, event('BUTTON_RELEASE', x=0, y=126.5, button=1))
    assert screen.pointers == [(78, 421, 1), (476, 421, 1), (476, 421, 0)]
    assert app.mouse_buttons == 0
    app.mouse(screen, event('BUTTON_PRESS', x=0, y=50, button=1))
    assert len(screen.pointers) == 3, 'Letterbox presses must not click a remote edge'


def test_state_only_ctrl_and_late_extended_ack_stay_classic_and_release_on_focus_loss(viewer):
    app, gdk = viewer
    screen = app.screen
    press = event('KEY_PRESS', keyval=ord('a'), hardware_keycode=38)
    press.state = gdk.ModifierType.CONTROL_MASK
    app.key(screen, press)
    screen.connection.extended = True  # A reply to the widget's original encoding request.
    release = event('KEY_RELEASE', keyval=ord('a'), hardware_keycode=38)
    release.state = gdk.ModifierType.CONTROL_MASK
    app.key(screen, release)
    assert app.unfocused(app.screen) is False
    assert [row for row in screen.connection.log if row[0] == 'key'] == [
        ('key', True, gdk.KEY_Control_L), ('key', True, ord('a')),
        ('key', False, ord('a')), ('key', False, gdk.KEY_Control_L)]
    assert len([row for row in screen.connection.log if row[0] == 'encodings']) == 2
    assert not app.modifiers and not app.pressed_keys


def test_physical_modifier_and_changed_release_keyval_preserve_matching_keyups(viewer):
    app, gdk = viewer
    app.key(app.screen, event('KEY_PRESS', keyval=gdk.KEY_Control_R, hardware_keycode=105))
    press = event('KEY_PRESS', keyval=ord('w'), hardware_keycode=25)
    press.state = gdk.ModifierType.CONTROL_MASK
    app.key(app.screen, press)
    release = event('KEY_RELEASE', keyval=ord('x'), hardware_keycode=25)
    release.state = gdk.ModifierType.CONTROL_MASK
    app.key(app.screen, release)
    app.key(app.screen, event('KEY_RELEASE', keyval=gdk.KEY_Control_R, hardware_keycode=105))
    assert [row for row in app.screen.connection.log if row[0] == 'key'] == [
        ('key', True, gdk.KEY_Control_L), ('key', True, ord('w')),
        ('key', False, ord('w')), ('key', False, gdk.KEY_Control_L)]


def test_shift_tab_uses_tab_keysym_and_readonly_input_cannot_send(viewer):
    app, gdk = viewer
    press = event('KEY_PRESS', keyval=gdk.KEY_ISO_Left_Tab, hardware_keycode=23)
    press.state = gdk.ModifierType.SHIFT_MASK
    app.key(app.screen, press)
    assert ('key', True, gdk.KEY_Tab) in app.screen.connection.log
    assert all(row[-1] != gdk.KEY_ISO_Left_Tab for row in app.screen.connection.log)
    app.release()
    previous = list(app.screen.connection.log)
    app.screen.readonly = True
    app.key(app.screen, event('KEY_PRESS', keyval=ord('a'), hardware_keycode=38))
    assert app.screen.connection.log == previous


def test_scroll_touch_accumulates_small_movements_without_button_drag(viewer):
    app, _gdk = viewer
    app.mode = 'Scroll'
    sequence = object()
    app.touch(app.screen, event('TOUCH_BEGIN', x=102, y=30, sequence=sequence))
    for y in (31.5, 33, 34.5, 36):
        app.touch(app.screen, event('TOUCH_UPDATE', x=102, y=y, sequence=sequence))
    app.touch(app.screen, event('TOUCH_END', x=102, y=36, sequence=sequence))
    assert len([row for row in app.screen.pointers if row[-1] == 8]) == 1
    assert all(row[-1] != 1 for row in app.screen.pointers)
    assert app.gesture is None


def test_old_widget_focus_event_cannot_release_new_widget_keys(viewer):
    app, _gdk = viewer
    app.key(app.screen, event('KEY_PRESS', keyval=ord('a'), hardware_keycode=38))
    app.unfocused(object())
    assert app.pressed_keys == {38: ord('a')}
    app.unfocused(app.screen)
    assert not app.pressed_keys
    assert app.screen.connection.log[-1] == ('key', False, ord('a'))


def test_encoding_reset_that_reads_initial_ack_rechecks_before_key_serialization(viewer):
    app, _gdk = viewer
    app.screen.connection.late_ack_on_reset = True
    app.key(app.screen, event('KEY_PRESS', keyval=ord('a'), hardware_keycode=38))
    assert len([row for row in app.screen.connection.log if row[0] == 'encodings']) == 2
    assert [row for row in app.screen.connection.log if row[0] == 'key'] == [('key', True, ord('a'))]


def test_wheel_uses_current_mapped_point_and_preserves_held_button(viewer):
    app, gdk = viewer
    app.mouse_buttons = 1
    app.wheel(app.screen, event('SCROLL', x=215, y=126.5, direction=gdk.ScrollDirection.DOWN))
    assert app.screen.pointers == [(476, 421, 17), (476, 421, 1)]
    assert app.last == (476, 421)


def test_startup_waits_for_capability_receipt_in_real_frame_then_withdraws_once(viewer):
    app, _gdk = viewer
    screen = app.screen
    screen.readonly = True
    screen.connection.extended = False
    app.initialized(screen)
    assert screen.readonly and screen.connection.log == []
    app.received_screen(screen, screen.connection)
    assert screen.readonly and not app.negotiation_started
    screen.connection.extended = True
    app.received_screen(object(), screen.connection)
    assert screen.readonly and not app.negotiation_started
    app.received_screen(screen, screen.connection)
    assert not screen.readonly and app.negotiation_started
    assert len(screen.connection.log) == 1
    app.received_screen(screen, screen.connection)
    assert len(screen.connection.log) == 1


def test_failed_classic_negotiation_keeps_input_readonly(viewer):
    app, _gdk = viewer
    app.screen.readonly = True
    app.screen.connection.set_encodings = lambda _values: False
    app.received_screen(app.screen, app.screen.connection)
    assert app.screen.readonly and app.negotiation_started
    assert 'control may still be held' in app.notices[-1]


def test_replacement_screen_resets_zoom_to_its_visible_aspect_fit(viewer, monkeypatch):
    app, gdk = viewer
    from gi.repository import GtkVnc
    app.fitting, app.zoom = False, 150
    screen = app.screen
    for name in ['set_scaling', 'set_keep_aspect_ratio', 'set_keyboard_grab',
                 'set_pointer_grab', 'add_events', 'connect', 'show']:
        monkeypatch.setattr(screen, name, lambda *_: None, raising=False)
    monkeypatch.setattr(screen.connection, 'connect', lambda *_: None, raising=False)
    monkeypatch.setattr(GtkVnc, 'Display', SimpleNamespace(new=lambda: screen), raising=False)
    monkeypatch.setattr(gdk, 'EventMask', SimpleNamespace(TOUCH_MASK=1), raising=False)
    app.screen_holder = SimpleNamespace(pack_start=lambda *_: None)
    monkeypatch.setattr('threading.Thread', lambda **_: SimpleNamespace(start=lambda: None))
    app.start_connection()
    assert app.fitting is True and app.zoom == 100
    assert app.point(95.5, 126.5) == (78, 421)


def test_application_identity_separates_api_origins_and_generations(viewer, monkeypatch):
    app, _gdk = viewer
    ids = [app.application_id]
    for api, generation in [('https://fixture.invalid/api/v1/phone', 'new-generation'),
                            ('https://other.invalid/api/v1/phone', 'new-generation')]:
        config = {'api': api, 'thread': 'thread', 'generation': generation, 'token': 'synthetic'}
        monkeypatch.setattr(sys, 'stdin', SimpleNamespace(buffer=io.BytesIO(
            (json.dumps(config) + '\n').encode())))
        ids.append(app.fixture_main().application_id)
    assert len(set(ids)) == 3, 'GApplication must not activate an obsolete native viewer'
