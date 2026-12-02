import unittest
import xml.etree.ElementTree as ET

from android_emulator_smoke import device_code, destroyed_activities, ready, tap_position


class AndroidEmulatorSmokeTests(unittest.TestCase):
    def test_home_is_ready_only_when_device_code_is_available(self):
        tree = ET.fromstring('''<hierarchy>
          <node text="Connect your devices"/>
          <node content-desc="Device code" clickable="true" enabled="true" bounds="[20,40][100,80]"/>
          <node text="Device code" clickable="false" enabled="true" bounds="[30,48][70,72]"/>
        </hierarchy>''')
        self.assertTrue(ready(tree))
        self.assertEqual(tap_position(tree, 'Device code'), (60, 60))
        self.assertFalse(ready(ET.fromstring('<hierarchy><node text="Connect your devices"/></hierarchy>')))
        disabled = ET.fromstring('<node text="Device code" enabled="false" bounds="[0,0][20,20]"/>')
        with self.assertRaisesRegex(ValueError, 'No enabled UI target'):
            tap_position(disabled, 'Device code')

    def test_identity_requires_one_complete_device_code(self):
        expected = 'ab' * 32
        tree = ET.fromstring(f'<hierarchy><node content-desc="Device code&#10;{expected}"/></hierarchy>')
        self.assertEqual(device_code(tree), expected)
        wrapped = ET.fromstring(f'<node text="{expected[:16]}&#10;{expected[16:]}"/>')
        self.assertEqual(device_code(wrapped), expected)
        ambiguous = ET.fromstring(f'<hierarchy><node text="{expected}"/><node text="{"cd" * 32}"/></hierarchy>')
        self.assertIsNone(device_code(ambiguous))
        self.assertIsNone(device_code(ET.fromstring('<node text="deadbeef"/>')))

    def test_destroy_count_excludes_other_activities(self):
        events = '''12-01 I wm_on_destroy_called: [1,com.example.vela.MainActivity,performDestroy,0]
        12-01 I wm_on_destroy_called: [2,com.android.launcher3.Launcher,performDestroy,0]
        12-01 I wm_on_destroy_called: [3,com.example.vela/.MainActivity,performDestroy,0]'''
        self.assertEqual(destroyed_activities(events), 2)


if __name__ == '__main__':
    unittest.main()
