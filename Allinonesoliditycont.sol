// SPDX-License-Identifier: MIT
pragma solidity ^0.6.12;
pragma experimental ABIEncoderV2;

// All imports pinned to OpenZeppelin v3.4
import "https://github.com/OpenZeppelin/openzeppelin-contracts/blob/release-v3.4/contracts/math/SafeMath.sol";
import "https://github.com/OpenZeppelin/openzeppelin-contracts/blob/release-v3.4/contracts/token/ERC20/IERC20.sol";
import "https://github.com/OpenZeppelin/openzeppelin-contracts/blob/release-v3.4/contracts/token/ERC20/SafeERC20.sol";
import "https://github.com/OpenZeppelin/openzeppelin-contracts/blob/release-v3.4/contracts/access/Ownable.sol";
import "https://github.com/OpenZeppelin/openzeppelin-contracts/blob/release-v3.4/contracts/utils/ReentrancyGuard.sol";

interface IUniswapV2Router02 {
    function swapExactTokensForTokens(
        uint amountIn,
        uint amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external returns (uint[] memory);

    function getAmountsOut(uint amountIn, address[] calldata path) external view returns (uint[] memory);
}

interface IWETH {
    function deposit() external payable;
    function withdraw(uint wad) external;
    function approve(address guy, uint wad) external returns (bool);
    function balanceOf(address owner) external view returns (uint);
}

interface ILendingPool {
    function flashLoan(
        address receiverAddress,
        address[] calldata assets,
        uint256[] calldata amounts,
        uint256[] calldata modes,
        address onBehalfOf,
        bytes calldata params,
        uint16 referralCode
    ) external;
}

interface IFlashLoanReceiver {
    function executeOperation(
        address[] calldata assets,
        uint256[] calldata amounts,
        uint256[] calldata premiums,
        address initiator,
        bytes calldata params
    ) external returns (bool);
}

contract FlashbotsAllInOne is IFlashLoanReceiver, Ownable, ReentrancyGuard {
    using SafeMath for uint256;
    using SafeERC20 for IERC20;

    event ArbitrageExecuted(
        address indexed executor,
        address routerBuy,
        address routerSell,
        address tokenIn,
        address tokenOut,
        uint256 profit
    );

    // Mainnet constants
    address public constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address public constant UNISWAP = 0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D;
    address public constant SUSHISWAP = 0xd9e1cE17f2641f24aE83637ab66a2cca9C378B9F;
    address public constant AAVE_LENDING_POOL = 0x7d2768dE32b0b80b7a3454c06BdAc94A69DDc7A9;

    // Config & state
    address[] public tokenPairs;       // [tokenA, tokenB, tokenC, tokenD, ...]
    uint256 public maxGasPrice = 120 gwei;
    bool public paused = false;

    // Use contract-level constant for minimum profit threshold (reduces stack pressure)
    uint256 public constant MIN_PROFIT_BPS = 50; // 0.50%

    // Small fixed storage paths to avoid stack-too-deep
    address[3] private pathBuy;
    address[3] private pathSell;

    constructor() public {}

    // Allow contract to receive ETH; auto-wrap to WETH for convenience
    receive() external payable {
        if (msg.value > 0) {
            IWETH(WETH).deposit{value: msg.value}();
        }
    }

    modifier underMaxGas() {
        require(tx.gasprice <= maxGasPrice, "Gas price too high");
        _;
    }

    modifier notPaused() {
        require(!paused, "Arbitrage paused");
        _;
    }

    // -------------------------
    // Admin
    // -------------------------
    function setMaxGasPrice(uint256 _gasPrice) external onlyOwner {
        maxGasPrice = _gasPrice;
    }

    function pauseArb(bool _paused) external onlyOwner {
        paused = _paused;
    }

    function addTokenPair(address tokenA, address tokenB) external onlyOwner {
        tokenPairs.push(tokenA);
        tokenPairs.push(tokenB);
    }

    function removeLastPair() external onlyOwner {
        require(tokenPairs.length >= 2, "no pair");
        tokenPairs.pop();
        tokenPairs.pop();
    }

    function tokenPairsLength() external view returns (uint256) {
        return tokenPairs.length;
    }

    // -------------------------
    // Internal helpers
    // -------------------------
    function _safeApprove(address token, address spender) internal {
        if (IERC20(token).allowance(address(this), spender) == 0) {
            IERC20(token).approve(spender, uint256(-1));
        }
    }

    function _swapRouter(
        address router,
        uint256 amountIn,
        address[] memory path,
        uint256 amountOutMin
    ) internal returns (uint256) {
        uint256 before = IERC20(path[path.length - 1]).balanceOf(address(this));
        _safeApprove(path[0], router);
        IUniswapV2Router02(router).swapExactTokensForTokens(
            amountIn,
            amountOutMin,
            path,
            address(this),
            block.timestamp + 30
        );
        return IERC20(path[path.length - 1]).balanceOf(address(this)).sub(before);
    }

    // Convert fixed storage array (3) -> dynamic memory array (3)
    function _toMemory(address[3] storage arr) internal view returns (address[] memory result) {
        result = new address[](3);
        result[0] = arr[0];
        result[1] = arr[1];
        result[2] = arr[2];
    }

    // -------------------------
    // Simulation (view-only)
    // -------------------------
    // Returns estimated profit (in tokenIn units) without executing swaps
    function simulateArbitrageView(address tokenIn, address tokenOut, uint256 capital) public view returns (uint256 profit) {
        address[] memory pathBuyMem = new address[](3);
        pathBuyMem[0] = tokenIn;
        pathBuyMem[1] = WETH;
        pathBuyMem[2] = tokenOut;

        address[] memory pathSellMem = new address[](3);
        pathSellMem[0] = tokenOut;
        pathSellMem[1] = WETH;
        pathSellMem[2] = tokenIn;

        // Uniswap -> Sushi
        try IUniswapV2Router02(UNISWAP).getAmountsOut(capital, pathBuyMem) returns (uint256[] memory amountsBuy) {
            try IUniswapV2Router02(SUSHISWAP).getAmountsOut(amountsBuy[amountsBuy.length - 1], pathSellMem) returns (uint256[] memory amountsSell) {
                uint256 finalOut = amountsSell[amountsSell.length - 1];
                if (finalOut > capital) profit = finalOut.sub(capital);
            } catch {}
        } catch {}

        // Sushi -> Uniswap (reverse)
        try IUniswapV2Router02(SUSHISWAP).getAmountsOut(capital, pathBuyMem) returns (uint256[] memory amountsBuyRev) {
            try IUniswapV2Router02(UNISWAP).getAmountsOut(amountsBuyRev[amountsBuyRev.length - 1], pathSellMem) returns (uint256[] memory amountsSellRev) {
                uint256 finalOutRev = amountsSellRev[amountsSellRev.length - 1];
                if (finalOutRev > capital && finalOutRev.sub(capital) > profit) profit = finalOutRev.sub(capital);
            } catch {}
        } catch {}
    }

    // -------------------------
    // Core execution helpers
    // -------------------------
    // Check viability (uses routers' getAmountsOut). Returns two arrays if viable, or empty arrays otherwise.
    function _checkArbitrageViability(
        address routerBuy,
        address routerSell,
        uint256 capital,
        address[] memory pathBuyMem,
        address[] memory pathSellMem
    ) internal view returns (uint256[] memory amountsBuy, uint256[] memory amountsSell) {
        try IUniswapV2Router02(routerBuy).getAmountsOut(capital, pathBuyMem) returns (uint256[] memory _amountsBuy) {
            try IUniswapV2Router02(routerSell).getAmountsOut(_amountsBuy[_amountsBuy.length - 1], pathSellMem) returns (uint256[] memory _amountsSell) {
                uint256 finalOut = _amountsSell[_amountsSell.length - 1];
                uint256 minProfit = capital.mul(MIN_PROFIT_BPS).div(10000);
                if (finalOut > capital.add(minProfit)) {
                    amountsBuy = _amountsBuy;
                    amountsSell = _amountsSell;
                }
            } catch {}
        } catch {}
    }

    // Perform the buy swap using storage pathBuy (reduces parameters)
    function _performBuy(address routerBuy, uint256 amountIn, uint256 amountOutMin) internal returns (uint256 bought) {
        // convert storage pathBuy to memory and reuse
        address[] memory path = _toMemory(pathBuy);
        bought = _swapRouter(routerBuy, amountIn, path, amountOutMin);
    }

    // Perform the sell swap using storage pathSell (reduces parameters)
    function _performSell(address routerSell, uint256 amountIn, uint256 amountOutMin) internal returns (uint256 finalReceived) {
        address[] memory path = _toMemory(pathSell);
        finalReceived = _swapRouter(routerSell, amountIn, path, amountOutMin);
    }

    // Execute swaps and return realized profit (in tokenIn units).
    // This function no longer takes path arrays as parameters, reducing stack pressure.
    function _executeArbitrageSwaps(
        address routerBuy,
        address routerSell,
        uint256 capital,
        uint256[] memory amountsBuy,
        uint256[] memory amountsSell
    ) internal returns (uint256) {
        // Conservative min-outs (0.5% cushion)
        uint256 minOutBuy = amountsBuy[amountsBuy.length - 1].mul(9950).div(10000);
        uint256 bought = _performBuy(routerBuy, capital, minOutBuy);

        uint256 minOutSell = amountsSell[amountsSell.length - 1].mul(9950).div(10000);
        uint256 finalReceived = _performSell(routerSell, bought, minOutSell);

        uint256 minProfit = capital.mul(MIN_PROFIT_BPS).div(10000);
        if (finalReceived > capital.add(minProfit)) {
            uint256 profit = finalReceived.sub(capital);

            // Emit using locals to reduce stack pressure
            address _executor = msg.sender;
            address _routerBuy = routerBuy;
            address _routerSell = routerSell;
            address _tokenIn = pathBuy[0];
            address _tokenOut = pathSell[2];
            uint256 _profit = profit;

            emit ArbitrageExecuted(_executor, _routerBuy, _routerSell, _tokenIn, _tokenOut, _profit);
            return profit;
        }
        return 0;
    }

    // Wrapper: check viability then execute if viable
    function _tryArbitrage(
        address routerBuy,
        address routerSell,
        address tokenIn,
        address tokenOut,
        uint256 capital
    ) internal returns (uint256 profit) {
        // set storage paths (cheap writes)
        pathBuy[0] = tokenIn; pathBuy[1] = WETH; pathBuy[2] = tokenOut;
        pathSell[0] = tokenOut; pathSell[1] = WETH; pathSell[2] = tokenIn;

        address[] memory pathBuyMem = _toMemory(pathBuy);
        address[] memory pathSellMem = _toMemory(pathSell);

        (uint256[] memory amountsBuy, uint256[] memory amountsSell) = _checkArbitrageViability(
            routerBuy, routerSell, capital, pathBuyMem, pathSellMem
        );

        if (amountsBuy.length == 0) return 0; // not viable

        profit = _executeArbitrageSwaps(
            routerBuy, routerSell, capital, amountsBuy, amountsSell
        );
    }

    // Public simulate function (calls view helper)
    function simulateArbitrage(address tokenIn, address tokenOut, uint256 capital) external view returns (uint256) {
        return simulateArbitrageView(tokenIn, tokenOut, capital);
    }

    // -------------------------
    // Flashloan entry points
    // -------------------------
    function startFlashloan(address token, uint256 amount) external onlyOwner underMaxGas notPaused {
        require(token != address(0) && amount > 0, "Invalid input");

        address[] memory assets = new address[](1);  // ✅ Allocate memory
        uint256[] memory amounts = new uint256[](1);  // ✅ Allocate memory
        uint256[] memory modes = new uint256[](1);    // ✅ Allocate memory

        assets[0] = token;
        amounts[0] = amount;
        modes[0] = 0;

        ILendingPool(AAVE_LENDING_POOL).flashLoan(
            address(this),
            assets,
            amounts,
            modes,
            address(this),
            "",
            0
        );
    }

    // Called by Aave after funds are provided
    function executeOperation(
        address[] calldata assets,
        uint256[] calldata amounts,
        uint256[] calldata premiums,
        address, // initiator
        bytes calldata // params
    ) external override nonReentrant returns (bool) {
        require(msg.sender == AAVE_LENDING_POOL, "Unauthorized");
        require(!paused, "Arbitrage paused");

        uint256 capital = amounts[0];
        address tokenIn = assets[0];

        uint256 pairsCount = tokenPairs.length / 2;
        for (uint256 i = 0; i < pairsCount; i++) {
            address tokenOut = tokenPairs[i * 2 + 1];
            // try both directions; the _tryArbitrage internally uses MIN_PROFIT_BPS
            _tryArbitrage(UNISWAP, SUSHISWAP, tokenIn, tokenOut, capital);
            _tryArbitrage(SUSHISWAP, UNISWAP, tokenIn, tokenOut, capital);
        }

        // repay
        uint256 totalOwed = capital.add(premiums[0]);
        IERC20(tokenIn).safeTransfer(AAVE_LENDING_POOL, totalOwed);

        return true;
    }

    // -------------------------
    // Withdraw helpers
    // -------------------------
    function withdrawETH() external onlyOwner {
        uint256 wethBal = IERC20(WETH).balanceOf(address(this));
        if (wethBal > 0) {
            IWETH(WETH).withdraw(wethBal);
        }
        uint256 ethBal = address(this).balance;
        if (ethBal > 0) {
            (bool ok, ) = owner().call{value: ethBal}("");
            require(ok, "ETH transfer failed");
        }
    }

    function withdrawToken(address token) external onlyOwner {
        uint256 bal = IERC20(token).balanceOf(address(this));
        if (bal > 0) {
            IERC20(token).safeTransfer(owner(), bal);
        }
    }
}
