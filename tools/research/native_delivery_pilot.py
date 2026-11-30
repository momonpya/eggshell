#!/usr/bin/env python3
"""Measure a frozen six-stage native candidate, retaining known delivery gaps.

This one-repetition pilot is not an adoption comparison. Historical fresh controls
are reused without selecting their scores. No failed answering call is retried.
"""
import argparse
from pathlib import Path
import shutil
import sys

TOOLS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TOOLS))
import readme_benchmark as bench
from memory_guard import require_guard
from readme_matched import restore_input, study
from readme_trial import read, sha
from semantic_latency import graph_files, save

CODE = ['readme_benchmark.py', 'readme_trial.py', 'readme_preparation.py',
        'readme_matched.py', 'memory_guard.py', 'pilot_server.py', 'owned_daemon.py']


def freeze(out, fresh_audit):
    target = out / 'pilot-plan.json'
    if target.exists():
        raise ValueError('Keep the existing frozen pilot')
    native = read(out / 'native-result.json')
    if not native['nativeIntegrityVerified'] or len(native['rows']) != 6:
        raise ValueError('Finish all six native integrity/deadline inspections first')
    cell = out / 'native-all'
    protocol = read(cell / 'protocol.json')
    fresh = read(fresh_audit)
    if protocol['model'] != fresh['model'] or protocol['effort'] != fresh['effort']:
        raise ValueError('Historical fresh model/settings differ')
    slots = []
    for row in native['rows']:
        stage = row['stage']
        label = f'stage{stage}-native'
        old = next(r for r in fresh['existingFresh'] if r['stage'] == stage and r['repetition'] == 0)
        if protocol['sourceSnapshots'][str(stage)] != old['sourceSnapshot']:
            raise ValueError('Historical fresh saved snapshot differs')
        for name, digest in old['files'].items():
            if sha(Path(old['directory']) / name) != digest:
                raise ValueError('Historical fresh evidence changed')
        ready = read(cell / 'prepared' / label / 'ready.json')
        old_ready = read(Path(old['directory']) / 'prepared-trial.json')
        for key in ['model', 'effort', 'promptSha256', 'sourceSnapshot', 'runnerSha256',
                    'transportSha256', 'trialGateSha256', 'memoryGuardSha256']:
            if ready[key] != old_ready[key]:
                raise ValueError('Historical fresh harness/input differs: ' + key)
        slots.append(dict(stage=stage, topic=row['topic'], lap=1+(stage-1)//3, repetition=0,
            label=label, preparationSha256=sha(cell/'prepared'/label/'ready.json'), fresh=old,
            missingRequiredOriginalCode=row['sessions'][0]['missingRequired'],
            nativeBodiesIdentical=row['independentBodiesIdentical']))
    build = read(out/'build-result.json')
    manifests = [f for f in out.glob('frozen*-inputs.json') if sha(f) == build['sourceManifestSha256']]
    if len(manifests) != 1 or build['runtimeSha256'] != protocol['candidate']:
        raise ValueError('Bind the exact successful build manifest/runtime')
    inputs = {str(TOOLS/n):sha(TOOLS/n) for n in CODE}
    inputs[str(Path(__file__).resolve())] = sha(Path(__file__))
    for name in ['llvm-three-topics.json', 'readme-memory-facts.json']:
        f = bench.ROOT / 'docs/benchmarks' / name
        inputs[str(f)] = sha(f)
    save(target, dict(scope='Exploratory r0 on six common historical snapshots, not a new autonomous memory-history sequence or adoption evidence',
        cell=str(cell), model=protocol['model'], effort=protocol['effort'],
        runtimeSha256=protocol['candidate'], inputs=inputs, slots=slots,
        nativeResultSha256=sha(out/'native-result.json'),
        sourceManifest=str(manifests[0]), sourceManifestSha256=sha(manifests[0]),
        policy='User authorized revising the zero-missing model-entry condition. Preserve gaps as delivery failures; measure their actual answer/token consequences without more selection tuning.',
        failedCalls='Retain observed costs and unknown usage; no automatic resubmission',
        accounting='Inclusive input + output, cached input counted once, failed consumption included; existing seed cost separate',
        freshLimitation='Historical control; service-time/model variation remains unmeasured',
        adoption='No automatic adoption. Same-condition current/candidate equal predeclared multiple repetitions, all topics/laps, total-token improvement, quality and deadlines still required.',
        productionAdoption=False, newSeedCalls=0))
    (out/'pilot-plan.sha256').write_text(sha(target)+'\n')


def checked(out):
    if (out/'pilot-retired.json').exists():
        raise ValueError('This pilot is retired; do not dispatch its frozen slots')
    if sha(out/'pilot-plan.json') != (out/'pilot-plan.sha256').read_text().strip():
        raise ValueError('Frozen pilot changed')
    plan = read(out/'pilot-plan.json')
    require_guard(dict(memoryGuardSha256=plan['inputs'][str(TOOLS/'memory_guard.py')]))
    for filename, digest in plan['inputs'].items():
        if sha(filename) != digest:
            raise ValueError('Frozen harness/specification changed: ' + filename)
    if sha(out/'native-result.json') != plan['nativeResultSha256']:
        raise ValueError('Native result changed')
    if sha(plan['sourceManifest']) != plan['sourceManifestSha256']:
        raise ValueError('Frozen runtime sources changed')
    sources = read(plan['sourceManifest'])['source']
    for relative,digest in sources.items():
        if sha(out/'checkout'/relative) != digest:
            raise ValueError('Frozen source changed: ' + relative)
    cell = Path(plan['cell'])
    protocol = read(cell/'protocol.json')
    if (protocol['candidate'], protocol['model'], protocol['effort']) != (
            plan['runtimeSha256'], plan['model'], plan['effort']):
        raise ValueError('Runtime or model changed')
    for slot in plan['slots']:
        if sha(cell/'prepared'/slot['label']/'ready.json') != slot['preparationSha256']:
            raise ValueError('Preparation changed')
        snapshot = protocol['sourceSnapshots'][str(slot['stage'])]
        if graph_files(Path(snapshot['directory'])) != snapshot['files']:
            raise ValueError('Canonical saved source changed')
    return plan


def summarize(out, plan):
    rows = []
    for slot in plan['slots']:
        trial = Path(plan['cell'])/'attempts'/slot['label']
        row = dict(stage=slot['stage'], topic=slot['topic'], lap=slot['lap'],
            missingRequiredOriginalCode=slot['missingRequiredOriginalCode'], attempted=trial.exists(),
            freshTotalTokens=slot['fresh']['usage']['totalTokens'])
        if (trial/'usage.json').exists():
            usage = read(trial/'usage.json')
            row.update(usage=usage, failed=(trial/'failure.json').exists())
            if usage['total'] is not None:
                row['observedCandidateTotalTokens'] = usage['total']['totalTokens']
            if usage['finalUsageKnown']:
                row['tokenReductionPercent'] = 100*(1-usage['total']['totalTokens']/row['freshTotalTokens'])
        if (trial/'result.json').exists():
            result = read(trial/'result.json')
            row.update(completed=result['completed'], answer=str(trial/'answer.txt'),
                       resultSha256=sha(trial/'result.json'), answerSha256=result['answerSha256'])
        rows.append(row)
    save(out/'pilot-progress.json', dict(rows=rows,
        allSixCompleted=all(r.get('completed',False) for r in rows),
        knownObservedCandidateTotalTokens=sum(r.get('observedCandidateTotalTokens',0) for r in rows),
        unknownUsageStages=[r['stage'] for r in rows if r['attempted'] and not r.get('usage',{}).get('finalUsageKnown',False)],
        qualityAccepted=False, productionAdoption=False, planSha256=sha(out/'pilot-plan.json')))


def run(out):
    plan = checked(out)
    cell = Path(plan['cell'])
    for slot in plan['slots']:
        trial = cell/'attempts'/slot['label']
        if trial.exists():
            if not (trial/'result.json').exists() or (trial/'failure.json').exists():
                summarize(out, plan)
                raise ValueError('Inspect unfinished/failed call; do not resubmit')
            continue
        if shutil.disk_usage(out).free < 4*1024**3:
            raise OSError('Need 4 GiB free before answering; existing calls preserved')
        restore_input(cell, slot['label'])
        protocol = read(cell/'protocol.json')
        if protocol['generationAllowed'] or protocol['scheduledLabels']:
            raise ValueError('Another dispatch remains open')
        protocol['scheduledLabels'] = [slot['label']]
        save(cell/'protocol.json',protocol)
        try:
            with study(cell):
                bench.model_turn('candidate',slot['label'],slot['topic'])
        finally:
            protocol['scheduledLabels'] = []
            save(cell/'protocol.json',protocol)
            summarize(out, plan)
        print(slot['label']+' completed',flush=True)
    summarize(out, plan)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['freeze','run'])
    parser.add_argument('--out',type=Path,required=True)
    parser.add_argument('--fresh-audit',type=Path)
    args = parser.parse_args()
    if args.action == 'freeze':
        freeze(args.out,args.fresh_audit)
    else:
        run(args.out)
