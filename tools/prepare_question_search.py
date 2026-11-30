#!/usr/bin/env python3
"""Isolate user-question semantic search from native Work reuse lookup."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import time

ROOT = Path(__file__).resolve().parents[1]
BASE = Path('/Users/ovm/.codex/experiments/eggshell/complete-index-20261021/construction-3/candidate/checkout')


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main(output):
    assert not output.exists(), 'Retain prior attempts'
    assert sha(BASE / '.lake/build/bin/eggshell') == '57cceba86ee4b1e00bb35f0289ee0766b270c636fe47379e53ae1fde3e2d03cb'
    output.mkdir(parents=True)
    checkout = output / 'checkout'
    subprocess.run(['/bin/cp', '-cR', str(BASE), str(checkout)], check=True)
    shutil.copy2(__file__, output / 'executed-constructor.py')
    source = checkout / 'Eggshell/PluginHooks.lean'
    original = source.read_text()
    replacements = [
        ('''    (enforce : Bool) (evidenceText : Option String := none) (staged : Bool := false) :
''', '''    (enforce : Bool) (evidenceText : Option String := none) (staged : Bool := false)
    (route : SearchRoute := .configured) :
'''),
        ('''    receipt := optionalString input "_eggshell_receipt" }
  let semantic := pending.projection == .automatic && pending.semanticMatcher.isSome && evidenceText.isNone
''', '''    receipt := optionalString input "_eggshell_receipt", route }
  let semantic := route == .configured && pending.projection == .automatic &&
    pending.semanticMatcher.isSome && evidenceText.isNone
'''),
        ('''semantic := if semantic then .completed else .notRequested, route := .configured
''', '''semantic := if semantic then .completed else .notRequested, route := query.route
'''),
        ('''        if trace.route == .lexical then return (some {pendingSearch with search := some trace}, "empty")
''', '''        if semantic && trace.route == .lexical then
          return (some {pendingSearch with search := some trace}, "empty")
'''),
        ('''          (canonicalToolWork tool) true none true
''', '''          (canonicalToolWork tool) true none true .lexical
'''),
        ('''          (if tool.response.trimAscii.isEmpty then none else some (canonicalJson tool.response))
''', '''          (if tool.response.trimAscii.isEmpty then none else some (canonicalJson tool.response))
          false .lexical
'''),
    ]
    changed = original
    for before, after in replacements:
        assert changed.count(before) == 1, before
        changed = changed.replace(before, after)
    source.write_text(changed)
    (output / 'PluginHooks-before.lean').write_text(original)
    (output / 'PluginHooks-after.lean').write_text(changed)
    command = ['lake', '--no-cache', 'build', 'eggshell', 'Eggshell.ContractAudit']
    started = time.monotonic()
    with (output / 'build.log').open('wb') as log:
        result = subprocess.run(command, cwd=checkout,
            env=dict(os.environ, LEAN_NUM_THREADS='1', HF_HUB_OFFLINE='1'),
            stdout=log, stderr=subprocess.STDOUT)
    (output / 'build.json').write_text(json.dumps(dict(command=command,
        exitCode=result.returncode, elapsedSeconds=time.monotonic()-started), indent=2)+'\n')
    if result.returncode:
        raise RuntimeError('Inspect the retained failure: '+str(output))
    changed_sources = [str(path.relative_to(BASE)) for path in (BASE / 'Eggshell').rglob('*.lean')
        if sha(path) != sha(checkout / path.relative_to(BASE))]
    assert changed_sources == ['Eggshell/PluginHooks.lean']
    assert sha(BASE / 'runtime/embedding.py') == sha(checkout / 'runtime/embedding.py')
    manifest = dict(checkout=str(checkout), base=str(BASE), changedSources=changed_sources,
        runtimeSha256=sha(checkout / '.lake/build/bin/eggshell'),
        scope='UserPromptSubmit keeps semantic priority; native before/after uses existing lexical Work lookup with unchanged certification',
        workerUnchanged=True, handoffUnchanged=True, encoderUnchanged=True,
        generationModelCalls=0, productionAdoption=False)
    (output / 'manifest.json').write_text(json.dumps(manifest, indent=2)+'\n')
    print(json.dumps(manifest), flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    main(parser.parse_args().output)
