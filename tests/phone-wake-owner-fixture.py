#!/usr/bin/python3
"""Disposable-guest owner integration witness; never a runtime payload.

Uses the real owner, private IPC, fork supervision and GTK lock client. Only
evdev/sysfs, call transport and connector selection are synthetic. No actual
suspend or modem operation is performed. The virtual marker is mandatory.
"""

import fcntl
import json
import os
from pathlib import Path
import pwd
import runpy
import select
import shlex
import struct
import tempfile


SOURCE = Path(__file__).resolve().parents[1]
INSTALLED = Path('/usr/local/share/emacsos-openrc')


def main():
    if os.geteuid() != 0 or not (INSTALLED / 'virtual').is_file():
        raise SystemExit('Run only as root in the disposable virtual phone.')
    root = Path(tempfile.mkdtemp(prefix='phone-wake-owner-'))
    root.chmod(0o755)
    power = root / 'power'
    (power / 'suspend_stats').mkdir(parents=True)
    (power / 'mem_sleep').write_text('s2idle [deep]\n')
    (power / 'suspend_stats/success').write_text('32\n')
    (root / 'boot-id').write_text('synthetic-owner-boot\n')
    for name in ('deep-wake-code.py', 'deep-wake-state.py', 'deep-wake-owner.py',
                 'deep-wake-settings.py', 'phone-lock-screen.py'):
        text = (SOURCE / 'deploy/pinephone' / name).read_text()
        text = text.replace("Path('/usr/local/share/emacsos-openrc')", 'Path(%r)' % str(root))
        text = text.replace('/usr/local/share/emacsos-openrc/phone-lock-screen.py', str(root / 'phone-lock-screen.py'))
        for original, replacement in (
                ("Path('/etc/emacsos-deep-wake-code.json')", root / 'code.json'),
                ("Path('/run/emacsos-deep-wake')", root / 'run'),
                ("Path('/sys/power')", power),
                ("Path('/proc/sys/kernel/random/boot_id')", root / 'boot-id')):
            text = text.replace(original, 'Path(%r)' % str(replacement))
        (root / name).write_text(text)
        (root / name).chmod(0o644)
    # Reconciliation needs the production lock validator, using a private lock.
    monitor_text = (SOURCE / 'deploy/pinephone/openrc-power-monitor').read_text()
    (root / 'power-monitor').write_text(monitor_text)
    lock = root / 'display.lock'
    lock.touch(mode=0o600)
    user = pwd.getpwnam('emacsos-lab')
    os.chown(lock, user.pw_uid, user.pw_gid)
    os.mkfifo(root / 'entry-go', 0o600)
    owner_path = root / 'deep-wake-owner.py'
    owner_path.write_text(owner_path.read_text().replace('/run/emacsos-power-state.lock', str(lock)))
    settings_path = root / 'deep-wake-settings.py'
    settings_path.write_text(settings_path.read_text().replace('/run/emacsos-power-state.lock', str(lock)))
    native = '''import os,pwd,runpy,sys,select
from pathlib import Path
root=Path(sys.argv[1]); state=runpy.run_path(str(root/'deep-wake-state.py'))
confirmed=sys.argv[2] not in ('veto','gap-veto'); die=sys.argv[2] == 'die'
baseline=state['counter'](); original=state['clock']
def synthetic_clock():
 value=original()
 if confirmed and state['counter']()==baseline:value['boot']-=1_000_000_000
 return value
state['resolve'].__globals__['clock']=synthetic_clock
monitor=runpy.run_path(str(root/'power-monitor'))
fd=monitor['locked_file'](str(root/'display.lock'),pwd.getpwnam('emacsos-lab').pw_uid)
try:
 with state['native_sleep']() as entering:
  if sys.argv[2]=='gap-veto':entering()
  if sys.argv[2] in ('hold','gap-veto'):
   control=os.open(root/'entry-go',os.O_RDWR|os.O_NONBLOCK)
   (root/'before-entry').touch()
   if not select.select([control],[],[],10)[0]:raise TimeoutError('entry fixture expired')
   os.read(control,1);os.close(control)
  if sys.argv[2]!='gap-veto':entering()
  if confirmed:(root/'power/suspend_stats/success').write_text(str(baseline+1))
  if die:os._exit(0)
finally:os.close(fd)
print('synthetic writer complete',flush=True)
'''
    (root / 'native.py').write_text(native)
    state = runpy.run_path(str(root / 'deep-wake-state.py'))
    state['initialize']()
    state['enroll']((116, 115, 116))  # Synthetic fixture only, not a product default.
    pipes = {name: os.pipe2(os.O_NONBLOCK | os.O_CLOEXEC) for name in ('power', 'ring', 'volume')}
    os.mkfifo(root / 'commands', 0o600)
    sockets = list(Path('/run/emacsos-ui').glob('sway-ipc.*.sock'))
    if len(sockets) != 1:
        raise SystemExit('Expected one real guest Sway socket.')
    addon = '''
class FixtureOwner(Owner):
 def __init__(self,*args):
  super().__init__(*args)
  self.fixture_call=None; self.fixture_on=True; self.command_buffer=bytearray()
  self.command_fd=os.open(ROOT/'commands',os.O_RDWR|os.O_NONBLOCK|os.O_CLOEXEC)
  self.GLib.io_add_watch(self.command_fd,self.GLib.IO_IN,self.fixture_command)
 def grab(self,enabled):
  if self.volume is None:
   self.volume=VOLUME_FD; self.inputs[self.volume]=('volume',0)
   self.guard.register(self.volume,select.EPOLLIN|WAKEUP)
  self.grabbed=enabled
 def refresh_calls(self,rearm=None):
  if self.current_call!=self.fixture_call or rearm==self.generation:
   self.current_call=self.fixture_call
   if self.gate.locked:self.show_call()
 def job(self,args,finish):
  if args[0]=='/usr/local/sbin/emacsos-openrc-suspend':
   action=args[1]
   with (ROOT/'audit').open('a') as out:out.write(json.dumps({'display':action})+'\\n')
   if action=='activity':
    text='exec /usr/bin/env XDG_RUNTIME_DIR=/run/emacsos-ui WAYLAND_DISPLAY='+WAYLAND_NAME+' /usr/bin/wtype -k F24'
   else:
    self.fixture_on=(not self.fixture_on) if action=='press' else action in ('wake','call-wake')
    text='exec /usr/bin/swaymsg -s '+SOCKET_QUOTED+' "output * power '+('on' if self.fixture_on else 'off')+'"'
   super().job(['/bin/su','-s','/bin/sh',self.user.pw_name,'-c',text],finish)
  elif args[0]==CALL:
   with (ROOT/'audit').open('a') as out:out.write(json.dumps({'call':args[1:]})+'\\n')
   self.fixture_call=({**self.fixture_call,'state':4} if args[1]=='answer' else None)
   self.GLib.idle_add(lambda:(finish(True,''),False)[1])
  else:super().job(args,finish)
 def fixture_command(self,*_):
  self.command_buffer.extend(os.read(self.command_fd,4096))
  while b'\\n' in self.command_buffer:
   line,_,rest=self.command_buffer.partition(b'\\n');self.command_buffer[:]=rest
   msg=json.loads(line)
   if 'key' in msg:
    key,value=msg['key']; now=time.monotonic();sec=int(now);usec=int((now-sec)*1_000_000)
    fd=POWER_WRITE if key==116 else VOLUME_WRITE
    os.write(fd,EVENT.pack(sec,usec,1,key,value))
   elif 'call' in msg:
    self.fixture_call=({'owner':':1.42','path':'/org/freedesktop/ModemManager1/Call/1',
                      'state':3 if msg['call']=='incoming' else 4} if msg['call']!='end' else None)
    self.refresh_calls()
   elif 'sleep' in msg:
    self.job(['/usr/bin/python3',str(ROOT/'native.py'),str(ROOT),msg['sleep']],
             lambda ok,out:print(json.dumps({'writer_ok':ok,'result':out}),flush=True))
   elif 'enter' in msg:
    control=os.open(ROOT/'entry-go',os.O_WRONLY|os.O_NONBLOCK)
    os.write(control,b'1');os.close(control)
  return True
Owner=FixtureOwner
'''
    wayland = [path.name for path in Path('/run/emacsos-ui').glob('wayland-*') if path.is_socket()]
    if len(wayland) != 1:
        raise SystemExit('Expected one real guest Wayland socket.')
    constants = '\nVOLUME_FD=%r\nPOWER_WRITE=%r\nVOLUME_WRITE=%r\nSOCKET_QUOTED=%r\nWAYLAND_NAME=%r\n' % (
        pipes['volume'][0], pipes['power'][1], pipes['volume'][1], shlex.quote(str(sockets[0])), wayland[0])
    owner_path.write_text(owner_path.read_text() + constants + addon)
    # The production bootstrap is used; only FIFO-specific ioctls are modeled.
    real_ioctl = fcntl.ioctl
    def fixture_ioctl(fd, request, argument=0):
        if request in (0x400445a0, 0x40044590):
            return 0
        if request == 0x80604518:
            return bytes(96)
        return real_ioctl(fd, request, argument)
    fcntl.ioctl = fixture_ioctl
    monitor = runpy.run_path(str(SOURCE / 'deploy/pinephone/openrc-power-monitor'))
    monitor['configured_monitor'].__globals__['WAKE_ROOT'] = root
    guard = select.epoll()
    inputs = {pipes['power'][0]: ('axp20x-pek', 116), pipes['ring'][0]: ('gpio-keys', 143)}
    for fd in inputs:
        guard.register(fd, select.EPOLLIN | (1 << 29))
    print(json.dumps({'directory': str(root), 'synthetic_code': ['Wake', 'Up', 'Wake']}), flush=True)
    monitor['configured_monitor'](guard, inputs, user)


if __name__ == '__main__':
    main()
