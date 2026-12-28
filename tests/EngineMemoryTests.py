import hashlib
import json
import os
from pathlib import Path
import subprocess
import unittest


class EngineMemoryTests(unittest.TestCase):
    binary = Path(__file__).resolve().parents[1] / 'build/QingType.app/Contents/MacOS/QingType'

    @classmethod
    def setUpClass(cls):
        cls.corpus = Path(__file__).parent / 'fixtures/input-quality-v1.tsv'
        result = subprocess.run([str(cls.binary), '--engine-stress-test', '100', '--minimum-seconds', '0.3',
                                 '--separate-deploy', '--quality-corpus', str(cls.corpus)],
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

    def test_separate_deployment_and_physical_memory(self):
        r = self.report
        self.assertEqual(r['profile'], 'basic')
        self.assertEqual(r['schema'], 'luna_pinyin_simp')
        self.assertTrue(r['separateDeploy'])
        self.assertNotIn('modelSHA256', r)
        self.assertEqual(set(r['memoryStages']), {'start', 'afterDeploy', 'session', 'presenter'})
        for point in list(r['memoryStages'].values()) + r['memorySamples']:
            for key in ['residentKB', 'footprintKB', 'processPeakResidentKB', 'processPeakFootprintKB']:
                self.assertGreater(point[key], 0)
        self.assertGreater(r['maximumWallGapSeconds'], 0)

    def test_quality_fixture_scores_exact_commits_without_learning(self):
        scores = self.report['quality']
        self.assertEqual(scores['corpusSHA256'], hashlib.sha256(self.corpus.read_bytes()).hexdigest())
        self.assertEqual(scores['metric'], 'exact-whole-commit')
        self.assertFalse(scores['learningEnabled'])
        self.assertEqual(scores['count'], 50)
        self.assertEqual(set(scores['groups']), {'common', 'sentence', 'term', 'mixed', 'typo'})
        self.assertEqual(scores['groups']['common']['ranks'][0], 1)  # nihao
        for group in scores['groups'].values():
            ranks = group['ranks']
            self.assertEqual(len(ranks), 10)
            self.assertEqual(len(ranks), group['count'])
            self.assertTrue(all(0 <= rank <= 5 for rank in ranks))
            self.assertEqual(group['top1'], ranks.count(1))
            self.assertEqual(group['top5'], len(ranks) - ranks.count(0))

    def test_missing_optional_assets_never_fall_back_to_basic(self):
        env = {k: v for k, v in os.environ.items() if not k.startswith('QINGTYPE_RIME_ICE_TEST_')}
        for profile in ['ice', 'ice-model', 'unknown']:
            with self.subTest(profile=profile):
                result = subprocess.run([str(self.binary), '--engine-stress-test', '100', '--profile', profile],
                                        env=env, capture_output=True, text=True, timeout=10)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn('org.qingtype.engine-stress', result.stdout)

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
        for duration in ['-1', 'nan', 'inf', '86401', 'bad']:
            with self.subTest(duration=duration):
                result = subprocess.run([str(self.binary), '--engine-stress-test', '100', '--minimum-seconds', duration],
                                        capture_output=True, text=True, timeout=10)
                self.assertNotEqual(result.returncode, 0)


if __name__ == '__main__':
    unittest.main()
