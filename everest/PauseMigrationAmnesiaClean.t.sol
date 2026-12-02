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
