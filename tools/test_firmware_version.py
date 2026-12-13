"""Release stamp regressions."""
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from tools import firmware_version


class FirmwareVersionTest(unittest.TestCase):
    def test_removed_source_has_the_same_stamp_in_a_clean_checkout(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            retained = root / 'retained.c'
            removed = root / 'removed.c'
            retained.write_text('int retained;')
            removed.write_text('int retired;')
            with patch.object(firmware_version, 'ROOT', root), patch.object(
                firmware_version, 'input_files', return_value=[removed, retained]
            ) as inputs:
                before_removal = firmware_version.inputs_hash()
                removed.unlink()  # Git's index still lists the deleted path.
                working_tree = firmware_version.inputs_hash()
                inputs.return_value = [retained]  # No such path in a fresh checkout.
                self.assertEqual(working_tree, firmware_version.inputs_hash())
                self.assertNotEqual(working_tree, before_removal)
