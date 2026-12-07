"""Verify unsigned IPA sideloading readiness (AltStore, SideStore, Sideloadly, LiveContainer)."""
from __future__ import annotations

from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
CAN_SIGN = sys.platform == 'darwin' and bool(shutil.which('codesign')) and bool(shutil.which('cc'))


class SideloadPackagingTests(unittest.TestCase):
    def test_project_exposes_documents_for_files_app(self):
        project = (ROOT / 'dm/ios/project.yml').read_text()
        self.assertIn('UIFileSharingEnabled: true', project)
        self.assertIn('LSSupportsOpeningDocumentsInPlace: true', project)

    def test_cloud_save_handles_free_apple_id_without_crashing(self):
        source = (ROOT / 'dm/ios/Sources/DmCloudSave.m').read_text()
        self.assertIn('@try {', source)
        self.assertIn('[CKContainer containerWithIdentifier:', source)
        self.assertIn('if (!self.container || !self.database)', source)

    def test_build_ipa_embeds_memory_entitlement_and_excludes_signatures(self):
        script = (ROOT / 'dm/ios/tools/build_ipa.sh').read_text()
        self.assertIn('com.apple.developer.kernel.increased-memory-limit', script)
        self.assertIn('codesign --force --sign - --entitlements', script)
        self.assertIn('--skip $P/_CodeSignature', script)
        self.assertIn('--skip $P/embedded.mobileprovision', script)

    @unittest.skipUnless(CAN_SIGN, 'needs macOS codesign and a C compiler')
    def test_adhoc_macho_signing_preserves_memory_entitlement_without_bundle_signature(self):
        with tempfile.TemporaryDirectory(prefix='odyssey-sideload-test-') as temp:
            root = Path(temp)
            app = root / 'DmIOS.app'
            app.mkdir()
            src = root / 'main.c'
            exe = app / 'DmIOS'
            ent = root / 'DmIOS.entitlements'
            src.write_text('int main(void) { return 0; }\n')
            subprocess.run(['cc', '-o', str(exe), str(src)], check=True)
            ent.write_bytes(plistlib.dumps({'com.apple.developer.kernel.increased-memory-limit': True}))
            subprocess.run(['codesign', '--force', '--sign', '-', '--entitlements', str(ent), str(exe)], check=True)
            self.assertFalse((app / '_CodeSignature').exists())
            shown = subprocess.check_output(['codesign', '-d', '--entitlements', ':-', str(exe)], stderr=subprocess.DEVNULL)
            parsed = plistlib.loads(shown)
            self.assertEqual(parsed, {'com.apple.developer.kernel.increased-memory-limit': True})


if __name__ == '__main__':
    unittest.main()
