// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

/// @dev The cheatcodes these tests use, declared here so the project has no dependencies.
interface Vm {
    struct Log {
        bytes32[] topics;
        bytes data;
        address emitter;
    }
    function createSelectFork(string calldata url) external returns (uint256);
    function prank(address a) external;
    function prank(address a, address origin) external;
    function startPrank(address a) external;
    function stopPrank() external;
    function deal(address a, uint256 v) external;
    function warp(uint256 t) external;
    function etch(address a, bytes calldata code) external;
    function mockCall(address a, bytes calldata data, bytes calldata ret) external;
    function expectRevert() external;
    function expectRevert(bytes4 sel) external;
    function expectRevert(bytes calldata data) external;
    function recordLogs() external;
    function getRecordedLogs() external returns (Log[] memory);
}

abstract contract T {
    Vm constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    event log_named_uint(string k, uint256 v);
    event log_named_address(string k, address v);

    function eq(uint256 a, uint256 b, string memory m) internal {
        if (a != b) {
            emit log_named_uint("got", a);
            emit log_named_uint("want", b);
            revert(m);
        }
    }

    function near(uint256 a, uint256 b, uint256 bps, string memory m) internal {
        uint256 d = a > b ? a - b : b - a;
        if (d * 10_000 > b * bps) {
            emit log_named_uint("got", a);
            emit log_named_uint("want", b);
            revert(m);
        }
    }
}
