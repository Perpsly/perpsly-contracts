// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

/// @notice The parts of a Relay order the bot fills in from a quote. Who is paid is not one of them.
struct RelayOrder {
    uint256 salt;
    uint256 amount; // USDC sent, 1e6
    uint256 minOut; // USDC the account must receive, 1e8
    uint256 expectedOut; // 1e8
    uint32 deadline;
}

interface IRelayRoute {
    function send(address account, RelayOrder calldata o) external payable returns (bytes32 id);
}

interface IToken {
    function balanceOf(address a) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function approve(address to, uint256 amount) external returns (bool);
}

interface IWrapped is IToken {
    function deposit() external payable;
}

interface IPool {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function observe(uint32[] calldata ago) external view returns (int56[] memory ticks, uint160[] memory);
    function swap(address to, bool zeroForOne, int256 amount, uint160 limit, bytes calldata data)
        external
        returns (int256, int256);
}

interface IDepository {
    function depositErc20(address depositor, address token, uint256 amount, bytes32 id) external;
}

/// @title RelayRoute
/// @notice Elysium: swaps a vault's HYPE to USDC and sends it through Relay to one HyperCore account,
/// in seconds instead of the official bridge's day. Relay's deposit contract knows an order only by
/// its hash, so the hash is built here, from terms that name the account. An order that pays anyone
/// else cannot be made. Holds nothing between calls.
contract RelayRoute is IRelayRoute {
    uint256 public constant MAX_AMOUNT = 1_000e6; // one order at most, since a stuck one may be lost
    uint256 public constant MAX_COST_BPS = 300; // between the USDC sent and the least received
    uint256 public constant ACTIVATION = 1.05e8; // HyperCore charges a new account 1 USDC
    uint32 public constant WINDOW = 10 minutes; // the pool's average price over this long
    uint256 public constant MAX_SWAP_BPS = 200; // swap fee and price impact, against that average
    uint160 constant MAX_SQRT_PRICE = 1461446703485210103287273052203988822378723970341;

    IDepository public immutable depository;
    IPool public immutable pool; // USDC/WHYPE
    IToken public immutable usdc;
    IWrapped public immutable whype;
    address public immutable solver; // Relay's own, on Base
    address public immutable refunder; // the contract Relay pays refunds on Elysium through

    // EIP-712 struct hashes, as in Relay's settlement SDK, order version v1
    string constant FEE =
        "Fee(string recipientChainId,bytes recipient,string currencyChainId,bytes currency,uint256 amount)";
    string constant PAY = "InputPayment(string chainId,bytes currency,uint256 amount,uint256 weight)";
    string constant REFUND =
        "InputRefund(string chainId,bytes recipient,bytes currency,uint256 minimumAmount,uint32 deadline,bytes extraData)";
    string constant OUT_PAY =
        "OutputPayment(bytes recipient,bytes currency,uint256 minimumAmount,uint256 expectedAmount)";
    string constant INPUT = "Input(InputPayment payment,InputRefund[] refunds)";
    string constant OUTPUT =
        "Output(string chainId,OutputPayment[] payments,uint32 deadline,bytes[] calls,bytes extraData)";
    string constant ORDER =
        "Order(string version,string solverChainId,address solver,uint256 salt,Input[] inputs,Output output,Fee[] fees)";

    bytes32 constant ELYSIUM = keccak256("elysium");
    bytes32 constant HYPERLIQUID = keccak256("hyperliquid");
    bytes32 constant EMPTY = keccak256("");
    bytes16 constant PERP_USDC = 0x00000000000000000000000000000000;
    bytes16 constant SPOT_USDC = 0x6d1e7cde53ba9467b783cb7c530ce054;

    mapping(bytes32 => bool) public used;

    event Sent(address indexed vault, address indexed account, uint256 usdc, uint256 hypeSpent, bytes32 id);

    error BadOrder();
    error BadPrice();
    error NotPool();

    constructor(address depository_, address pool_, address solver_, address refunder_) {
        depository = IDepository(depository_);
        pool = IPool(pool_);
        usdc = IToken(IPool(pool_).token0());
        whype = IWrapped(IPool(pool_).token1());
        solver = solver_;
        refunder = refunder_;
    }

    /// @notice Send exactly `o.amount` of USDC to `account` on HyperCore. The caller pays in HYPE, or in USDC
    /// moved here just before (an earlier order's refund), and gets back what was not needed. Relay
    /// refunds the caller if it cannot deliver.
    function send(address account, RelayOrder calldata o) external payable returns (bytes32 id) {
        if (o.amount == 0 || o.amount > MAX_AMOUNT || o.expectedOut < o.minOut) revert BadOrder();
        if (o.minOut + ACTIVATION < o.amount * (10_000 - MAX_COST_BPS) / 100) revert BadOrder();
        if (o.deadline <= block.timestamp || o.deadline > block.timestamp + 8 days) revert BadOrder();

        uint256 held = usdc.balanceOf(address(this));
        uint256 spent;
        if (held < o.amount) spent = _buy(o.amount - held);
        else if (held > o.amount) require(usdc.transfer(msg.sender, held - o.amount), "usdc");

        id = orderId(msg.sender, account, o);
        if (used[id]) revert BadOrder(); // Relay fills an order once
        used[id] = true;
        require(usdc.approve(address(depository), o.amount), "approve");
        depository.depositErc20(msg.sender, address(usdc), o.amount, id);
        emit Sent(msg.sender, account, o.amount, spent, id);

        (bool ok,) = msg.sender.call{value: address(this).balance}("");
        require(ok, "change");
    }

    function _buy(uint256 amount) private returns (uint256 spent) {
        uint256 most = amount * averagePrice() / 1e18 * (10_000 + MAX_SWAP_BPS) / 10_000;
        (int256 got, int256 paid) = pool.swap(address(this), false, -int256(amount), MAX_SQRT_PRICE - 1, "");
        spent = uint256(paid);
        if (got != -int256(amount) || spent > most) revert BadPrice();
    }

    /// @dev Only the pool, and only while it runs the swap above, since it calls back whoever swaps.
    function uniswapV3SwapCallback(int256, int256 owed, bytes calldata) external {
        if (msg.sender != address(pool)) revert NotPool();
        whype.deposit{value: uint256(owed)}();
        require(whype.transfer(address(pool), uint256(owed)), "whype");
    }

    /// @notice HYPE wei per unit of USDC (1e-6 dollars), times 1e18: the pool's average over WINDOW.
    function averagePrice() public view returns (uint256) {
        uint32[] memory ago = new uint32[](2);
        ago[0] = WINDOW;
        (int56[] memory ticks,) = pool.observe(ago);
        int256 tick = int256(ticks[1] - ticks[0]) / int256(uint256(WINDOW));
        // HYPE has 12 more decimals than USDC, so this is far above zero at any price worth trading at
        if (tick <= 0 || tick > 400_000) revert BadPrice();
        // 1.0001 ** tick, 64 fractional bits
        uint256 r = 1 << 64;
        uint256 b = 18448588748116922571;
        for (uint256 n = uint256(tick); n != 0; n >>= 1) {
            if (n & 1 != 0) r = r * b >> 64;
            b = b * b >> 64;
        }
        return r * 1e18 >> 64;
    }

    /// @notice The id under which Relay knows this order.
    function orderId(address vault, address account, RelayOrder calldata o) public view returns (bytes32) {
        bytes32 payment = keccak256(
            abi.encode(keccak256(bytes(PAY)), ELYSIUM, keccak256(abi.encodePacked(usdc)), o.amount, uint256(1))
        );
        bytes32 refunds = keccak256(
            abi.encode(
                _refund(
                    ELYSIUM,
                    abi.encodePacked(vault),
                    abi.encodePacked(usdc),
                    o.deadline,
                    keccak256(abi.encode(refunder))
                ),
                _refund(HYPERLIQUID, abi.encodePacked(account), abi.encodePacked(PERP_USDC), o.deadline, EMPTY)
            )
        );
        bytes32 input = keccak256(abi.encode(keccak256(abi.encodePacked(INPUT, PAY, REFUND)), payment, refunds));
        bytes32 paid = keccak256(
            abi.encode(
                keccak256(bytes(OUT_PAY)),
                keccak256(abi.encodePacked(account)),
                keccak256(abi.encodePacked(SPOT_USDC)),
                o.minOut,
                o.expectedOut
            )
        );
        bytes32 output = keccak256(
            abi.encode(
                keccak256(abi.encodePacked(OUTPUT, OUT_PAY)),
                HYPERLIQUID,
                keccak256(abi.encode(paid)),
                o.deadline,
                EMPTY, // no calls
                EMPTY
            )
        );
        return keccak256(
            abi.encode(
                keccak256(abi.encodePacked(ORDER, FEE, INPUT, PAY, REFUND, OUTPUT, OUT_PAY)),
                keccak256("v1"),
                keccak256("base"),
                solver,
                o.salt,
                keccak256(abi.encode(input)),
                output,
                EMPTY // no fees to anyone else
            )
        );
    }

    function _refund(bytes32 chain, bytes memory to, bytes memory currency, uint32 deadline, bytes32 extra)
        private
        pure
        returns (bytes32)
    {
        return keccak256(
            abi.encode(keccak256(bytes(REFUND)), chain, keccak256(to), keccak256(currency), uint256(0), deadline, extra)
        );
    }
}
