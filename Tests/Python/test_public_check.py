from pathlib import Path
import runpy
import unittest

findings = runpy.run_path(Path(__file__).resolve().parents[2] / 'scripts/check-public.py')['findings']


class PublicCheckTests(unittest.TestCase):
    def test_private_examples(self):
        for example in ('/Users' + '/example/code', 'example' + '@example.invalid',
                        '10.' + '0.0.1', 'fd00' + '::123', 'host.' + 'lan',
                        'TEAM_ID=' + 'A' * 10, 'PrIvAtE-WoRd'):
            self.assertTrue(list(findings(example, ['private-word'])), example)

    def test_examples_and_loopback(self):
        self.assertFalse(list(findings('127.0.0.1 192.0.2.1 example.org', [])))
