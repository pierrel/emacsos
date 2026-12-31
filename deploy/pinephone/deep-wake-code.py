"""Silent physical-button entry policy; hardware ownership stays with its caller."""

import struct
import hmac


EVENT = struct.Struct('@llHHi')
POWER = 116
UP = 115
DOWN = 114


class DeepWakeCode:
    """Route trusted button packets while a confirmed deep-resume lock is set.

    The owner must suppress input delivery and prevent display-on independently
    of this entry state. A failed attempt never releases that protection.
    """

    def __init__(self, length, verify, display, red):
        self.length = length
        self.verify = verify
        self.display = display
        self.red = red
        self.locked = False
        self.deadline = None
        self.buttons = set()
        self.entry = []
        self.arming = False
        self.resync = set()
        self.require_power_release = False
        self.symbol = None

    def completed_sleep(self):
        """Accept the owner's confirmed suspend/resume boundary, not seat resume."""
        self.locked = True
        self.deadline = None
        self.entry.clear()
        self.arming = False
        self.symbol = None
        self.buttons.clear()
        self.resync.clear()
        self.require_power_release = False

    def expire(self, now):
        if self.deadline is not None and now >= self.deadline:
            self.reject()

    def reject(self):
        self.deadline = None
        self.entry.clear()
        self.arming = False
        self.symbol = None
        self.red()

    def cancel_entry(self):
        """A call surface supersedes entry without authorizing normal access."""
        self.deadline = None
        self.entry.clear()
        self.arming = False
        self.symbol = None
        self.require_power_release = POWER in self.buttons

    def packets(self, data, now, source='buttons'):
        """Process complete evdev packets from the owner's verified input fds."""
        if not data or len(data) % EVENT.size:
            raise ValueError('invalid physical button packet')
        self.expire(now)
        for _, _, kind, code, value in EVENT.iter_unpack(data):
            if kind == 0 and code == 3:  # SYN_DROPPED invalidates entry history.
                if self.locked and self.deadline is not None:
                    self.reject()
                self.resync.add(source)
                self.buttons.clear()
                self.require_power_release = True
                self.symbol = None
                continue
            if self.resync:
                if source in self.resync and kind == 0 and code == 0:
                    self.resync.remove(source)
                continue
            if kind != 1 or code not in (POWER, UP, DOWN):
                continue
            if value == 0:
                was_pressed = code in self.buttons
                self.buttons.discard(code)
                if code == POWER:
                    self.require_power_release = False
                if self.arming:
                    if code == POWER:
                        self.arming = False
                    continue
                if (self.locked and self.deadline is not None and was_pressed and self.symbol == code
                        and not self.buttons):
                    self.symbol = None
                    self.entry.append(code)
                    if len(self.entry) != self.length:
                        continue
                    if self.verify(tuple(self.entry)):
                        self.deadline = None
                        self.entry.clear()
                        self.display('unlock')
                        self.locked = False
                    else:
                        self.reject()
                continue
            if value != 1 or code in self.buttons:
                continue
            self.buttons.add(code)
            if not self.locked:
                if code == POWER:
                    self.display('press')
                continue
            if self.require_power_release:
                continue
            if code == POWER and self.deadline is None and self.buttons == {POWER}:
                # This deliberate press opens entry, and is never a code symbol.
                self.entry.clear()
                self.deadline = now + 5
                self.arming = True
                self.display('entry')
            elif self.deadline is not None and not self.arming:
                if self.buttons - {code}:
                    self.reject()
                else:
                    self.symbol = code

    def unsolicited_wake(self):
        """Preserve ordinary wake while a locked call/SMS cannot grant access."""
        if not self.locked:
            self.display('wake')


class Enrollment:
    """Fresh physical presence, then two whole entries without logging symbols."""

    def __init__(self, length, remove, now, progress, complete):
        if type(length) is not int or not 1 <= length <= 32:
            raise ValueError('code length must be between 1 and 32')
        self.length, self.remove = length, remove
        self.progress, self.complete = progress, complete
        self.deadline = now + 120
        self.started = now
        self.phase = 'clear'
        self.buttons = set()
        self.hold = None
        self.entry = []
        self.first = None
        self.presence_validated = False
        self.progress('Release buttons, then hold both volume buttons for two seconds.')

    def tick(self, now):
        if now >= self.deadline:
            raise TimeoutError('physical setup expired')
        if self.phase == 'clear' and not self.buttons:
            self.phase = 'presence'
        if self.phase == 'presence' and self.hold is not None and now - self.hold >= 2:
            self.phase = 'release'
            self.progress('Release both volume buttons.')

    def packets(self, data, now):
        if not data or len(data) % EVENT.size:
            raise ValueError('invalid setup input packet')
        if now < self.started:
            return  # Events queued before the request cannot authorize setup.
        self.tick(now)
        for _, _, kind, key, value in EVENT.iter_unpack(data):
            if kind == 0 and key == 3:
                raise ValueError('setup input history was lost')
            if kind != 1 or key not in (POWER, UP, DOWN):
                continue
            if value == 1 and key not in self.buttons:
                self.buttons.add(key)
                if self.phase == 'presence':
                    self.hold = now if self.buttons == {UP, DOWN} else None
                elif self.phase in ('first', 'second') and len(self.buttons) > 1:
                    raise ValueError('press and release one button at a time')
            elif value == 0:
                pressed = key in self.buttons
                self.buttons.discard(key)
                if self.phase == 'release' and pressed and key in (UP, DOWN):
                    if self.hold is None or now - self.hold < 2:
                        self.phase = 'presence'
                        self.hold = None
                        self.presence_validated = False
                        self.progress('Hold both volume buttons for two full seconds, then release.')
                    else:
                        self.presence_validated = True
                if self.phase == 'release' and not self.buttons and self.presence_validated:
                    if self.remove:
                        self.complete(None)
                        self.phase = 'done'
                    else:
                        self.phase = 'first'
                        self.progress('Enter the new sequence using any of the three buttons.')
                elif self.phase in ('first', 'second') and pressed and not self.buttons:
                    self.entry.append(key)
                    self.progress(('First' if self.phase == 'first' else 'Repeat')
                                  + ': ' + '•' * len(self.entry))
                    if len(self.entry) == self.length:
                        if self.phase == 'first':
                            self.first = bytes(self.entry)
                            self.entry.clear()
                            self.phase = 'second'
                            self.progress('Repeat the complete sequence.')
                        else:
                            if not hmac.compare_digest(self.first, bytes(self.entry)):
                                raise ValueError('the two entries did not match')
                            sequence = tuple(self.entry)
                            self.first = None
                            self.entry.clear()
                            self.phase = 'done'
                            self.complete(sequence)
                elif self.phase == 'presence':
                    self.hold = None
