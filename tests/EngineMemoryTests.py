import json
from pathlib import Path
import subprocess
import unittest


class EngineMemoryTests(unittest.TestCase):
    binary = Path(__file__).resolve().parents[1] / 'build/QingType.app/Contents/MacOS/QingType'

    @classmethod
    def setUpClass(cls):
        result = subprocess.run([str(cls.binary), '--engine-stress-test', '100', '--minimum-seconds', '0.3'],
                                capture_output=True, text=True, timeout=90, check=True)
        cls.report = json.loads(result.stdout[result.stdout.index('{'):])

    def test_records_elapsed_time_and_memory_series(self):
        r = self.report
        self.assertEqual(r['formatVersion'], 2)
        self.assertGreaterEqual(r['elapsedSeconds'], 0.3)
        self.assertGreaterEqual(len(r['memorySamples']), 2)
        self.assertGreater(r['memorySamples'][-1]['elapsedSeconds'], r['memorySamples'][0]['elapsedSeconds'])
        self.assertTrue(all(s['residentKB'] > 0 for s in r['memorySamples']))
        self.assertEqual(r['finalResidentKB'], r['memorySamples'][-1]['residentKB'])
        self.assertLess(r['finalResidentKB'] - r['warmResidentKB'], 64 * 1024)

    def test_workload_is_isolated_and_checks_commit_edit_and_cancel(self):
        r = self.report
        self.assertTrue(r['dataIsolated'])
        self.assertFalse(r['hostKeyboardEvents'])
        self.assertFalse(r['optionalModelLoaded'])
        self.assertFalse(r['realApplicationInputVerified'])
        for key in ['verifiedCommits', 'editedCompositions', 'cancelledCompositions']:
            self.assertGreater(r[key], 0)

    def test_latency_and_memory_recording_are_bounded(self):
        self.assertLessEqual(self.report['latencySampleCount'], 8192)
        self.assertLessEqual(len(self.report['memorySamples']), 1024)
        self.assertGreater(self.report['averageEngineAndLayoutMS'], 0)

    def test_offscreen_key_timings_and_session_recreation(self):
        r = self.report
        latency = r['offscreenLatency']
        self.assertEqual(r['workloadVersion'], 3)
        # Include the 100 warm-up cycles. Rebuilding every visible button
        # for each key would exceed this budget by more than an order of magnitude.
        self.assertGreater(r['candidateButtonsCreated'], 0)
        self.assertLess(r['candidateButtonsCreated'], 64 + 4 * (r['cycles'] + 100))
        self.assertEqual(latency['backspace']['count'], r['editedCompositions'] * 3)
        self.assertGreaterEqual(latency['sessionRestart']['count'], 2)
        for name in ['typing', 'longTyping', 'backspace', 'sessionRestart']:
            sample = latency[name]
            self.assertLessEqual(sample['sampleCount'], 8192)
            self.assertGreater(sample['p50MS'], 0)
            self.assertLessEqual(sample['p50MS'], sample['p95MS'])
            self.assertLessEqual(sample['p95MS'], sample['p99MS'])

    def test_invalid_duration_is_rejected(self):
        for duration in ['-1', 'nan', 'inf', '601', 'bad']:
            with self.subTest(duration=duration):
                result = subprocess.run([str(self.binary), '--engine-stress-test', '100', '--minimum-seconds', duration],
                                        capture_output=True, text=True, timeout=10)
                self.assertNotEqual(result.returncode, 0)


if __name__ == '__main__':
    unittest.main()
