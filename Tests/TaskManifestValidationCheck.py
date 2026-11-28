#!/usr/bin/env python3
import copy
import json
from pathlib import Path
import subprocess
import tempfile

checker = Path(__file__).with_name('validate-task-manifest.py')
base_task = dict(id='T001', phase='P1', status='done', depends_on=[], completed_at='2026-11-04', validation_evidence=['fixture'])
base = dict(status='done', phases=[dict(id='P1')], execution_contract=dict(status_values=['not_started', 'in_progress', 'blocked', 'done']), tasks=[base_task])
with tempfile.TemporaryDirectory(prefix='omn-manifest-') as directory:
    path = Path(directory) / 'manifest.json'
    def check(data, expected, *options):
        path.write_text(json.dumps(data), encoding='utf-8')
        result = subprocess.run([str(checker), '--manifest', str(path), *options], capture_output=True, text=True)
        assert (result.returncode == 0) == expected, result.stdout + result.stderr
    check(base, True, '--completion')
    missing = copy.deepcopy(base); missing['tasks'][0]['depends_on'] = ['T999']
    check(missing, False)
    cycle = copy.deepcopy(base); cycle['tasks'][0]['depends_on'] = ['T001']
    check(cycle, False)
    evidence = copy.deepcopy(base); evidence['tasks'][0]['validation_evidence'] = []
    check(evidence, False)
    empty = copy.deepcopy(base); empty['tasks'] = []
    check(empty, False, '--completion')
    unresolved = copy.deepcopy(base); unresolved['tasks'][0]['blockers'] = ['still open']
    check(unresolved, False, '--completion')
    bad_status = copy.deepcopy(base); bad_status['status'] = 'finished'
    check(bad_status, False)
    malformed = copy.deepcopy(base); malformed['tasks'][0]['depends_on'] = None
    check(malformed, False)
    blocked = copy.deepcopy(base); blocked['status'] = 'in_progress'; blocked['tasks'][0].update(status='blocked', completed_at=None, blockers=['fixture'])
    check(blocked, True)
    check(blocked, False, '--completion')
print('Task manifest validator checks passed')
