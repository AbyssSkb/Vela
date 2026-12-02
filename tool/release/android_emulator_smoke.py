"""Exercise an installed Vela APK on a disposable Android emulator."""

import argparse
from pathlib import Path
import re
import subprocess
import time
import xml.etree.ElementTree as ET

PACKAGE = 'com.example.vela'
ACTIVITY = f'{PACKAGE}/.MainActivity'
REMOTE_XML = '/sdcard/vela-smoke-window.xml'
DEVICE_CODE = re.compile(r'(?<![0-9a-f])[0-9a-f]{64}(?![0-9a-f])')
BOUNDS = re.compile(r'\[(\d+),(\d+)\]\[(\d+),(\d+)\]')


def labels(node):
    return tuple(value for name in ('text', 'content-desc')
                 for value in node.get(name, '').splitlines() if value)


def labeled_nodes(root, label):
    return [node for node in root.iter('node') if label in labels(node)]


def tap_position(root, label):
    # Flutter may expose a label as a separate descendant of a clickable node.
    nodes = labeled_nodes(root, label)
    for node in sorted(nodes, key=lambda n: n.get('clickable') != 'true'):
        if match := BOUNDS.fullmatch(node.get('bounds', '')):
            x1, y1, x2, y2 = map(int, match.groups())
            if x1 < x2 and y1 < y2 and node.get('enabled') == 'true':
                return (x1 + x2) // 2, (y1 + y2) // 2
    raise ValueError(f'No enabled UI target: {label}')


def device_code(root):
    codes = set()
    for node in root.iter('node'):
        for name in ('text', 'content-desc'):
            value = node.get(name, '')
            codes.update(match.group() for match in DEVICE_CODE.finditer(value))
            compact = ''.join(value.split())
            if DEVICE_CODE.fullmatch(compact):
                codes.add(compact)
    return next(iter(codes)) if len(codes) == 1 else None


def destroyed_activities(events):
    return sum('com.example.vela.MainActivity' in line or ACTIVITY in line
               for line in events.splitlines())


def adb(*args, check=True, timeout=30):
    result = subprocess.run(['adb', *map(str, args)], text=True, capture_output=True,
                            check=check, timeout=timeout)
    return result.stdout.strip()


def read_ui():
    adb('shell', 'rm', '-f', REMOTE_XML)
    adb('shell', 'uiautomator', 'dump', '--compressed', REMOTE_XML, timeout=20)
    return ET.fromstring(adb('exec-out', 'cat', REMOTE_XML))


def wait_for(condition, description, seconds=60):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if result := condition():
            return result
        time.sleep(0.4)
    raise RuntimeError(f'Timed out waiting for {description}')


def wait_ui(condition, description, seconds=90):
    latest = None

    def probe():
        nonlocal latest
        try:
            latest = read_ui()
        except (ET.ParseError, subprocess.CalledProcessError, subprocess.TimeoutExpired):
            return None
        return latest if condition(latest) else None

    try:
        return wait_for(probe, description, seconds)
    except RuntimeError as error:
        # Only disposable fixture UI is observed; never print the device identity.
        visible = [] if latest is None else [DEVICE_CODE.sub('[device code]', label)
                                             for node in latest.iter('node') for label in labels(node)]
        raise RuntimeError(f'{error}; last UI labels: {visible[:30]}') from None


def ready(root):
    return bool(labeled_nodes(root, 'Connect your devices') and labeled_nodes(root, 'Device code'))


def launch(clear_task=False):
    # FLAG_ACTIVITY_NEW_TASK | FLAG_ACTIVITY_CLEAR_TASK finishes the existing
    # task before launching a new Activity, without force-stopping the app.
    flags = ('-f', '0x10008000') if clear_task else ()
    output = adb('shell', 'am', 'start', '-W', *flags, '-n', ACTIVITY)
    if 'Status: ok' not in output:
        raise RuntimeError(f'Android failed to start Vela: {output}')
    return wait_ui(ready, 'Vela device home')


def tap(root, label):
    adb('shell', 'input', 'tap', *tap_position(root, label))


def read_identity(root):
    tap(root, 'Device code')
    dialog = wait_ui(lambda ui: device_code(ui) is not None, 'Vela device code')
    code = device_code(dialog)
    tap(dialog, 'Close')
    wait_ui(ready, 'Vela device home after closing code')
    return code


def is_foreground():
    activities = adb('shell', 'dumpsys', 'activity', 'activities')
    resumed = [line for line in activities.splitlines()
               if 'topResumedActivity=' in line or 'mResumedActivity:' in line]
    return any(PACKAGE in line for line in resumed) if resumed else None


def destruction_count():
    events = adb('logcat', '-b', 'events', '-d', '-s', 'wm_on_destroy_called', 'am_on_destroy_called')
    return destroyed_activities(events)


def smoke(apk: Path):
    adb('install', '-g', apk, timeout=120)
    initial = read_identity(launch())
    # Ten ordinary home/reopen cycles, followed by ten task-clearing
    # relaunches. The app-side onDestroy event must actually be observed.
    for cycle in range(20):
        recreate = cycle >= 10
        before = destruction_count() if recreate else None
        adb('shell', 'input', 'keyevent', 'KEYCODE_HOME')
        wait_for(lambda: is_foreground() is False, 'Vela background transition', 15)
        launch(clear_task=recreate)
        if before is not None:
            wait_for(lambda: destruction_count() > before, 'Android activity destruction', 20)
        print(f'Foreground/background cycle {cycle + 1}/20 passed', flush=True)

    # Force-stop is a real process termination, not a pending-transfer crash.
    for cycle in range(3):
        adb('shell', 'am', 'force-stop', PACKAGE)
        wait_for(lambda: not adb('shell', 'pidof', PACKAGE, check=False), 'Vela process exit', 15)
        if read_identity(launch()) != initial:
            raise RuntimeError('Device identity changed after force-stop')
        print(f'Force-stop/start cycle {cycle + 1}/3 passed; identity preserved', flush=True)
    adb('shell', 'am', 'force-stop', PACKAGE)
    print('Android packaged lifecycle smoke passed (no peer transfers or receive commit-boundary crashes).')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('apk', type=Path)
    smoke(parser.parse_args().apk)
