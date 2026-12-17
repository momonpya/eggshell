import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { createDefaultRun, createPiEggshellExtension } from '../hosts/pi/eggshell.ts';

function makeHarness(run) {
  const handlers = new Map();
  const commands = new Map();
  const pi = {
    on(event, handler) { handlers.set(event, handler); },
    registerCommand(name, spec) { commands.set(name, spec); },
  };
  createPiEggshellExtension(run)(pi);
  return { handlers, commands };
}

function makeCtx(sessionId = 'pi-session', cwd = '/project') {
  const notices = [];
  return {
    cwd,
    sessionManager: { getSessionId: () => sessionId },
    ui: { notify: (msg, level) => notices.push({ msg, level }) },
    notices,
  };
}

function receipt(context) {
  return {
    output: { hookSpecificOutput: { additionalContext: context } },
    receipt: 'receipt-1',
    session_id: 'pi-native-session',
  };
}

test('before_agent_start injects a custom message and acknowledges delivery', async () => {
  const calls = [];
  const { handlers } = makeHarness(async (mode, payload) => {
    calls.push([mode, payload]);
    return mode === 'hook' ? receipt('Verified evidence') : {};
  });
  const ctx = makeCtx();
  const result = await handlers.get('before_agent_start')(
    { messageType: 'user', prompt: 'Inspect retry_plan.py' },
    ctx,
  );
  assert.equal(result.message.customType, 'eggshell');
  assert.equal(result.message.content, 'Verified evidence');
  assert.equal(result.message.display, false);
  assert.deepEqual(calls.map(([m]) => m), ['hook', 'ack']);
  assert.equal(calls[0][1].hook_event_name, 'UserPromptSubmit');
  assert.equal(calls[0][1].prompt, 'Inspect retry_plan.py');
});

test('before_agent_start ignores custom-triggered turns', async () => {
  const calls = [];
  const { handlers } = makeHarness(async (mode, payload) => {
    calls.push([mode, payload]);
    return {};
  });
  const result = await handlers.get('before_agent_start')(
    { messageType: 'custom', message: { content: 'internal' } },
    makeCtx(),
  );
  assert.equal(result, undefined);
  assert.equal(calls.length, 0);
});

test('tool_call denies covered operations and acknowledges before blocking', async () => {
  const calls = [];
  const { handlers } = makeHarness(async (mode) => {
    calls.push(mode);
    return {
      output: {
        hookSpecificOutput: {
          permissionDecision: 'deny',
          permissionDecisionReason: 'Already verified in prior chat.',
        },
      },
      receipt: 'receipt-deny',
      session_id: 'pi-native-session',
    };
  });
  const result = await handlers.get('tool_call')(
    { toolName: 'bash', toolCallId: 'call-1', input: { command: 'cat a.c' } },
    makeCtx(),
  );
  assert.deepEqual(result, { block: true, reason: 'Already verified in prior chat.' });
  assert.deepEqual(calls, ['hook', 'ack']);
});

test('tool_result captures original text before appending follow-up evidence', async () => {
  const { handlers } = makeHarness(async (mode, payload) => {
    if (mode === 'hook') {
      assert.equal(payload.tool_response.output, 'original content');
      return receipt('Supporting excerpt');
    }
    return {};
  });
  const patched = await handlers.get('tool_result')(
    {
      toolName: 'read',
      toolCallId: 'call-2',
      input: { path: 'a.c' },
      content: [{ type: 'text', text: 'original content' }],
      isError: false,
    },
    makeCtx(),
  );
  assert.equal(patched.content.length, 2);
  assert.equal(patched.content[0].text, 'original content');
  assert.equal(patched.content[1].text, 'Supporting excerpt');
});

test('agent_settled sends Stop with final answer on normal finish and Interrupt when aborted', async () => {
  const events = [];
  const { handlers } = makeHarness(async (_mode, payload) => {
    events.push(payload);
    return {};
  });
  const ctx = makeCtx();
  await handlers.get('agent_end')(
    { messages: [{ role: 'assistant', content: [{ type: 'text', text: 'Final Pi answer' }] }] },
    ctx,
  );
  await handlers.get('agent_settled')({ aborted: false }, ctx);
  assert.equal(events[0].hook_event_name, 'Stop');
  assert.equal(events[0].last_assistant_message, 'Final Pi answer');

  await handlers.get('agent_end')(
    { messages: [{ role: 'assistant', content: [{ type: 'text', text: 'Aborted draft' }] }] },
    ctx,
  );
  await handlers.get('agent_settled')({ aborted: true }, ctx);
  assert.equal(events[1].hook_event_name, 'Interrupt');
  assert.equal(events[1].last_assistant_message, undefined);
});

test('registered /egg command dispatches control for the active session', async () => {
  const calls = [];
  const { commands } = makeHarness(async (mode, payload) => {
    calls.push([mode, payload]);
    return { output: 'memory: on (work)' };
  });
  const ctx = makeCtx('sess-42');
  await commands.get('egg').handler('why', ctx);
  assert.deepEqual(calls, [['control', { args: ['--session', 'sess-42', 'why'] }]]);
  assert.deepEqual(ctx.notices, [{ msg: 'memory: on (work)', level: 'info' }]);
});

test('missing Pi session ID is rejected rather than falling back to a shared identity', async () => {
  const calls = [];
  const { handlers, commands } = makeHarness(async (mode, payload) => {
    calls.push([mode, payload]);
    return {};
  });
  const ctx = makeCtx('');
  await handlers.get('before_agent_start')({ messageType: 'user', prompt: 'hello' }, ctx);
  await handlers.get('tool_call')({ toolName: 'bash', toolCallId: 'c1', input: {} }, ctx);
  await commands.get('egg').handler('doctor', ctx);
  assert.equal(calls.length, 0);
  assert.equal(ctx.notices[0].level, 'error');
});

test('registered /egg command enforces the same allowlist as inline !egg', async () => {
  const calls = [];
  const { commands } = makeHarness(async (mode, payload) => {
    calls.push([mode, payload]);
    return { output: 'ok' };
  });
  const ctx = makeCtx('sess-42');
  for (const blocked of ['install claude', 'uninstall pi', 'warm', 'init', 'union a b']) {
    await commands.get('egg').handler(blocked, ctx);
  }
  assert.equal(calls.length, 0);
  assert.equal(ctx.notices.length, 5);
  assert.ok(ctx.notices.every((n) => n.level === 'error'));
});

test('defaultRun kills a stalled control subprocess and its descendants after controlTimeoutMs', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'eggshell-pi-timeout-'));
  const fakeBin = path.join(dir, 'slow-eggshell');
  const pidFile = path.join(dir, 'grandchild.pid');
  fs.writeFileSync(
    fakeBin,
    `#!/bin/sh\nsleep 10 &\necho $! > '${pidFile}'\nwait\n`,
    { mode: 0o755 },
  );
  try {
    const run = createDefaultRun({ executable: fakeBin, runtimePrefix: dir, controlTimeoutMs: 600 });
    const start = Date.now();
    await assert.rejects(
      run('control', { args: ['--session', 's1', 'doctor'] }, dir),
      /timed out/,
    );
    assert.ok(Date.now() - start < 2000, 'timeout did not fire promptly');
    // Confirm the grandchild was actually spawned and terminated with its process group.
    assert.ok(fs.existsSync(pidFile), 'grandchild pid file was not written before timeout');
    const grandchildPid = Number(fs.readFileSync(pidFile, 'utf8').trim());
    assert.ok(Number.isInteger(grandchildPid) && grandchildPid > 0, 'invalid grandchild pid');
    let alive = true;
    for (let i = 0; i < 20; i += 1) {
      try { process.kill(grandchildPid, 0); }
      catch { alive = false; break; }
      await new Promise((r) => setTimeout(r, 25));
    }
    assert.equal(alive, false, `grandchild pid ${grandchildPid} survived control timeout`);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
