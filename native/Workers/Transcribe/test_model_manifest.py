import copy
import hashlib
import tempfile
import unittest
from pathlib import Path
from worker import LOCK, model_issues

class ModelManifestTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.models = Path(self.temp.name)
        files = []
        for name in ['whisper/config.json', 'whisper/weights.npz', 'silero_vad.onnx']:
            target = self.models/name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(name.encode())
            files.append({'path': name, 'bytes': target.stat().st_size, 'sha256': hashlib.sha256(target.read_bytes()).hexdigest()})
        self.manifest = {'schemaVersion': 1, 'whisperRevision': LOCK['whisper']['revision'], 'vadRevision': LOCK['vad']['revision'], 'files': files}

    def test_fixed_files_pass_and_missing_weight_is_named(self):
        self.assertEqual(model_issues(self.models, self.manifest, True), [])
        (self.models/'whisper/weights.npz').unlink()
        self.assertIn({'path': 'whisper/weights.npz', 'reason': 'file_missing'}, model_issues(self.models, self.manifest, True))

    def test_three_duplicate_entries_cannot_replace_required_weights(self):
        manifest = copy.deepcopy(self.manifest)
        manifest['files'] = [manifest['files'][0]] * 3
        self.assertTrue(model_issues(self.models, manifest, True))
        for invalid in [None, [], {}, {'files': 'wrong'}]:
            self.assertTrue(model_issues(self.models, invalid, True))

    def test_modified_bytes_and_revision_fail(self):
        target = self.models/'whisper/weights.npz'
        target.write_bytes(b'X' * target.stat().st_size)
        self.assertIn({'path': 'whisper/weights.npz', 'reason': 'sha256_mismatch'}, model_issues(self.models, self.manifest, True))
        self.manifest['whisperRevision'] = 'other'
        self.assertTrue(any(item['reason'] == 'revision_mismatch' for item in model_issues(self.models, self.manifest)))

    def test_external_symlink_is_not_read_as_a_registered_model(self):
        target = self.models/'whisper/weights.npz'
        target.unlink()
        target.symlink_to(self.models.parent/'not-a-model')
        self.assertIn({'path': 'whisper/weights.npz', 'reason': 'outside_model_directory'}, model_issues(self.models, self.manifest, True))

if __name__ == '__main__':
    unittest.main()
