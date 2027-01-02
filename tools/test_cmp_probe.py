#!/usr/bin/env python3
"""Regression tests for tools/cmp-probe.py. Run: python3 -m unittest discover -s tools -p 'test_*.py'"""
import pathlib, subprocess, sys, tempfile, unittest

TOOL = pathlib.Path(__file__).with_name('cmp-probe.py')

class CmpProbe(unittest.TestCase):
    def run_tool(self, a, b, *args):
        with tempfile.TemporaryDirectory() as d:
            pa, pb = pathlib.Path(d, 'a.log'), pathlib.Path(d, 'b.log')
            pa.write_text(a); pb.write_text(b)
            r = subprocess.run([sys.executable, str(TOOL), str(pa), str(pb), *args],
                               capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout

    def test_default_limit_shows_more_than_one_differing_cycle(self):
        a = ''.join(f'[{i}] P rn=1,2\n' for i in (1, 2, 3))
        b = ''.join(f'[{i}] P rn=1,9\n' for i in (1, 2, 3))
        out = self.run_tool(a, b)
        self.assertEqual(out.count('rn.r_rd: 2 vs 9'), 3)

    def test_group_only_in_one_log_is_a_difference(self):
        out = self.run_tool('[1] P rn=1,2\n', '[1] P rn=1,2 rob=7,8\n')
        self.assertIn('rob: only in the second log', out)
        self.assertNotIn('IDENTICAL', out)
        out = self.run_tool('[1] P rn=1,2 rob=7,8\n', '[1] P rn=1,2\n')
        self.assertIn('rob: only in the first log', out)

    def test_extra_field_is_a_difference(self):
        out = self.run_tool('[1] P rn=1,2\n', '[1] P rn=1,2,3\n')
        self.assertIn('rn.r_rs1: <missing> vs 3', out)
        self.assertNotIn('IDENTICAL', out)

    def test_unknown_group_reports_instead_of_crashing(self):
        out = self.run_tool('[1] P new=1\n', '[1] P new=2\n')
        self.assertIn('new[0]: 1 vs 2', out)

    def test_identical_logs_still_report_identical(self):
        log = '[1] P rn=01,002 rob=0,0\n[2] P rn=1,2 rob=0,0\n'
        self.assertIn('IDENTICAL over 2 cycles', self.run_tool(log, log))

if __name__ == '__main__':
    unittest.main()
