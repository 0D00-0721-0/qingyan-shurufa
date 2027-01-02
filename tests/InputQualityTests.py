from collections import Counter
import hashlib
from pathlib import Path
import re
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
import input_quality as quality
import omission_corpus


class InputQualityTests(unittest.TestCase):
    def test_fixed_disjoint_corpora(self):
        old = quality.CORPUS.with_name('input-quality-v1.tsv')
        self.assertEqual(hashlib.sha256(old.read_bytes()).hexdigest(),
                         '06aa2da881f250729e3aff67a96305adc046a587bce14188f5e3b4fc59920144')
        self.assertEqual(hashlib.sha256(quality.CORPUS.read_bytes()).hexdigest(),
                         '9d1f518fe92fb63f668b075c62b3c6c9aa872df523ba1a41d15143a2b884fd8b')
        self.assertLessEqual(quality.CORPUS.stat().st_size, 1048576)
        used = {row.split('\t')[1] for row in old.read_text(encoding='utf-8').splitlines()[1:]}
        targets = set()
        for group, code, target in quality.cases():
            self.assertRegex(code, '^[a-z]{1,128}$')
            self.assertNotIn(code, used)
            used.add(code)
            self.assertNotIn((group, target), targets)
            targets.add((group, target))
            if group == 'mixed':
                parts = re.findall('[a-zA-Z]+', target)
                self.assertEqual(len(parts), 1)
                self.assertIn(parts[0].lower(), code)
                self.assertRegex(target, '[一-鿿]')
            else:
                self.assertRegex(target, '^[一-鿿]+$')
            if group == 'sentence':
                self.assertGreaterEqual(len(target), 9)

    def test_distribution_and_single_edit_pairs(self):
        indices = quality.buckets(quality.cases())
        self.assertEqual({key: len(values) for key, values in indices.items()}, {
            'common': 1000, 'term': 1000, 'sentence': 1000, 'mixed': 1000, 'typo': 1000,
            'mixed/prefix': 700, 'mixed/suffix': 200, 'mixed/middle': 100,
            'typo/transpose': 400, 'typo/repeat': 300, 'typo/omission': 150, 'typo/neighbor': 150,
        })
        for invalid in ['nihao', 'nihaooo', 'ninhao', 'nihzo', 'hao']:
            with self.assertRaises(ValueError):
                quality.typo_kind('nihao', invalid)

    def test_supplementary_omissions(self):
        rows = quality.cases()
        typo_targets = [text for group, _, text in rows if group == 'typo']
        original = {typo_targets[i] for i in quality.buckets(rows)['typo/omission']}
        used = {code for _, code, _ in rows}
        for suffix in ('v1', 'transfer'):
            path = quality.CORPUS.with_name(f'input-quality-{suffix}.tsv')
            used.update(row.split('\t')[1] for row in path.read_text(encoding='utf-8').splitlines()[1:])
        samples = list(omission_corpus.samples())
        self.assertEqual(len(samples), 1850)
        self.assertEqual(sum(group == 'common' for group, *_ in samples), 850)
        digest = hashlib.sha256(b'group\tinput\texpected\n')
        for _, clean, typed, text in samples:
            self.assertNotIn(text, original)
            self.assertNotIn(typed, used)
            used.add(typed)
            self.assertEqual(quality.typo_kind(clean, typed), 'omission')
            digest.update(f'typo\t{typed}\t{text}\n'.encode())
        self.assertEqual(digest.hexdigest(), 'd3ecb01da74a7efff2488640a4657a756d938a5a2cdc683c5f01d19fbd77eca7')

    def test_transfer_examples_do_not_repeat_the_main_corpus(self):
        path = quality.CORPUS.with_name('input-quality-transfer.tsv')
        self.assertEqual(hashlib.sha256(path.read_bytes()).hexdigest(),
                         '72334b6cbdfe84711709267b91bff0b09bc61b9cc05c99cdead17047ff2fc7de')
        used = {code for _, code, _ in quality.cases()}
        rows = [line.split('\t') for line in path.read_text(encoding='utf-8').splitlines()[1:]]
        names = set()
        for group, code, target in rows:
            self.assertRegex(code, '^[a-z]{1,128}$')
            self.assertNotIn(code, used)
            used.add(code)
            if group == 'mixed':
                names.add(re.search('[a-zA-Z]+', target)[0])
        self.assertEqual(len(names), 40)
        for group, _, target in quality.cases():
            if group == 'mixed':
                self.assertNotIn(re.search('[a-zA-Z]+', target)[0], names)
        indices = quality.buckets(rows)
        self.assertEqual(len(rows), 100)
        for error in ('transpose', 'repeat', 'omission', 'neighbor'):
            self.assertEqual(len(indices['typo/' + error]), 5)

    def test_chinese_sentence_and_correction_cases(self):
        path = quality.CORPUS.with_name('input-quality-chinese.tsv')
        self.assertEqual(hashlib.sha256(path.read_bytes()).hexdigest(),
                         '8481edb0405bdd72e884e576a2af642e8ed321e306517b8e0969961318b983c7')
        used = {typed for _, _, typed, _ in omission_corpus.samples()}
        for suffix in ('v1', 'v2', 'transfer'):
            other = quality.CORPUS.with_name(f'input-quality-{suffix}.tsv')
            used.update(row.split('\t')[1] for row in other.read_text(encoding='utf-8').splitlines()[1:])
        lines = path.read_text(encoding='utf-8').splitlines()
        self.assertEqual(lines[0], 'group\tinput\texpected')
        rows = [line.split('\t') for line in lines[1:]]
        self.assertEqual(Counter(group for group, _, _ in rows),
                         {'common': 50, 'sentence': 80, 'term': 80, 'typo': 80})
        clean = {text: code for group, code, text in rows if group == 'term'}
        self.assertEqual(len(clean), 80)
        edits = Counter()
        for group, code, text in rows:
            self.assertRegex(code, '^[a-z]{1,128}$')
            self.assertRegex(text, '^[一-鿿]+$')
            self.assertNotIn(code, used)
            used.add(code)
            if group == 'typo':
                edits[quality.typo_kind(clean.pop(text), code)] += 1
        self.assertEqual(edits, {'transpose': 20, 'repeat': 20, 'omission': 20, 'neighbor': 20})

    def test_new_sentences_have_distinct_inputs_and_targets(self):
        path = quality.CORPUS.with_name('input-quality-sentences.tsv')
        self.assertEqual(hashlib.sha256(path.read_bytes()).hexdigest(),
                         '4c71b28bc5bb34d6d899087a5c3fe05c24048d1b19fcc885b8544b9f44d1815d')
        codes = {typed for _, _, typed, _ in omission_corpus.samples()}
        targets = set()
        for suffix in ('v1', 'v2', 'transfer', 'chinese'):
            other = quality.CORPUS.with_name(f'input-quality-{suffix}.tsv')
            for line in other.read_text(encoding='utf-8').splitlines()[1:]:
                _, code, text = line.split('\t')
                codes.add(code)
                targets.add(text)
        lines = path.read_text(encoding='utf-8').splitlines()
        self.assertEqual(lines[0], 'group\tinput\texpected')
        self.assertEqual(len(lines) - 1, 100)
        for line in lines[1:]:
            group, code, text = line.split('\t')
            self.assertEqual(group, 'sentence')
            self.assertRegex(code, '^[a-z]{1,128}$')
            self.assertRegex(text, '^[一-鿿]+$')
            self.assertNotIn(code, codes)
            self.assertNotIn(text, targets)
            codes.add(code)
            targets.add(text)

    def test_invalid_reports_are_rejected(self):
        report = {'dataIsolated': True, 'quality': {
            'count': 5000, 'corpusSHA256': hashlib.sha256(quality.CORPUS.read_bytes()).hexdigest(),
            'metric': 'exact-whole-commit', 'learningEnabled': False,
            'groups': {name: {'count': 1000, 'top1': 1, 'top5': 2, 'ranks': [1, 2] + [0] * 998}
                       for name in ['common', 'term', 'sentence', 'mixed', 'typo']}}}
        self.assertEqual(quality.ranks(report)['term'][:2], [1, 2])
        for key, value in [('corpusSHA256', 'wrong'), ('learningEnabled', True), ('metric', 'partial')]:
            with self.assertRaises(ValueError):
                quality.ranks({'dataIsolated': True, 'quality': dict(report['quality'], **{key: value})})
        report['quality']['groups']['mixed']['top1'] = 2
        with self.assertRaises(ValueError):
            quality.ranks(report)


if __name__ == '__main__':
    unittest.main()
