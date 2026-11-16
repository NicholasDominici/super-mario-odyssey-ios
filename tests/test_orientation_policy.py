"""Orientation and scene contract for the picture-above-controls split (nxnative e2fadf22)."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]


class OrientationPolicyTests(unittest.TestCase):
    def test_phone_landscape_ipad_all_and_resizable(self):
        """The same keys as the iPhone Duo build that splits: no full-screen requirement."""
        source = (ROOT / 'dm/ios/project.yml').read_text()
        landscape = {'UIInterfaceOrientationLandscapeLeft', 'UIInterfaceOrientationLandscapeRight'}
        everything = landscape | {'UIInterfaceOrientationPortrait', 'UIInterfaceOrientationPortraitUpsideDown'}
        for key, expected in (('UISupportedInterfaceOrientations', landscape),
                              ('UISupportedInterfaceOrientations~ipad', everything)):
            with self.subTest(key=key):
                match = re.search(r'^        ' + re.escape(key) + r':\n((?:          - .*\n)+)', source, re.MULTILINE)
                self.assertIsNotNone(match, f'Missing orientation array: {key}')
                self.assertEqual(set(re.findall(r'- (\w+)', match[1])), expected)
        self.assertIsNone(re.search(r'^ *UIRequiresFullScreen:', source, re.MULTILINE))
        self.assertIn('UILaunchScreen: {}', source)
        self.assertNotIn('UILaunchStoryboardName', source)

    def test_root_controller_allows_the_split(self):
        frontend = (ROOT / 'dm/ios/Sources/front_ios.m').read_text()
        self.assertIn('supportedInterfaceOrientations { return UIInterfaceOrientationMaskAll; }', frontend)
        self.assertNotIn('UIInterfaceOrientationMaskLandscape', frontend)
        self.assertIn('UIHingeInteraction', frontend)
        self.assertIn('UIViewReservedRegionKind.divisionRegionKind', frontend)
        self.assertIn('dm_gamepad_arrange(self.pad,layout)', frontend)


if __name__ == '__main__':
    unittest.main()
