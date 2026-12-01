## Summary

Describe the user-visible or semantic change.

## Why

Explain the problem and why this is the smallest general solution.

## Verification

- [ ] `LEAN_NUM_THREADS=1 lake build eggshell lifecycle_tests`
- [ ] `.lake/build/bin/lifecycle_tests ingress-reuse`
- [ ] Documentation and privacy behavior are updated when relevant.
- [ ] Performance claims report total tokens and quality, not tool calls alone.

If this changes persistent graph semantics, matching, Union, saturation, or
handoff selection, describe the invariant and include a focused regression test.
