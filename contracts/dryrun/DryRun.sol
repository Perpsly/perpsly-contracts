// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import {Montra, IToken} from "./Montra.sol";
import {Config, Market, Strategy} from "../src/Types.sol";
import {Core} from "../src/Core.sol";
import {PerpslyFactory} from "../src/PerpslyFactory.sol";
import {FeeVault} from "../src/FeeVault.sol";
import {TradeVault} from "../src/TradeVault.sol";
import {RelayRoute, RelayOrder} from "../src/RelayRoute.sol";

/// Never deployed. Sent as eth_call init code, so a live node runs the whole path against real
/// state and real precompiles, answers with the numbers, and keeps nothing.
contract DryRunElysium {
    constructor() payable {
        PerpslyFactory f = new PerpslyFactory(
            address(new FeeVault(address(Montra.ROUTER), Montra.LENS)),
            address(1),
            address(this),
            address(this),
            address(9),
            address(
                new RelayRoute(
                    0x4cD00E387622C35bDDB9b4c962C136462338BC31,
                    0xD329b88BA62483918c3F6c9421178345cF9EEBc2,
                    0xf70da97812CB96acDF810712Aa562db8dfA3dbEF,
                    0x0729E2a4716d9f7dD17858d5d504426D228697f7
                )
            )
        );
        bytes32 salt = keccak256("perpsly dry run");
        Config memory c;
        c.creator = address(this);
        c.token = Montra.TERMS.predictToken(address(this), salt, 0);
        c.creatorBps = 1_500;
        c.markets = new Market[](1);
        c.strategy = Strategy(20, 20, 25, 4, 1);
        c.markets[0] = Market(159, true, 5, 100);
        (address feeVault,) = f.addressesOf(c);
        require(Montra.launch(salt, feeVault) == c.token, "token");
        uint256 bought = Montra.trade(c.token, true, msg.value, address(this));
        FeeVault v = FeeVault(payable(f.deploy(c)));
        uint256 got = v.collect();
        v.mark();
        uint256 price = v.markPrice();
        uint256 pot = v.tradePot();
        v.relay(RelayOrder(1, 6e6, 5.88e8, 6e8, uint32(block.timestamp + 7 days))); // the real pool and Relay deposit
        uint256 relayed = pot - v.tradePot();
        uint256 bridged = v.bridge(); // the real ArbSys
        bytes memory r =
            abi.encode(got, bridged, v.buybackPot(), bought, price, f.burner().balance, v.creatorPot(), relayed);
        assembly {
            return(add(r, 32), mload(r))
        }
    }
}

contract DryRunHyper {
    constructor() payable {
        PerpslyFactory f = new PerpslyFactory(
            address(1),
            address(new TradeVault(0xce59f8B65ad41C9DAE4c07A0571a39824bD92cff)),
            address(this),
            address(this),
            address(9),
            address(0)
        );
        Config memory c;
        c.creator = address(this);
        c.token = address(7);
        c.markets = new Market[](3);
        c.strategy = Strategy(20, 20, 25, 4, 1);
        c.markets[0] = Market(159, true, 5, 50);
        c.markets[1] = Market(10_002, true, 3, 30); // xyz:NVDA
        c.markets[2] = Market(10_052, false, 5, 20); // xyz:SP500
        TradeVault v = TradeVault(payable(f.deploy(c)));
        Core.Position memory p = Core.position(address(v), 159);
        // the real precompiles refuse to let an unactivated account through
        (bool started, bytes memory why) = address(v).call(abi.encodeCall(v.startSetup, (address(9))));
        require(!started && bytes4(why) == TradeVault.NotActivated.selector, "activation check");
        // a default account is cross margin, which finishSetup and open refuse
        require(!p.isIsolated, "default");
        (bool ok,) = address(v).call{value: msg.value}("");
        require(ok);
        uint256 ticket = v.homeToElysium(msg.value, 2 gwei); // the real inbox
        bytes memory r = abi.encode(
            Core.oracle(159, Core.info(159).szDecimals),
            Core.oracle(10_002, Core.info(10_002).szDecimals),
            Core.oracle(10_052, Core.info(10_052).szDecimals),
            uint256(p.leverage),
            v.exposure(),
            ticket,
            address(v).balance
        );
        assembly {
            return(add(r, 32), mload(r))
        }
    }
}
