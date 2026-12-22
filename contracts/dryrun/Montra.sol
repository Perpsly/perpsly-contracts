// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import {PoolKey, ExactIn, ILaunchRouter, ILaunchHook} from "../src/FeeVault.sol";

struct Socials {
    string telegram;
    string twitter;
    string discord;
    string website;
    string extra;
}

struct Profile {
    string logo;
    string description;
    Socials socials;
}

struct Permit {
    uint256 deadline;
    uint8 v;
    bytes32 r;
    bytes32 s;
}

struct LaunchParams {
    string name;
    string symbol;
    string metadataURI;
    Profile profile;
    uint256 configId;
    uint256 supply;
    bytes32 salt;
    address[] feeRecipients;
    uint16[] feeShares;
    uint256 firstBuyAmount;
    uint256 firstBuyMinOut;
    Permit permit;
}

struct Choice {
    address quote;
    uint8 epoch;
    uint8 shape;
    uint8 tier;
    uint8 window;
    int24 openTick;
    uint24 slackTicks;
    bytes32 ext;
}

interface IMontraFactory {
    function launchWith(LaunchParams calldata p, Choice calldata c) external payable returns (address, bytes32);
}

interface ITerms {
    function predictToken(address sender, bytes32 salt, uint8 shape) external view returns (address);
    function EPOCH() external view returns (uint8);
    function quote(address a)
        external
        view
        returns (
            uint16 menuId,
            int24 openTick,
            int24 centreTick,
            uint40 movedAt,
            uint8 status,
            uint8 railId,
            uint128 pushFloor
        );
}

interface IToken {
    function balanceOf(address a) external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function approve(address a, uint256 v) external returns (bool);
    function poolId() external view returns (bytes32);
    function hook() external view returns (address);
    function creator() external view returns (address);
}

/// @dev Live Montra contracts on Elysium, with just enough of their interface to launch and trade.
library Montra {
    IMontraFactory constant FACTORY = IMontraFactory(0x38D3ef3A06D18fA3286Fb5dEAfe611be725fcD15);
    ITerms constant TERMS = ITerms(0xc2085DbDFf6b356ed3ACDe98348cf76b5f7A4cC3);
    ILaunchRouter constant ROUTER = ILaunchRouter(0xc6E9a8E1a99023B67067B8A3605403b8d7B3A157);
    address constant LENS = 0xb4c202910C40C3A83F6C55683460790AaEc487d4;

    function launch(bytes32 salt, address feeTo) internal returns (address token) {
        (, int24 openTick,,,,,) = TERMS.quote(address(0));
        LaunchParams memory p;
        p.name = "Perpsly Dry Run";
        p.symbol = "DRY";
        p.salt = salt;
        p.feeRecipients = new address[](1);
        p.feeShares = new uint16[](1);
        p.feeRecipients[0] = feeTo;
        p.feeShares[0] = 10_000;
        // tier 0 is the 1% fee, window 0 is no anti-snipe
        (token,) = FACTORY.launchWith(p, Choice(address(0), TERMS.EPOCH(), 0, 0, 0, openTick, 200, 0));
    }

    function trade(address token, bool isBuy, uint256 amount, address to) internal returns (uint256) {
        PoolKey memory k = ILaunchHook(IToken(token).hook()).poolKey(IToken(token).poolId());
        if (!isBuy) IToken(token).approve(address(ROUTER), amount);
        return ROUTER.swapExactIn{value: isBuy ? amount : 0}(ExactIn(k, isBuy, uint128(amount), 0, to, block.timestamp));
    }
}
