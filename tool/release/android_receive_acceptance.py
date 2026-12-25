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


def observe_lock(evidence, name, expected):
    held = wake_lock()
    evidence.fact(name, held)
    require(held == expected, f'Unexpected receiving wake lock: {name}')


def sleep_screen():
    adb('shell', 'input', 'keyevent', 'KEYCODE_SLEEP')
    wait_for(lambda: re.search(r'mWakefulness=(?:Asleep|Dozing)', adb('shell', 'dumpsys', 'power')), 'screen asleep')


def wake_screen():
    adb('shell', 'input', 'keyevent', 'KEYCODE_WAKEUP')
    adb('shell', 'wm', 'dismiss-keyguard')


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
        observe_lock(evidence, 'wake_lock_background_no_peer', False)
        sleep_screen()
        observe_lock(evidence, 'wake_lock_locked_no_peer', False)
        wake_screen()
        launch()
    with tempfile.TemporaryDirectory() as delivery, subprocess.Popen(
            [exe, delivery], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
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


def begin_file(peer, work, name, size, *, queue=False):
    path = work / (name + '.bin')
    block = hashlib.shake_256(name.encode()).digest(64 * 1024)
    with path.open('wb') as stream:
        for _ in range(size // len(block)):
            stream.write(block)
    remote = '/sdcard/Download/' + path.name
    require(adb('shell', 'ls', remote, check=False) != remote, 'Stale destination file')
    peer.command(f'queue:{path}' if queue else path)
    return path, remote


def verify_file(peer, fixture, evidence):
    path, remote = fixture
    peer.sent()
    with path.open('rb') as stream:
        digest = hashlib.file_digest(stream, 'sha256').hexdigest()
    wait_for(lambda: adb('shell', 'sha256sum', remote, check=False).split()[:1] == [digest],
             'published Downloads file matching sender SHA-256')
    evidence.fact(path.stem, {'verified_bytes': path.stat().st_size, 'sha256': digest})


def open_settings():
    root = wait_ui(lambda r: labeled_nodes(r, 'Settings') or labeled_nodes(r, 'Show menu'), 'home toolbar')
    if not labeled_nodes(root, 'Settings'):
        tap(root, 'Show menu')
        root = label('Settings')
    tap(root, 'Settings')
    return label('General')


def settings_row(root, title, page='Settings'):
    for _ in range(6):
        if labeled_nodes(root, title):
            return root
        scroll = next(n for n in root.iter('node') if n.get('scrollable') == 'true')
        x, y, right, bottom = bounds(scroll)
        mid = (x + right) // 2
        adb('shell', 'input', 'swipe', mid, y + (bottom-y)*4//5, mid, y + (bottom-y)//5, 400)
        root = label(page)
    raise RuntimeError(f'Settings row not found: {title}')


def enable_auto():
    root = settings_row(open_settings(), 'Auto accept')
    switch = next(n for n in labeled_nodes(root, 'Auto accept') if n.get('checkable') == 'true')
    require(switch.get('checked') == 'false', 'Auto accept already enabled')
    click(switch)
    wait_ui(lambda r: any(n.get('checked') == 'true' for n in labeled_nodes(r, 'Auto accept')),
            'Auto accept enabled')
    adb('shell', 'input', 'keyevent', 'BACK')
    wait_ui(lambda r: labeled_nodes(r, 'Devices') and not nodes(r, CTA), 'automatic receive home')


def check_background_page(evidence, current, select_mode=None):
    page = 'Background receiving'
    root = settings_row(open_settings(), page)
    tap(root, page)
    root = wait_ui(lambda r: labeled_nodes(r, 'Service running') and labeled_nodes(r, current),
                   f'running in {current} mode')
    if select_mode:
        tap(root, 'Receiving mode')
        choices = wait_ui(lambda r: labeled_nodes(r, 'Cancel') and labeled_nodes(r, select_mode),
                          'receiving modes')
        tap(choices, select_mode)
        wait_ui(lambda r: not labeled_nodes(r, 'Cancel') and labeled_nodes(r, select_mode)
                and labeled_nodes(r, 'Service running'), f'switched to {select_mode}')
    else:
        root = settings_row(root, 'Not exempt', page)
        evidence.png('default-battery-background-settings')
        settings_row(root, 'Receiving after a restart', page)
    adb('shell', 'input', 'keyevent', 'BACK')
    label('Settings')
    adb('shell', 'input', 'keyevent', 'BACK')
    label('Devices')


def reboot_to_home():
    boot_count = ('shell', 'settings', 'get', 'global', 'boot_count')
    before = adb(*boot_count)
    require(before.isdigit(), 'No system boot counter')
    adb('reboot')
    adb('wait-for-device', timeout=120)
    def booted():
        if adb('shell', 'getprop', 'sys.boot_completed', check=False) != '1':
            return False
        count = adb(*boot_count, check=False)
        return count.isdigit() and int(count) > int(before)
    wait_for(booted, 'emulator reboot', 180)
    wake_screen()
    wait_for(lambda: adb('shell', 'am', 'get-started-user-state', '0') == 'RUNNING_UNLOCKED',
             'first unlock after reboot')
    wait_for(lambda: is_foreground() is False, 'Android launcher after reboot')
    wait_for(lambda: 'isForeground=true' in adb('shell', 'dumpsys', 'activity', 'services',
             f'{PACKAGE}/.ReceivingService'), 'boot receiver starting foreground service')


def native_standby(evidence, label, minimum_wakes):
    def sample():
        state = adb('shell', 'dumpsys', 'activity', 'service', f'{PACKAGE}/.ReceivingService', check=False)
        match = re.search(r'engineReleases=(\d+) offerWakes=(\d+)', state)
        if 'nativeOnly=true engine=false ready=true' not in state or not match:
            return None
        releases, wakes = map(int, match.groups())
        return (releases, wakes) if wakes >= minimum_wakes and releases > wakes else None

    releases, wakes = wait_for(sample, 'native listener without Flutter after ' + label)
    evidence.fact('native_standby_' + label, {'releases': releases, 'offer_wakes': wakes})
    observe_lock(evidence, 'wake_lock_native_only_' + label, False)


def denied_case(peer, work, evidence):
    evidence.png('paired-allow-alerts')
    home()
    observe_lock(evidence, 'wake_lock_background_idle_paired', False)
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
    reboot_to_home()
    native_standby(evidence, 'boot', 0)
    # Like waiting for the phone to show as online on the desktop. The file
    # itself is sent only once, with no input or Activity launch on Android.
    peer.command('wait-until-reachable')
    peer.event('reachable')
    fixture = begin_file(peer, work, 'automatic-after-reboot', 64 * 1024)
    verify_file(peer, fixture, evidence)
    require(is_foreground() is False, 'Vela opened its activity after reboot')
    evidence.fact('saved_after_first_unlock_without_opening_app', True)
    native_standby(evidence, 'delivery', 1)
    resume()
    label('Devices')
    peer.command('wait-until-reachable')
    peer.event('reachable')
    verify_file(peer, begin_file(peer, work, 'automatic-after-reattach', 64 * 1024), evidence)

    adb('shell', 'am', 'force-stop', PACKAGE)
    wait_for(lambda: not adb('shell', 'pidof', PACKAGE, check=False), 'offline receiver')
    path, remote = begin_file(peer, work, 'offline-delivery', 2 * 1024 * 1024, queue=True)
    peer.event('queued')
    require(adb('shell', 'ls', remote, check=False) != remote, 'Published file while offline')
    # Keep the expected bytes for the hash check but remove the original path.
    moved = path.rename(path.with_suffix('.original'))
    resume()
    verify_file(peer, (moved, remote), evidence)
    names = adb('shell', 'ls', '-1', '/sdcard/Download').splitlines()
    require([n for n in names if n.startswith(path.stem)] == [path.name], 'Duplicate offline delivery')
    evidence.fact('queued_once_delivered_after_restart_without_source', True)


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
    check_background_page(evidence, 'Balanced')
    observe_lock(evidence, 'wake_lock_foreground_idle_paired', False)
    home()
    sleep_screen()
    observe_lock(evidence, 'wake_lock_locked_balanced', False)
    # Limit the emulator's network (kbit/s), not Vela, to give dumpsys a genuine
    # in-flight interval. The transfer remains small even on a public relay.
    adb('emu', 'network', 'speed', '8192:8192')
    fixture = begin_file(peer, work, 'manual-notification', 16 * 1024 * 1024)
    wait_for(notification, 'incoming notification while device asleep')
    observe_lock(evidence, 'wake_lock_pending_balanced_offer', False)
    wake_screen()
    adb('shell', 'cmd', 'statusbar', 'expand-notifications')
    action = notification_action()
    evidence.png('incoming-shade-action')
    click(action)
    peer.event('receiving')  # Confirmed bytes, not just an outstanding offer.
    held = wake_lock()
    require(not select.select([peer.process.stdout], [], [], 0)[0], 'Receive ended before wake lock sample')
    evidence.fact('wake_lock_during_confirmed_receive', held)
    require(held, 'No wake lock during the accepted receive')
    verify_file(peer, fixture, evidence)
    wait_for(lambda: not wake_lock(), 'wake lock release after saving', 10)
    observe_lock(evidence, 'wake_lock_after_save', False)
    adb('shell', 'cmd', 'statusbar', 'collapse')
    resume()
    check_background_page(evidence, 'Balanced', 'Continuous')
    home()
    sleep_screen()
    wait_for(wake_lock, 'continuous mode keeping the paired listener awake', 10)
    observe_lock(evidence, 'wake_lock_locked_continuous', True)
    wake_screen()
    wait_for(lambda: not wake_lock(), 'continuous mode releasing the lock on wake', 10)
    resume()
    check_background_page(evidence, 'Continuous', 'Battery saver')
    home()
    sleep_screen()
    observe_lock(evidence, 'wake_lock_locked_saver', False)
    wake_screen()
    peer.command('wait-until-reachable')
    peer.event('reachable')
    fixture = begin_file(peer, work, 'saver-in-flight', 8 * 1024 * 1024)
    wait_for(notification, 'incoming notification after waking in saver mode')
    adb('shell', 'cmd', 'statusbar', 'expand-notifications')
    click(notification_action())
    peer.event('receiving')
    sleep_screen()
    observe_lock(evidence, 'wake_lock_locked_receiving_saver', True)
    require(not select.select([peer.process.stdout], [], [], 0)[0], 'Saver transfer ended before sample')
    verify_file(peer, fixture, evidence)
    wait_for(lambda: not wake_lock(), 'saver mode releasing the lock after saving', 10)
    observe_lock(evidence, 'wake_lock_locked_after_save_saver', False)
    wake_screen()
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
