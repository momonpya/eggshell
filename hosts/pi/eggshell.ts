import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { fileURLToPath } from 'node:url';

const binary = fileURLToPath(new URL('../../libexec/eggshell', import.meta.url));
const prefix = fileURLToPath(new URL('../../', import.meta.url));

function isAllowedControlArgs(tokens) {
  if (tokens.length === 0) return true;
  const [verb, ...rest] = tokens;
  if (['on', 'off', 'drop', 'graph', 'why', 'inspect', 'doctor'].includes(verb)) return rest.length === 0;
  if (['keep', 'diff'].includes(verb)) return rest.length <= 1;
  if (['use', 'class'].includes(verb)) return rest.length === 1;
  if (verb === 'next') return rest.length === 1 || (rest.length === 2 && rest[0] === 'graph');
  if (verb === 'find') return rest.length >= 1;
  return false;
}

export function createDefaultRun({
  executable = binary,
  runtimePrefix = prefix,
  controlTimeoutMs = 5000,
} = {}) {
  return function run(mode, payload, directory) {
    return new Promise((resolve, reject) => {
      const args = mode === 'control' ? ['control', 'pi', ...payload.args] : [mode, 'pi'];
      const useGroup = mode === 'control' && process.platform !== 'win32';
      const child = spawn(executable, args, {
        cwd: directory, stdio: ['pipe', 'pipe', 'pipe'],
        detached: useGroup,
        env: { ...process.env, EGGSHELL_PREFIX: runtimePrefix },
      });
      let stdout = '';
      let stderr = '';
      let settled = false;
      const killTree = () => {
        if (useGroup && child.pid) {
          try { process.kill(-child.pid, 'SIGKILL'); return; } catch {}
        }
        try { child.kill('SIGKILL'); } catch {}
      };
      const timer = mode === 'control' ? setTimeout(() => {
        if (settled) return;
        settled = true;
        killTree();
        reject(new Error('inline /egg control command timed out; run it from a terminal instead'));
      }, controlTimeoutMs) : null;
      const finish = (fn) => {
        if (settled) return;
        settled = true;
        if (timer) clearTimeout(timer);
        fn();
      };
      child.stdout.setEncoding('utf8').on('data', (data) => { stdout += data; });
      child.stderr.setEncoding('utf8').on('data', (data) => { stderr += data; });
      child.on('error', (err) => finish(() => reject(err)));
      child.on('close', (code) => finish(() => {
        if (stderr && mode !== 'control') console.error(stderr.trim());
        if (code !== 0) return reject(new Error(stderr.trim() || `Eggshell host exited with ${code}`));
        if (mode === 'control') return resolve({ output: stdout.trim() });
        try { resolve(stdout.trim() ? JSON.parse(stdout) : {}); }
        catch (error) { reject(error); }
      }));
      child.stdin.on('error', () => {});
      if (mode === 'control') child.stdin.end();
      else child.stdin.end(JSON.stringify(payload));
    });
  };
}

const defaultRun = createDefaultRun();

function extractText(content) {
  if (typeof content === 'string') return content;
  if (!Array.isArray(content)) return '';
  return content
    .filter((part) => part && part.type === 'text' && typeof part.text === 'string')
    .map((part) => part.text)
    .join('\n');
}

function lastAssistantText(messages) {
  if (!Array.isArray(messages)) return undefined;
  for (let i = messages.length - 1; i >= 0; i -= 1) {
    const msg = messages[i];
    if (msg && msg.role === 'assistant') {
      const text = extractText(msg.content);
      if (text) return text;
    }
  }
  return undefined;
}

/** Transport-injectable factory for deterministic contract testing. */
export function createPiEggshellExtension(run = defaultRun) {
  return function eggshellExtension(pi) {
    const lastAnswers = new Map();
    const activeTurns = new Map();

    function sessionOf(ctx) {
      const id = ctx?.sessionManager?.getSessionId?.();
      return typeof id === 'string' && id.length > 0 ? id : null;
    }

    function cwdOf(ctx) {
      return ctx?.cwd || process.cwd();
    }

    async function hook(ctx, event, fields = {}) {
      const session = sessionOf(ctx);
      if (!session) {
        console.error(`Eggshell: missing Pi session ID for ${event}; refusing to merge into a shared identity`);
        return {};
      }
      const cwd = cwdOf(ctx);
      try {
        return await run('hook', {
          hook_event_name: event,
          session_id: session,
          cwd,
          ...fields,
        }, cwd);
      } catch (error) {
        console.error(`Eggshell: ${error.message}`);
        return {};
      }
    }

    async function ack(ctx, receipt) {
      if (!receipt?.receipt || !receipt?.session_id) return;
      try {
        await run('ack', { receipt: receipt.receipt, session_id: receipt.session_id }, cwdOf(ctx));
      } catch (error) {
        console.error(`Eggshell delivery receipt: ${error.message}`);
      }
    }

    pi.on('session_start', async (_event, ctx) => {
      await hook(ctx, 'SessionStart', { source: 'startup' });
    });

    pi.on('before_agent_start', async (event, ctx) => {
      if (event?.messageType && event.messageType !== 'user') return;
      const prompt = typeof event?.prompt === 'string' ? event.prompt : '';
      const session = sessionOf(ctx);
      if (!prompt || !session) return;
      const turnId = `pi_${randomUUID().replaceAll('-', '')}`;
      activeTurns.set(session, turnId);
      const receipt = await hook(ctx, 'UserPromptSubmit', { turn_id: turnId, prompt });
      const context = receipt?.output?.hookSpecificOutput?.additionalContext;
      if (context) {
        await ack(ctx, receipt);
        return {
          message: {
            customType: 'eggshell',
            content: context,
            display: false,
          },
        };
      }
    });

    pi.on('tool_call', async (event, ctx) => {
      const session = sessionOf(ctx);
      if (!session) return;
      const turnId = activeTurns.get(session);
      const receipt = await hook(ctx, 'PreToolUse', {
        ...(turnId ? { turn_id: turnId } : {}),
        tool_name: event.toolName,
        tool_use_id: event.toolCallId,
        tool_input: event.input ?? {},
      });
      const decision = receipt?.output?.hookSpecificOutput;
      if (decision?.permissionDecision === 'deny') {
        await ack(ctx, receipt);
        return { block: true, reason: decision.permissionDecisionReason };
      }
    });

    pi.on('tool_result', async (event, ctx) => {
      const session = sessionOf(ctx);
      if (!session) return;
      const turnId = activeTurns.get(session);
      const originalText = extractText(event.content);
      const receipt = await hook(ctx, 'PostToolUse', {
        ...(turnId ? { turn_id: turnId } : {}),
        tool_name: event.toolName,
        tool_use_id: event.toolCallId,
        tool_input: event.input ?? {},
        tool_response: event.isError
          ? { error: originalText || 'tool failed', is_error: true }
          : { output: originalText, details: event.details ?? null },
      });
      const context = receipt?.output?.hookSpecificOutput?.additionalContext;
      if (context) {
        await ack(ctx, receipt);
        const existing = Array.isArray(event.content) ? [...event.content] : [];
        existing.push({ type: 'text', text: context });
        return { content: existing };
      }
    });

    pi.on('agent_end', async (event, ctx) => {
      const session = sessionOf(ctx);
      if (!session) return;
      const text = lastAssistantText(event?.messages);
      if (text) lastAnswers.set(session, text);
    });

    pi.on('agent_settled', async (event, ctx) => {
      const session = sessionOf(ctx);
      if (!session) return;
      const turnId = activeTurns.get(session);
      const answer = lastAnswers.get(session);
      lastAnswers.delete(session);
      activeTurns.delete(session);
      if (event?.aborted) {
        await hook(ctx, 'Interrupt', turnId ? { turn_id: turnId } : {});
      } else {
        await hook(ctx, 'Stop', {
          ...(turnId ? { turn_id: turnId } : {}),
          ...(answer ? { last_assistant_message: answer } : {}),
        });
      }
    });

    pi.on('session_compact', async (_event, ctx) => {
      await hook(ctx, 'PostCompact');
    });

    pi.on('session_shutdown', async (_event, ctx) => {
      const session = sessionOf(ctx);
      if (!session) return;
      await hook(ctx, 'SessionEnd');
      lastAnswers.delete(session);
      activeTurns.delete(session);
    });

    if (typeof pi.registerCommand === 'function') {
      pi.registerCommand('egg', {
        description: 'Inspect or control Eggshell project memory',
        handler: async (args, ctx) => {
          const session = sessionOf(ctx);
          if (!session) {
            ctx?.ui?.notify?.('egg: no active Pi session ID', 'error');
            return;
          }
          const tokens = (args || '').trim().split(/\s+/).filter(Boolean);
          if (!isAllowedControlArgs(tokens)) {
            ctx?.ui?.notify?.('egg: /egg only permits session inspection/control commands (use `egg` in a terminal for install, uninstall, init, warm, union, or split)', 'error');
            return;
          }
          try {
            const res = await run('control', {
              args: ['--session', session, ...tokens],
            }, cwdOf(ctx));
            ctx?.ui?.notify?.(res.output || '(no output)', 'info');
          } catch (error) {
            ctx?.ui?.notify?.(`egg: ${error.message}`, 'error');
          }
        },
      });
    }
  };
}

export default createPiEggshellExtension();
