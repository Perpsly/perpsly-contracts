// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import {Config} from "../src/Types.sol";

interface IOwned {
    function owner() external view returns (address);
    function operator() external view returns (address);
}

interface IArbSysExit {
    function withdrawEth(address destination) external payable returns (uint256);
}

/// @title ReturnVault
/// @notice Stands in for FeeVault in the mainnet test, so the money comes back to the tester instead of
/// buying a token. It can pay two addresses only: the factory's owner, and this test's TradeVault.
contract ReturnVault {
    IOwned public factory;
    address public peer;

    event Bridged(uint256 amount, uint256 position);

    constructor() {
        peer = address(this);
    }

    receive() external payable {}

    function init(Config calldata, address peer_) external {
        require(peer == address(0), "init");
        factory = IOwned(msg.sender);
        peer = peer_;
    }

    /// Anyone may call it; it always pays the owner.
    function sweep() external {
        (bool ok,) = factory.owner().call{value: address(this).balance}("");
        require(ok, "owner");
    }

    /// The same call FeeVault.bridge makes.
    function bridge(uint256 amount) external {
        require(msg.sender == factory.operator(), "bot");
        emit Bridged(amount, IArbSysExit(address(100)).withdrawEth{value: amount}(peer));
    }
}
