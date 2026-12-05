# DeadMan's Vault — Security Scan Report (Run A: authored code only)

Date: 2026-11-26. Scope: `src/` + `test/` only (the code this entry wrote).
Dependencies under `lib/` (forge-std, reactive-lib-omni) are vendored
third-party code and are NOT included in these numbers. There is no
submission ZIP yet, so Run B (full ZIP) is not applicable at this stage.

## Tool versions

| Tool | Version |
|---|---|
| forge | 1.9.0 (solc 0.8.29) |
| OpenGrep | 2.0.0 |
| OpenGrep ruleset | `~/workspace/security-scan-cache/opengrep-rules`, commit `f1d2b56` (solidity subdir) |
| Trivy | 0.76.2 |
| Trivy DB | Version 2, UpdatedAt 2026-11-26T07:04:32Z (refreshed by this scan run) |

## Run A results (authored code only)

| Scanner | Target | Result |
|---|---|---|
| OpenGrep (solidity rules) | `src/` | **0 findings** (0 ERROR, 0 WARNING, 0 INFO) |
| OpenGrep (solidity rules) | `test/` | **0 findings** |
| Trivy (vuln, secret, misconfig, license) | `src/` | **0 vulnerabilities, 0 secrets, 0 license CRIT/HIGH** |
| Trivy (vuln, secret, misconfig, license) | `test/` | **0 vulnerabilities, 0 secrets, 0 license CRIT/HIGH** |

Own-code targets (from the local-security-scan skill): SAST 0 ERROR and <10
WARNING — **PASS**. Trivy 0 CRITICAL, 0 HIGH — **PASS**. Secrets 0 — **PASS**.

JSON evidence: `scans/run-a-opengrep-src.json`, `scans/run-a-opengrep-test.json`,
`scans/run-a-trivy-src.json`, `scans/run-a-trivy-test.json`.

## Findings fixed during this run (before → after)

The first OpenGrep pass reported 4 INFO findings in `src/Vault.sol`, all
fixed before the final run:

1. `performance.non-payable-constructor` (INFO, Vault constructor) — made the
   constructor `payable` so the vault can be funded at deployment, matching
   the Reactive docs pattern.
2. `performance.use-custom-error-not-require` x3 (INFO, Vault constructor
   `require` checks) — replaced the three `require` statements with custom
   errors (`ZeroAddress`), consistent with the rest of the codebase.

Re-run after the fix: 0 findings. `forge test` stayed green throughout
(28/28 before and after).

## Compiler warnings (non-blocking, all intentional)

`forge build` reports 8 warnings; none is a finding:

- 4x `block-timestamp`: `block.timestamp` comparisons are the design itself
  (a time-based dead-man's switch; timestamps, not block numbers, per the
  Base Sepolia guidance in the research report).
- 2x `missing-zero-check`: `Vault` constructor `token_` (address(0) is the
  deliberate "ETH only" sentinel) and `DeadManReactive.setVault`
  (address(0) is the deliberate disable switch).
- 2x `reentrancy-events`: `Vault.release` emits `Released` after the
  transfers and `DeadManReactive.cancel` emits `Cancelled` after the
  unsubscribe calls. In both cases the state change (`released = true` /
  `cancelled = true`) happens before the external call, and every
  re-entrant entry point reverts on that state — no reentrancy path exists.

## Test result (verbatim output saved)

`scans/forge-test-verbatim.txt` — `forge test`: **28 passed, 0 failed,
0 skipped** (DeadMansVaultTest). Run: `forge fmt` clean, `forge build`
successful (warnings only, listed above).

## Notes / limitations

- The local scan covers authored code only. The vendored libraries were not
  scanned as "own code"; `reactive-lib-omni` v0.1.0 is the official Reactive
  Network library for the Omni API used here.
- No deployment, no live-loop verification, and no Run B yet — those belong
  to the deploy stage (see README status).
