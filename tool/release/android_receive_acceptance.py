"""Normal-user manual/automatic receive acceptance on one disposable English API 35 AVD."""

import argparse
import hashlib
import json
import re
import select
import subprocess
import tempfile
from contextlib import contextmanager
from pathlib import Path

from android_emulator_smoke import (ACTIVITY, BOUNDS, PACKAGE, adb, is_foreground, labeled_nodes,
                                    labels, launch, read_identity, tap, wait_for, wait_ui)

CTA = 'incoming-notification-action'
PERMISSION = 'android.permission.POST_NOTIFICATIONS'
CHANNEL = 'incoming_offers'
PEER = 'Desktop fixture'
SETTINGS = 'com.android.settings'


def require(value, description):
    if not value:
        raise RuntimeError(description)


def resource(node, name):
    return node.get('resource-id', '').split('/')[-1] == name


def bounds(node):
    return tuple(map(int, BOUNDS.fullmatch(node.get('bounds', '')).groups()))


def click(node):
    x, y, right, bottom = bounds(node)
    require(node.get('enabled') == 'true' and right > x and bottom > y, 'Disabled/empty UI target')
    adb('shell', 'input', 'tap', (x + right) // 2, (y + bottom) // 2)


def nodes(root, name):
    return [node for node in root.iter('node') if resource(node, name)]


def cta(label):
    def matches(root):
        return any(labeled_nodes(node, label) for node in nodes(root, CTA))
    root = wait_ui(matches, f'home CTA: {label}')
    return next(node for node in nodes(root, CTA) if labeled_nodes(node, label))


def label(name):
    return wait_ui(lambda r: labeled_nodes(r, name), name)


def home():
    adb('shell', 'input', 'keyevent', 'KEYCODE_HOME')
    wait_for(lambda: is_foreground() is False, 'Android home')


def resume():
    adb('shell', 'am', 'start', '-W', '-n', ACTIVITY)
    wait_for(is_foreground, 'Vela foreground')


def permission():
    dump = adb('shell', 'dumpsys', 'package', PACKAGE)
    match = re.search(r'android\.permission\.POST_NOTIFICATIONS: granted=(true|false)', dump)
    require(match, 'POST_NOTIFICATIONS not declared in package runtime permissions')
    return match[1] == 'true'


def notification():
    keys = adb('shell', 'cmd', 'notification', 'list').splitlines()
    return any(key.split('|')[1:3] == [PACKAGE, '32'] for key in keys)


def wake_lock():
    power = adb('shell', 'dumpsys', 'power')
    locks = re.search(r'(?m)^Wake Locks: size=\d+[^\n]*\n((?:[ \t]+[^\n]+\n)*)', power)
    require(locks, 'Active wake lock section unavailable')
    return any('PARTIAL_WAKE_LOCK' in line and f"'{PACKAGE}:receiving'" in line and
               'DISABLED' not in line for line in locks[1].splitlines())


class Evidence:
    def __init__(self, directory):
        self.directory = directory
        directory.mkdir(parents=True, exist_ok=True)
        self.data = {}

    def fact(self, name, value):
        self.data[name] = value
        (self.directory / 'observations.json').write_text(json.dumps(self.data, indent=2) + '\n')
        print(f'{name}: {value}', flush=True)

    def png(self, name):
        # Called only on named fixture screens, never on code, QR or pairing screens.
        with (self.directory / (name + '.png')).open('wb') as output:
            subprocess.run(['adb', 'exec-out', 'screencap', '-p'], stdout=output, check=True, timeout=15)


class Peer:
    def __init__(self, process):
        self.process = process

    def command(self, value):
        self.process.stdin.write((str(value) + '\n').encode())

    def event(self, expected, timeout=90):
        stream = self.process.stdout
        require(select.select([stream], [], [], timeout)[0], f'Desktop timed out waiting for {expected}')
        event = stream.readline().strip()
        require(event == expected.encode(), f'Desktop did not report {expected}')

    def sent(self):
        stream = self.process.stdout
        require(select.select([stream], [], [], 120)[0], 'Desktop send timed out')
        event = stream.readline().strip()
        if event == b'receiving':
            self.event('sent', 120)
        else:
            require(event == b'sent', 'Desktop transfer failed')


@contextmanager
def paired(apk, exe, evidence, scenario):
    require(not adb('shell', 'pm', 'list', 'packages', PACKAGE), 'Scenario requires a clean install')
    require('Success' in adb('install', apk, timeout=120), 'APK install failed')  # deliberately no -g
    root = launch()
    require(not nodes(root, CTA) and not permission(), 'Unexpected pre-pairing permission or CTA')
    code = read_identity(root)  # The node has initialized its actual identity before sampling.
    if scenario == 'denied':
        home()
        evidence.fact('wake_lock_background_no_peer', wake_lock())
        launch()
    with subprocess.Popen([exe], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, bufsize=0) as process:
        peer = Peer(process)
        try:
            peer.event('online')
            peer.command(code)
            dialog = wait_ui(lambda r: labeled_nodes(r, 'Add device?') and labeled_nodes(r, PEER),
                             'real incoming pairing request')
            tap(dialog, 'Add')
            peer.event('paired')
            cta('Allow alerts')  # No unsolicited runtime dialog after the real handshake.
            require(not permission(), 'Permission changed before tapping the home CTA')
            yield peer
        finally:
            process.kill()
    require('Success' in adb('uninstall', PACKAGE), 'Clean uninstall failed')
    print(f'{scenario}: fixture process stopped and APK uninstalled', flush=True)


def choose_permission(evidence, grant):
    click(cta('Allow alerts'))
    name = 'permission_allow_button' if grant else 'permission_deny_button'
    dialog = wait_ui(lambda r: any(n.get('package', '').endswith('.permissioncontroller')
                                   for n in nodes(r, name)), 'system notification permission dialog')
    evidence.png('permission-' + ('allow' if grant else 'deny'))
    click(nodes(dialog, name)[0])
    if grant:
        wait_for(permission, 'POST_NOTIFICATIONS granted')
        wait_ui(lambda r: labeled_nodes(r, 'Devices') and not nodes(r, CTA), 'granted home, no CTA')
    else:
        cta('Open settings')  # A denial must not open system settings on its own.
        require(not permission(), 'Permission unexpectedly granted')


def begin_file(peer, work, name, size):
    path = work / (name + '.bin')
    block = hashlib.shake_256(name.encode()).digest(64 * 1024)
    with path.open('wb') as stream:
        for _ in range(size // len(block)):
            stream.write(block)
    remote = '/sdcard/Download/' + path.name
    require(adb('shell', 'ls', remote, check=False) != remote, 'Stale destination file')
    peer.command(path)
    return path, remote


def verify_file(peer, fixture, evidence):
    path, remote = fixture
    peer.sent()
    with path.open('rb') as stream:
        digest = hashlib.file_digest(stream, 'sha256').hexdigest()
    wait_for(lambda: adb('shell', 'sha256sum', remote, check=False).split()[:1] == [digest],
             'published Downloads file matching sender SHA-256')
    evidence.fact(path.stem, {'verified_bytes': path.stat().st_size, 'sha256': digest})


def enable_auto():
    root = wait_ui(lambda r: labeled_nodes(r, 'Settings') or labeled_nodes(r, 'Show menu'), 'home toolbar')
    if not labeled_nodes(root, 'Settings'):
        tap(root, 'Show menu')
        root = label('Settings')
    tap(root, 'Settings')
    root = label('General')
    for _ in range(6):
        switches = labeled_nodes(root, 'Auto accept')
        if switches and switches[0].get('checkable') == 'true':
            require(switches[0].get('checked') == 'false', 'Auto accept already enabled')
            click(switches[0])
            wait_ui(lambda r: any(n.get('checked') == 'true' for n in labeled_nodes(r, 'Auto accept')),
                    'Auto accept enabled')
            adb('shell', 'input', 'keyevent', 'BACK')
            wait_ui(lambda r: labeled_nodes(r, 'Devices') and not nodes(r, CTA), 'automatic receive home')
            return
        scroll = next(n for n in root.iter('node') if n.get('scrollable') == 'true')
        x, y, right, bottom = bounds(scroll)
        mid = (x + right) // 2
        adb('shell', 'input', 'swipe', mid, y + (bottom-y)*4//5, mid, y + (bottom-y)//5, 400)
        root = wait_ui(lambda r: labeled_nodes(r, 'Settings'), 'settings scroll')
    raise RuntimeError('Auto accept switch not found')


def denied_case(peer, work, evidence):
    evidence.png('paired-allow-alerts')
    home()
    evidence.fact('wake_lock_background_idle_paired', wake_lock())
    resume()
    choose_permission(evidence, False)
    adb('shell', 'am', 'force-stop', PACKAGE)
    resume()
    recovery = cta('Open settings')
    require(not permission(), 'Denial was not retained after restart')
    evidence.png('denied-after-restart')
    click(recovery)
    wait_ui(lambda r: any(n.get('package') == SETTINGS for n in labeled_nodes(r, 'All Vela notifications')),
            'Android app-level notification settings')
    adb('shell', 'input', 'keyevent', 'BACK')
    cta('Open settings')
    home()
    fixture = begin_file(peer, work, 'manual-foreground', 64 * 1024)
    # No posting is possible here. Wait for Vela's actual offer action PendingIntent
    # so an empty shade before the network request arrives cannot pass the check.
    wait_for(lambda: 'vela://offer/' in adb('shell', 'dumpsys', 'activity', 'intents', PACKAGE),
             'received background offer actions')
    require(not notification() and not permission(), 'Denied offer unexpectedly notified')
    evidence.fact('denied_pending_offer_no_notification', True)
    resume()
    dialog = wait_ui(lambda r: labeled_nodes(r, 'Accept') and any('manual-foreground.bin' in text
                     for n in r.iter('node') for text in labels(n)), 'matching foreground offer')
    evidence.png('denied-foreground-offer')
    tap(dialog, 'Accept')
    verify_file(peer, fixture, evidence)
    enable_auto()
    home()
    fixture = begin_file(peer, work, 'automatic-denied', 64 * 1024)
    verify_file(peer, fixture, evidence)  # No Android input while this offer is outstanding.
    require(is_foreground() is False and not permission() and not notification(), 'Automatic receipt prompted')
    evidence.fact('auto_saved_in_background_without_user_input', True)


def channel_settings():
    # API 35 redirects CHANNEL_NOTIFICATION_SETTINGS through ChannelPanelActivity
    # to a generic SubSettings activity; its visible title + master switch identify
    # the actual channel. The app-level screen instead has "All Vela notifications".
    return wait_ui(lambda r: any(n.get('package') == SETTINGS for n in labeled_nodes(r, 'Incoming requests'))
                   and labeled_nodes(r, 'Show notifications'), 'Incoming requests system channel')


def channel_importance():
    dump = adb('shell', 'dumpsys', 'notification', '--package', PACKAGE)
    channel_ids = {CHANNEL, 'receiving_service', 'transfer_results', 'transfers'}
    values = {k: int(v) for k, v in re.findall(r"NotificationChannel\{mId='([^']+)'[^\n}]*?mImportance=(\d+)", dump)
              if k in channel_ids}
    require(values.keys() == channel_ids, 'Missing Android notification channel state')
    return values


def notification_action():
    title = f'Sharing from {PEER}'
    def actions(root):
        return [n for n in root.iter('node') if any(t.lower() == 'accept' for t in labels(n))]

    root = wait_ui(lambda r: labeled_nodes(r, title) and
                   any(n.get('package') == 'com.android.systemui' for n in r.iter('node')), 'system offer card')
    if not actions(root):
        # Expand this offer's notification, not a neighboring service/OS notification.
        parents = {child: parent for parent in root.iter() for child in parent}
        container = labeled_nodes(root, title)[0]
        while container is not root and not nodes(container, 'expand_button'):
            container = parents[container]
        require(container is not root, 'Could not locate offer expansion control')
        click(nodes(container, 'expand_button')[0])
    root = wait_ui(lambda r: labeled_nodes(r, title) and len(actions(r)) == 1, 'system offer Accept action')
    return actions(root)[0]


def allowed_case(peer, work, evidence):
    choose_permission(evidence, True)
    home()
    adb('shell', 'input', 'keyevent', 'KEYCODE_SLEEP')
    wait_for(lambda: re.search(r'mWakefulness=(?:Asleep|Dozing)', adb('shell', 'dumpsys', 'power')), 'screen asleep')
    # Limit the emulator's network (kbit/s), not Vela, to give dumpsys a genuine
    # in-flight interval. The transfer remains small even on a public relay.
    adb('emu', 'network', 'speed', '8192:8192')
    fixture = begin_file(peer, work, 'manual-notification', 16 * 1024 * 1024)
    wait_for(notification, 'incoming notification while device asleep')
    adb('shell', 'input', 'keyevent', 'KEYCODE_WAKEUP')
    adb('shell', 'wm', 'dismiss-keyguard')
    adb('shell', 'cmd', 'statusbar', 'expand-notifications')
    action = notification_action()
    evidence.png('incoming-shade-action')
    click(action)
    peer.event('receiving')  # Confirmed bytes, not just an outstanding offer.
    held = wake_lock()
    require(not select.select([peer.process.stdout], [], [], 0)[0], 'Receive ended before wake lock sample')
    evidence.fact('wake_lock_during_confirmed_receive', held)
    verify_file(peer, fixture, evidence)
    adb('shell', 'cmd', 'statusbar', 'collapse')
    before = channel_importance()
    require(all(v > 0 for v in before.values()), 'Unexpected pre-block channel state')
    adb('shell', 'am', 'start', '-W', '-a', 'android.settings.CHANNEL_NOTIFICATION_SETTINGS',
        '--es', 'android.provider.extra.APP_PACKAGE', PACKAGE,
        '--es', 'android.provider.extra.CHANNEL_ID', CHANNEL)
    tap(channel_settings(), 'Show notifications')
    wait_for(lambda: channel_importance() == {**before, CHANNEL: 0}, 'only incoming channel blocked')
    adb('shell', 'input', 'keyevent', 'BACK')
    resume()
    require(permission(), 'Blocking a channel revoked the app permission')
    click(cta('Open settings'))
    channel_settings()
    require(channel_importance() == {**before, CHANNEL: 0}, 'Recovered channel is no longer blocked')
    evidence.png('recovery-incoming-channel-settings')
    evidence.fact('recovery_landed_in_blocked_incoming_channel', True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ('apk', 'peer', 'evidence'):
        parser.add_argument(arg, type=Path)
    args = parser.parse_args()
    evidence = Evidence(args.evidence)
    require(adb('shell', 'getprop', 'ro.product.cpu.abi') == 'x86_64', 'Requires an x86_64 emulator')
    evidence.fact('android_api', int(adb('shell', 'getprop', 'ro.build.version.sdk')))
    require(evidence.data['android_api'] >= 35, 'Requires Android API 35+')
    try:
        with tempfile.TemporaryDirectory() as work:
            for name, scenario in [('denied', denied_case), ('allowed', allowed_case)]:
                with paired(args.apk, args.peer, evidence, name) as peer:
                    scenario(peer, Path(work), evidence)
    except RuntimeError as error:
        # The lifecycle helper includes visible text on UI timeouts. A failed
        # pairing screen can contain a partial code; keep only the step name.
        raise SystemExit(str(error).split('; last UI labels:', 1)[0]) from None
