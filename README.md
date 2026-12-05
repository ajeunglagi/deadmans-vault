# DeadMan's Vault

A dead-man's switch for crypto inheritance — if the owner goes silent, their
funds release automatically to a chosen beneficiary, with no bot, no lawyer,
no server.

Entry for the **Reactive Omni Buildathon** (Reactive Network, via DoraHacks),
track **"Set It and Forget It"** ($2,000 1st). Submission deadline:
**6 Dec 2026 03:00 WIB** (5 Dec 2026 20:00 UTC).

## How it works

Three small contracts, one loop across two chains:

| Contract | Chain | What it does |
|---|---|---|
| `Heartbeat` | Base Sepolia (84532) | The owner calls `ping()` whenever they are alive. Each call emits `Pinged(owner, timestamp)` and records `lastPing`. |
| `DeadManReactive` | Lasna (5318007) | Subscribes to `Pinged` + `Cron100` ticks (~2 min). Each tick compares the Lasna block time with the last-seen ping; once the owner-configured timeout passes with no ping, it requests a callback to `Vault.release()`. |
| `Vault` | Base Sepolia (84532) | Holds the inheritance funds (test ETH, optionally one ERC-20). `release()` is once-only, callable only through the Base Sepolia callback proxy from the registered reactive contract, and pays the full balance to the beneficiary. |

The owner can ping again to reset the clock, change the beneficiary, change
the timeout, or cancel the whole arrangement. Release is once-only; the
callback is authorised twice (`onlyServiceProvider` + `onlyCallbackSender`)
exactly as the Reactive docs prescribe.

Full loop, as the submission asks for: `Pinged` event (Base Sepolia) →
reactive transaction (Lasna) → callback release transaction (Base Sepolia).
Three transaction hashes, one story.

## Why this is different

No known buildathon entry does inactivity / inheritance. It is not trading
(no arbitrage, stop-loss, DCA, or rebalancing), not a wallet-drain rescue
(Tripwire reacts to a *bad* event; this reacts to *silence* — the opposite
trigger), and not a price watcher. It answers the track's own question — "is
this something you'd actually leave running?" — with a famous unsolved real
problem behind it.

## Project layout

```
src/
  Heartbeat.sol        # proof-of-life beacon (Base Sepolia)
  Vault.sol            # holds funds; once-only authorised release (Base Sepolia)
  DeadManReactive.sol  # watches pings + Cron100, requests the callback (Lasna)
test/
  DeadMansVault.t.sol  # 28 tests, incl. all failure cases below
```

## Run the tests

```bash
export PATH="$HOME/.foundry/bin:$PATH"
forge test
```

28 tests, 0 skipped. Failure cases covered:

- ping resets the clock (a fresh ping restarts the timeout)
- timeout math (`isDue` / `timeRemaining`, boundary at exactly timeout)
- release only once (second Cron tick after release requests nothing)
- owner can cancel (cancel unsubscribes both subscriptions; no callback after)
- callback auth rejects non-proxy callers (`NotAuthorized`) and a wrong
  reactive address (`CallbackNotAuthorized`)
- beneficiary mismatch between the reactive payload and the Vault reverts
- non-owner pings, pings from the wrong contract/chain, malformed ping data,
  and out-of-order (stale) pings are all ignored, never reverting
- `react()` reverts for anyone but the system contract
- owner-only setters, timeout floor (60 s), Vault cancel blocks release,
  ETH + ERC-20 payout legs

Tests run against a `MockSystem` etched at the system-contract address
(`0x8888…`), so the real subscribe / callback-request call paths are
exercised and the exact callback payload is asserted with `expectCall`.

## Demo loop (provable in ~10 minutes on testnet)

1. Deploy `DeadManReactive` on Lasna with a 10-minute timeout (constructor
   is payable — fund it with lREACT at deploy).
2. Deploy `Vault` on Base Sepolia, passing the Lasna callback proxy
   (`0xa6eA49Ed671B8a4dfCDd34E36b7a75Ac79B8A5a6`) and the reactive address.
3. Set the Vault on the reactive contract (`setVault`, owner only).
4. Fund the Vault (test ETH, optionally a mock ERC-20) and deposit a small
   callback reserve on the Base Sepolia proxy via `depositTo` — the proxy
   charges the recipient for callback execution after the call, so the
   release itself must not leave the fee uncovered.
5. Ping the Heartbeat, wait ~5 Cron100 ticks past the timeout, and watch the
   release transaction land on Base Sepolia with the beneficiary balance
   increasing.

Deployment order matters (per the Reactive docs): reactive first, then the
callback contract with the reactive address, then set the recipient on the
reactive contract. Note `forge script` cannot deploy the reactive contract
(its constructor calls the subscribe precompile and reverts in local
simulation) — deploy with `cast send --create` against the Lasna RPC.

## Design notes

- **Timestamps, not block numbers.** Base Sepolia has ~200 ms blocks since
  the Denim upgrade, and the ping time comes from Base Sepolia while the
  comparison runs on Lasna time. `isDue()` guards against cross-chain clock
  skew (if Lasna time is behind the last ping time, the switch is not due).
- **Cron100, not Cron10.** Cron subscriptions bill on every tick even when
  idle. Cron100 (~2 min) fits the demo; Cron1000 (~17 min) fits real use.
  `cancel()` unsubscribes both subscriptions to stop billing.
- **Callback payload reserves its first argument.** The network overwrites
  the first 160 bits of the payload with the reactive contract's address, so
  `release(address reactive_, address beneficiary_)` takes the injected
  address first and the real beneficiary second. The Vault checks both the
  proxy (`onlyServiceProvider`) and the injected address
  (`onlyCallbackSender`).
- **Debt suspends a reactive contract.** Keep the reactive funded above
  ~0.02 lREACT; `coverDebt()` is exposed so anyone can settle its debt.
- **Library note.** `forge install Reactive-Network/reactive-lib` installs
  the legacy v0.2.0 library (ReactVM era, Dec 2024 prerelease). The current
  Omni API used here — `SYSTEM` at `0x8888…`, `onlySystem`,
  `requestCallbackV_1_0` — lives in `Reactive-Network/reactive-lib-omni`
  (v0.1.0), which is the dependency this project uses. See
  https://dev.reactive.network/reactive-contracts.

## Security scan

`SCAN_REPORT.md` holds the local OpenGrep + Trivy run on the authored code
only (Run A): 0 ERROR, 0 WARNING. Dependencies (`lib/`) are vendored
third-party code and are reported separately — they are not authored code.

## Status

Scaffold + contracts + tests complete (26 Nov 2026). Testnet deployment,
end-to-end loop run, status page, demo video, and DoraHacks submission are
still to do. No wallet, key, or real funds are involved in this repository.
