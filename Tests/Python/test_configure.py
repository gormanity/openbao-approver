import json
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class EndpointTests(unittest.TestCase):
    def test_config(self):
        example = json.loads((ROOT / 'endpoint.example.json').read_text())
        with tempfile.TemporaryDirectory() as folder:
            config = Path(folder) / 'example.json'
            for update in [{}, {'port': True}, {'port': 0}, {'address': 'name.example'},
                           {'hostname': 'https://example.org'}, {'username': '../admin'},
                           {'readerUsername': 'approver'}, {'readerUsername': '../admin'}, {'token': 'sensitive-sentinel'}]:
                config.write_text(json.dumps(dict(example, **update)))
                result = subprocess.run(['/usr/bin/python3', '-I', ROOT / 'scripts/configure.py', config],
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode == 0, not update)
                self.assertNotIn('sensitive-sentinel', result.stdout + result.stderr)
                if not update:
                    self.assertEqual(json.loads(result.stdout), example)
