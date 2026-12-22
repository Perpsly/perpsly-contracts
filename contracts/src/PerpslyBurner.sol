// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import {IFactory} from "./Types.sol";
import {Buyback, ILaunchToken} from "./Buyback.sol";

/// @title PerpslyBurner
/// @notice Receives a tenth of the fees of every FeeVault. Its HYPE has one way out: buying PERPSLY,
/// which is burned. It has no owner and no setter. The factory creates it, so the two know each other
/// from the start, and the token's address is fixed before PERPSLY itself launches.
contract PerpslyBurner is Buyback {
    constructor(address router_, address lens_, address perpsly) Buyback(router_, lens_) {
        factory = IFactory(msg.sender);
        token = ILaunchToken(perpsly);
    }

    function buybackPot() public view override returns (uint256) {
        return address(this).balance;
    }
}
