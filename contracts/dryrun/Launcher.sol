// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import {Montra} from "./Montra.sol";

/// @dev Local forks only. Launches and trades tokens on Montra for the bot's rehearsal.
contract Launcher {
    receive() external payable {}

    function tokenAt(bytes32 salt) external view returns (address) {
        return Montra.TERMS.predictToken(address(this), salt, 0);
    }

    function launch(bytes32 salt, address feeTo) external returns (address) {
        return Montra.launch(salt, feeTo);
    }

    function trade(address token, bool isBuy, uint256 amount) external returns (uint256) {
        return Montra.trade(token, isBuy, amount, address(this));
    }
}
