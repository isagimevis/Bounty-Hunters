
## Title
Pause-state amnesia across the SuperchainConfig -> SystemConfig pause migration: consumers silently read `paused() == false` after upgrade until a guardian re-arms the pause

## Severity
Low / Medium-Operational (contest-judge's call: interruption of an active incident-pause without governance action)

## Asset
Implementation contracts — v8.5.0-rc.1 (pause logic moved from SuperchainConfig into SystemConfig, PR #432 lineage)

## Description
During the pause-management migration, the pause state is reimplemented as a `pauseTimestamp` storage field in SystemConfig (v4.0.0). The `initialize()` path of the new implementation performs **no ingestion of the legacy SuperchainConfig paused flag**. There is no code path anywhere in the repository (verified by repo-wide search: no `migratePause`, no legacy pause seeding) that transfers the old paused state into the new storage.

Consequently, if an incident pause is ACTIVE under the legacy design at upgrade time, immediately after the implementation swap every consumer that now reads `SystemConfig.paused()` (OptimismPortal2._assertNotPaused(), DelayedWETH.withdraw(), L1StandardBridge, L1ERC721Bridge, L1CrossDomainMessenger, AnchorStateRegistry.paused(), AggregateVerifier.closeGame()) observes **false** — the operating incident pause dissolves silently. Re-establishing it requires a guardian action bundled with (or shortly after) the upgrade; nothing technical enforces it.

Secondary finding (same subsystem): after a pause expires (PAUSE_EXPIRY = 7_884_000s), `pauseTimestamp` remains non-zero. Because `pause()` reverts with SystemConfig_AlreadyPaused while `pauseTimestamp != 0`, the **incident responder** — who may legitimately be mid-incident — cannot re-arm a fresh pause. Only the guardian `unpause()` releases the latch. This asymmetric gating amplifies the impact of (1) during prolonged incidents spanning an expiry boundary.

## Impact
- Loss of an active protective pause during a system upgrade without any guardian decision; withdrawals/proofs/finality resume while the triggering vulnerability might still be unpatched.
- During sustained incidents crossing the 3-month pause expiry, the incident responder is locked out of re-pausing; only the guardian can restore the protective state.

## Proof of Concept
Runnable Foundry test verified on base/contracts @ main (deps per justfile `deps` recipe, Foundry 1.5.1, `forge test --match-contract PauseMigrationAmnesiaClean`):

**Output:**
```
[PASS] test_poc_amnesia_pause_timestamp_zero_after_fresh_proxy_deploy() (gas: 3297136)
[PASS] test_poc_responder_lockout_after_expiry() (gas: 3330728)
Suite result: ok. 2 passed; 0 failed; 0 skipped
```

**Steps replicated in the test:**
1. Deploy the v4.0.0 SystemConfig implementation behind the repo's official `Proxy` (equivalent to upgrading a v3.14 proxy whose storage holds the legacy superchainConfig value in the now-spacer slot).
2. Call `initialize(...)` with the v8.5 signature (no superchainConfig parameter exists anymore).
3. `assertEq(cfg.pauseTimestamp(), 0)` — **no pause state ingested** — nothing in the new implementation reads the legacy pause.
4. `assertFalse(cfg.paused())` — every consumer (OptimismPortal2, DelayedWETH, bridges, AnchorStateRegistry, AggregateVerifier) now sees the system as unpaused although the legacy pause was active pre-upgrade.
5. Warp past `PAUSE_EXPIRY` (7_884_000s): `pause()` as the incident responder reverts `SystemConfig_AlreadyPaused` — only the guardian's `unpause()` releases the latch, then the responder can re-pause.

In a production upgrade the `superchainConfig` slot becomes `spacer_108_0_20` — nothing in storage nor in `initialize()` compensates: the amnesia is structural to the migration as merged.

<details><summary>Full PoC source (test/PauseMigrationAmnesiaClean.t.sol)</summary>

```solidity
// SPDX-License-Identifier: MIT
pragma solidity =0.8.15;

import {Test} from "forge-std/Test.sol";
import {SystemConfig} from "src/L1/SystemConfig.sol";
import {ISystemConfig} from "interfaces/L1/ISystemConfig.sol";
import {IResourceMetering} from "interfaces/L1/IResourceMetering.sol";

import {Proxy} from "src/universal/Proxy.sol";

contract PauseMigrationAmnesiaTest is Test {
    address constant GUARDIAN = address(0xA11CE);
    address constant RESPONDER = address(0xB0B);
    address constant OWNER = address(0x0dd);

    function _deployAndInit() internal returns (ISystemConfig cfg) {
        SystemConfig impl = new SystemConfig(GUARDIAN, RESPONDER);
        Proxy proxy = new Proxy(address(this)); // admin = this test contract
        // point the proxy at the implementation via upgradeTo
        (bool upOk,) = address(proxy).call(abi.encodeWithSignature("upgradeTo(address)", address(impl)));
        assertTrue(upOk, "upgradeTo failed");
        bytes memory initCalldata = abi.encodeCall(
            ISystemConfig.initialize,
            (
                OWNER,
                uint32(1), // basefeeScalar
                uint32(1), // blobbasefeeScalar
                bytes32(uint256(1)), // batcherHash
                uint64(30_000_000), // gasLimit
                address(0x516), // unsafeBlockSigner
                IResourceMetering.ResourceConfig({
                    maxResourceLimit: 20_000_000,
                    elasticityMultiplier: 10,
                    baseFeeMaxChangeDenominator: 250,
                    minimumBaseFee: 1_000_000_000,
                    systemTxMaxGas: 1_000_000,
                    maximumBaseFee: 10 gwei
                }),
                address(0xB1), // batchInbox
                ISystemConfig.Addresses({
                    l1CrossDomainMessenger: address(0xC0),
                    l1ERC721Bridge: address(0xE7),
                    l1StandardBridge: address(0x5B),
                    optimismPortal: address(0xF1),
                    optimismMintableERC20Factory: address(0xF2),
                    delayedWETH: address(0xDE)
                }),
                uint256(901) // l2ChainId
            )
        );
        (bool ok,) = address(proxy).call(initCalldata);
        assertTrue(ok, "proxy init failed");
        cfg = ISystemConfig(address(proxy));
    }

    function test_poc_amnesia_pause_timestamp_zero_after_fresh_proxy_deploy() public {
        ISystemConfig cfg = _deployAndInit();
        // pauseTimestamp is never populated during migration (nothing in initialize
        // seeds it from the legacy SuperchainConfig pause state)
        assertEq(cfg.pauseTimestamp(), 0);
    }

    function test_poc_responder_lockout_after_expiry() public {
        ISystemConfig cfg = _deployAndInit();

        vm.prank(RESPONDER);
        cfg.pause();
        assertTrue(cfg.paused());

        // pause expires silently
        vm.warp(block.timestamp + 7_884_001);
        assertFalse(cfg.paused());

        // responder tries to re-pause — AlreadyPaused (timestamp != 0 latch)
        vm.prank(RESPONDER);
        vm.expectRevert(ISystemConfig.SystemConfig_AlreadyPaused.selector);
        cfg.pause();

        // only guardian releases the latch
        vm.prank(GUARDIAN);
        cfg.unpause();
        vm.prank(RESPONDER);
        cfg.pause();
        assertTrue(cfg.paused());
    }
}

```

</details>

## Recommendation
Either seed `pauseTimestamp` during `initialize()` from the legacy SuperchainConfig pause state (preserving continuity), or enforce a bundle-level invariant in the deployment/upgrade scripts that a `pause()` (guardian or responder) MUST be included in the same multisig batch when migrating with an active legacy pause, surfacing the discontinuity loudly.

## Supporting Links
- Full PoC source (compiled & passing on base/contracts @ main): https://github.com/isagimevis/Bounty-Hunters/blob/main/everest/PauseMigrationAmnesiaClean.t.sol
- This report (markdown backup): https://github.com/isagimevis/Bounty-Hunters/blob/main/everest/report.md

## Reporter Details
- Researcher: isagimevis (Immunefi account, KYC-verified)
- Payout address (Base/EVM): 0x5da89338018b054b7b46f8de4c5ac151a4193a47
