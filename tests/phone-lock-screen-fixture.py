#!/usr/bin/python3
"""Synthetic guest driver, never a runtime payload or authentication endpoint.

Run in a disposable graphical guest with synthetic underlying app state. Feed
JSON commands on stdin; this parent prints the real lock client's events. Its
action handler models successful call operations without contacting a modem.
"""

import json
import os
from pathlib import Path
import selectors
import subprocess
import sys


def main():
    source = Path(__file__).resolve().parents[1] / 'deploy/pinephone/phone-lock-screen.py'
    process = subprocess.Popen(['/usr/bin/python3', str(source)], stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, bufsize=0)
    poll = selectors.DefaultSelector()
    poll.register(0, selectors.EVENT_READ, 'command')
    poll.register(process.stdout, selectors.EVENT_READ, 'event')
    buffers = {'command': bytearray(), 'event': bytearray()}
    while True:
        for key, _ in poll.select():
            data = os.read(key.fd, 4096)
            if not data:
                process.kill()
                return process.wait()
            buffer = buffers[key.data]
            buffer.extend(data)
            while b'\n' in buffer:
                line, _, rest = buffer.partition(b'\n')
                buffer[:] = rest
                message = json.loads(line)
                if key.data == 'command':
                    process.stdin.write(line + b'\n')
                else:
                    print(line.decode(), flush=True)
                    if message.get('event') == 'action':
                        screen = 'active' if message['action'] == 'answer' else 'blank'
                        process.stdin.write(json.dumps({'screen': screen,
                            'generation': message['generation'] + 1}).encode() + b'\n')
                    elif message.get('event') == 'released':
                        return process.wait(timeout=3)


if __name__ == '__main__':
    raise SystemExit(main())
