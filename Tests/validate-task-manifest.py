#!/usr/bin/env python3
"""Validate backlog structure; --completion also enforces the release gate."""
import argparse
from collections import Counter
import json
from pathlib import Path
import sys

parser = argparse.ArgumentParser()
parser.add_argument('--completion', action='store_true', help='require every task and prerequisite to be done')
parser.add_argument('--manifest', type=Path, default=Path('docs/implementation-tasks.json'))
args = parser.parse_args()
errors = []
try:
    manifest = json.loads(args.manifest.read_text(encoding='utf-8'))
    tasks = manifest['tasks']
    phases = {phase['id'] for phase in manifest['phases']}
    allowed = {'not_started', 'in_progress', 'blocked', 'done'}
    if set(manifest['execution_contract']['status_values']) != allowed:
        errors.append('status values do not match the execution contract')
    if manifest['status'] not in allowed:
        errors.append(f'unknown overall status {manifest["status"]}')
    if not isinstance(tasks, list) or not tasks:
        raise ValueError('tasks must be a nonempty array')
    if not phases:
        errors.append('no phases are defined')
    ids = [task['id'] for task in tasks]
    if len(ids) != len(set(ids)):
        errors.append('duplicate task IDs')
    by_id = {task['id']: task for task in tasks}
    for task in tasks:
        ident, status = task['id'], task['status']
        if task['phase'] not in phases:
            errors.append(f'{ident}: unknown phase {task["phase"]}')
        if status not in allowed:
            errors.append(f'{ident}: unknown status {status}')
        if not isinstance(task['depends_on'], list):
            raise ValueError(f'{ident}: dependencies must be an array')
        if len(task['depends_on']) != len(set(task['depends_on'])):
            errors.append(f'{ident}: duplicate dependency')
        for dep in task['depends_on']:
            if dep not in by_id:
                errors.append(f'{ident}: unknown dependency {dep}')
        if status == 'blocked' and not task.get('blockers'):
            errors.append(f'{ident}: blocked without a recorded blocker')
        if status == 'done' and (not task.get('completed_at') or not task.get('validation_evidence')):
            errors.append(f'{ident}: done without completion date or validation evidence')
        if status == 'done' and task.get('blockers'):
            errors.append(f'{ident}: done with recorded blockers')
        if status != 'done' and task.get('completed_at'):
            errors.append(f'{ident}: unfinished task has a completion date')
    visited, active = set(), set()
    def visit(ident):
        if ident in active:
            errors.append(f'dependency cycle includes {ident}')
            return
        if ident in visited:
            return
        active.add(ident)
        for dep in by_id[ident]['depends_on']:
            if dep in by_id:
                visit(dep)
        active.remove(ident)
        visited.add(ident)
    for ident in ids:
        visit(ident)
    open_tasks = [task['id'] for task in tasks if task['status'] != 'done']
    unresolved = [(task['id'], dep) for task in tasks if task['status'] == 'done'
                  for dep in task['depends_on'] if dep in by_id and by_id[dep]['status'] != 'done']
    if manifest['status'] == 'done' and (open_tasks or unresolved):
        errors.append('overall plan is done while tasks or prerequisites remain open')
    if args.completion:
        if manifest['status'] != 'done':
            errors.append('overall plan is not done')
        if open_tasks:
            errors.append('unfinished tasks: ' + ', '.join(open_tasks))
        if unresolved:
            errors.append('completed tasks with unfinished prerequisites: ' + ', '.join(f'{a}/{b}' for a, b in unresolved))
    print(f'{len(tasks)} tasks; statuses: {dict(Counter(task["status"] for task in tasks))}')
    if unresolved:
        print('Deferred prerequisite validation: ' + ', '.join(f'{a}/{b}' for a, b in unresolved))
except (OSError, ValueError, TypeError, KeyError) as error:
    errors.append(f'invalid manifest: {error}')
if errors:
    for error in errors:
        print('ERROR:', error, file=sys.stderr)
    sys.exit(1)
print('Task manifest checks passed' + (' (completion gate)' if args.completion else ' (structure only)'))
