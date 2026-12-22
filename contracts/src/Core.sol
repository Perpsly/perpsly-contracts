// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

/// @title Core
/// @notice HyperCore as a contract sees it: read precompiles, and actions through CoreWriter.
library Core {
    address constant WRITER = 0x3333333333333333333333333333333333333333;
    address constant HYPE_SYSTEM = 0x2222222222222222222222222222222222222222;
    uint64 constant USDC = 0;
    uint64 constant HYPE = 150;
    uint32 constant HYPE_PERP = 159;
    uint32 constant HYPE_SPOT_ASSET = 10107;
    uint8 constant IOC = 3;

    struct Position {
        int64 szi;
        uint64 entryNtl;
        int64 isolatedRawUsd;
        uint32 leverage;
        bool isIsolated;
    }

    struct PerpInfo {
        string coin;
        uint32 marginTableId;
        uint8 szDecimals;
        uint8 maxLeverage;
        bool onlyIsolated;
    }

    // Reads

    function _read(uint160 at, bytes memory arg) private view returns (bytes memory r) {
        bool ok;
        (ok, r) = address(at).staticcall(arg);
        require(ok && r.length != 0, "precompile");
    }

    function position(address user, uint32 perp) internal view returns (Position memory) {
        return abi.decode(_read(0x813, abi.encode(user, perp)), (Position));
    }

    /// Spendable balance, in the token's 8 wei decimals.
    function spotFree(address user, uint64 token) internal view returns (uint64) {
        (uint64 total, uint64 hold,) = abi.decode(_read(0x801, abi.encode(user, token)), (uint64, uint64, uint64));
        return total > hold ? total - hold : 0;
    }

    function info(uint32 perp) internal view returns (PerpInfo memory) {
        return abi.decode(_read(0x80a, abi.encode(perp)), (PerpInfo));
    }

    function exists(address user) internal view returns (bool) {
        return abi.decode(_read(0x810, abi.encode(user)), (bool));
    }

    /// Oracle price as 1e8 * dollars.
    function oracle(uint32 perp, uint8 szDecimals) internal view returns (uint256) {
        return uint256(abi.decode(_read(0x807, abi.encode(perp)), (uint64))) * 10 ** (2 + szDecimals);
    }

    // Writes. CoreWriter never reverts for an action HyperCore will refuse, so callers must
    // treat each of these as a request and read the outcome back later.

    function _send(uint24 action, bytes memory data) private {
        (bool ok,) =
            WRITER.call(abi.encodeWithSignature("sendRawAction(bytes)", abi.encodePacked(uint8(1), action, data)));
        require(ok, "corewriter");
    }

    function order(uint32 asset, bool isBuy, uint64 px, uint64 sz, bool reduceOnly) internal {
        _send(1, abi.encode(asset, isBuy, px, sz, reduceOnly, IOC, uint128(0)));
    }

    function spotSend(address to, uint64 token, uint64 amount) internal {
        _send(6, abi.encode(to, token, amount));
    }

    function setAgent(address agent) internal {
        _send(9, abi.encode(agent, ""));
    }

    function setUnified(address self) internal {
        _send(16, abi.encode(self, uint8(2)));
    }
}
