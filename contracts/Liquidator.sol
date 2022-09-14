// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.6.10;

pragma experimental ABIEncoderV2;

// Import Compound components
import "./compound/CErc20.sol";
import "./compound/CEther.sol";
import "./compound/Comptroller.sol";
import "./compound/PriceOracle.sol";

// Import Uniswap components
import "./uniswap/UniswapV2Library.sol";
import "./uniswap/IUniswapV2Factory.sol";
import "./uniswap/IUniswapV2Router02.sol";
import "./uniswap/IUniswapV2Callee.sol";
import "./uniswap/IUniswapV2Pair.sol";
import "./uniswap/IWETH.sol"; 

contract Liquidator is IUniswapV2Callee {

    using SafeERC20 for IERC20;
 
    address payable public recipient;
    address public CETH;
    address public ETHER;
    address public WETH;
    address public ROUTER;
    address public FACTORY;

    Comptroller public comptroller;
    PriceOracle public priceOracle;

    uint public closeFact;
    uint public liqIncent;
  
    // Coefficient = (1 - 1/sqrt(1.02)) for 2% slippage. Multiply by 100000 to get integer
    uint constant private SLIPPAGE_THRESHOLD_FACT = 985;

    event Liquidation(
        address borrower,
        address repayCToken,
        address seizeCToken,
        uint loanAmount,
        uint seizeAmount,
        uint profit
    );

    event RevenueWithdrawn(
        address recipient,
        address token,
        uint amount
    );
   
    modifier onlyRecipient() {
        require(msg.sender == recipient,"Unauthorized");
        _;
    }

    constructor() public {
        recipient = msg.sender;
        ETHER = address(0);
        WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
        ROUTER = 0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D;
        FACTORY = 0x5C69bEe701ef814a2B6a3EDD4B1652CB9cc5aA6f;
    }

    receive() external payable {}

    function setComptroller(address _comptrollerAddress, address _cETH) external onlyRecipient {
        comptroller = Comptroller(_comptrollerAddress);
        priceOracle = PriceOracle(comptroller.oracle());
        closeFact = comptroller.closeFactorMantissa();
        liqIncent = comptroller.liquidationIncentiveMantissa();
        CETH = _cETH;
    }

    /**
     * Liquidate a Compound user with a flash swap, auto-computing liquidation amount
     *
     * @param _borrower (address): the Compound user to liquidate
     * @param _repayCToken (address): a CToken for which the user is in debt
     * @param _seizeCToken (address): a CToken for which the user has a supply balance
     */
	 function liquidate(address _borrower, address _repayCToken, address _seizeCToken) public {
        ( , uint liquidity, ) = comptroller.getAccountLiquidity(_borrower);
       
        if (liquidity != 0) revert("No Liquidity");
    
        uint repayMax = CErc20(_repayCToken).borrowBalanceCurrent(_borrower) * closeFact / uint(10**18);
        uint seizeMax = CErc20(_seizeCToken).balanceOfUnderlying(_borrower) * uint(10**18) / liqIncent;

        uint uPriceRepay = priceOracle.getUnderlyingPrice(_repayCToken);
        repayMax *= uPriceRepay;
        seizeMax *= priceOracle.getUnderlyingPrice(_seizeCToken);
      
        liquidateWAmount(_borrower, _repayCToken, _seizeCToken, ((repayMax < seizeMax) ? repayMax : seizeMax) / uPriceRepay);
    }

    /**
     * Liquidate a Compound user with a flash swap
     *
     * @param _borrower (address): the Compound user to liquidate
     * @param _repayCToken (address): a CToken for which the user is in debt
     * @param _seizeCToken (address): a CToken for which the user has a supply balance
     * @param _amount (uint): the amount (specified in units of _repayCToken.underlying) to flash loan and pay off
     */
    function liquidateWAmount(address _borrower, address _repayCToken, address _seizeCToken, uint _amount) internal {
        address pair;
        address repayUnderlying;
      
        if (_repayCToken == _seizeCToken || _seizeCToken == CETH) {
            if(_repayCToken != CETH){
            repayUnderlying = CErc20Storage(_repayCToken).underlying();
            pair = UniswapV2Library.pairFor(FACTORY, repayUnderlying, WETH);
            }
            else
            liquidationWithFundsInContract(_borrower, _amount);
        }
        else if (_repayCToken == CETH) {
            repayUnderlying = WETH;
            pair = UniswapV2Library.pairFor(FACTORY, WETH, CErc20Storage(_seizeCToken).underlying());
        }
        else {
            repayUnderlying = CErc20Storage(_repayCToken).underlying();
            uint maxBorrow;
            (maxBorrow, , pair) = UniswapV2Library.getReservesWithPair(FACTORY, repayUnderlying, CErc20Storage(_seizeCToken).underlying());

            if (_amount * 100000 > maxBorrow * SLIPPAGE_THRESHOLD_FACT) 
            pair = IUniswapV2Factory(FACTORY).getPair(repayUnderlying, WETH);
        }
        // Initiate flash swap
        bytes memory data = abi.encode(_borrower, _repayCToken, _seizeCToken);
        uint amount0 = IUniswapV2Pair(pair).token0() == repayUnderlying ? _amount : 0;
        uint amount1 = IUniswapV2Pair(pair).token1() == repayUnderlying ? _amount : 0;

        IUniswapV2Pair(pair).swap(amount0, amount1, address(this), data);
    }

    /**
     * The function that gets called in the middle of a flash swap
     *
     * @param sender (address): the caller of `swap()`
     * @param amount0 (uint): the amount of token0 being borrowed
     * @param amount1 (uint): the amount of token1 being borrowed
     * @param data (bytes): data passed through from the caller
     */
    function uniswapV2Call(address sender, uint amount0, uint amount1, bytes calldata data) override external {
        sender;
        // Unpack parameters sent from the `liquidate` function
        (address borrower, address repayCToken, address seizeCToken) = abi.decode(data, (address, address, address));

        address token0 = IUniswapV2Pair(msg.sender).token0();
        address token1 = IUniswapV2Pair(msg.sender).token1();
        require(msg.sender == IUniswapV2Factory(FACTORY).getPair(token0, token1));
     
        if (repayCToken == seizeCToken) {
            uint amount = amount0 != 0 ? amount0 : amount1;
            address estuary = amount0 != 0 ? token0 : token1;
            liquidationCaseOne(borrower, repayCToken, seizeCToken, estuary, amount);
            return;
        }

        if (repayCToken == CETH) {
            uint amount = amount0 != 0 ? amount0 : amount1;
            address estuary = amount0 != 0 ? token1 : token0;
            liquidationCaseTwo(borrower, repayCToken, seizeCToken, estuary, amount);
            return;
        }

        if (seizeCToken == CETH) {
            uint amount = amount0 != 0 ? amount0 : amount1;
            address source = amount0 != 0 ? token0 : token1;
            liquidationCaseThree(borrower, repayCToken, seizeCToken, source, amount);
            return;
        }

        uint amount;
        address source;
        address estuary;
        if (amount0 != 0) {
            amount = amount0;
            source = token0;
            estuary = token1;
        } else {
            amount = amount1;
            source = token1;
            estuary = token0;
        }
        liquidationCaseFour(borrower, repayCToken, seizeCToken, estuary, source, amount);
    }

    function liquidationCaseOne(
        address borrower, 
        address repayCToken, 
        address seizeCToken, 
        address estuary, 
        uint amount
    ) internal{
            
        if(repayCToken == CETH)
        // Convert WETH to ETH
        IWETH(WETH).withdraw(amount);

        if(seizeCToken != CETH)
        IERC20(estuary).safeApprove(repayCToken, amount);
        // Perform the liquidation 
        require(CErc20(repayCToken).liquidateBorrow(borrower, amount, seizeCToken) == 0, "liquidation failed");

        // Redeem cTokens for underlying ERC20
        CErc20(seizeCToken).redeem(IERC20(seizeCToken).balanceOf(address(this)));
        uint seizeAmount = IERC20(CErc20Storage(seizeCToken).underlying()).balanceOf(address(this));

        // Compute debt and pay back pair
        IERC20(estuary).transfer(msg.sender, (amount * 1000 / 997) + 1);
        address seizeU = CErc20Storage(seizeCToken).underlying();
            
        uint profit = IERC20(seizeU).balanceOf(address(this));
        withdraw(seizeU);

        emit Liquidation(borrower, repayCToken, seizeCToken, amount, seizeAmount, profit);
  
    }

    function liquidationCaseTwo(
        address borrower, 
        address repayCToken, 
        address seizeCToken, 
        address estuary, 
        uint amount
    ) internal {
        // Convert WETH to ETH
        IWETH(WETH).withdraw(amount);

        // Perform the liquidation
        CEther(repayCToken).liquidateBorrow{value: amount}(borrower, seizeCToken);

        // Redeem cTokens for underlying ERC20
        CErc20(seizeCToken).redeem(IERC20(seizeCToken).balanceOf(address(this)));
        uint seizeAmount = IERC20(CErc20Storage(seizeCToken).underlying()).balanceOf(address(this));
          
        // Compute debt and pay back pair
        (uint reserveOut, uint reserveIn) = UniswapV2Library.getReserves(FACTORY, WETH, estuary);
      
        IERC20(estuary).transfer(msg.sender, UniswapV2Library.getAmountIn(amount, reserveIn, reserveOut));

        address seizeU = CErc20Storage(seizeCToken).underlying();
        uint profit = IERC20(seizeU).balanceOf(address(this));
        withdraw(seizeU);

        emit Liquidation(borrower, repayCToken, seizeCToken, amount, seizeAmount, profit);
    }

    function liquidationCaseThree(
        address borrower, 
        address repayCToken, 
        address seizeCToken, 
        address source, 
        uint amount
    ) internal {
        // Perform the liquidation
        IERC20(source).safeApprove(repayCToken, amount);
        require(CErc20(repayCToken).liquidateBorrow(borrower, amount, seizeCToken) == 0,"liquidation failed");
         
        // Redeem cTokens for underlying ERC20 or ETH
        CEther(CETH).redeem(CEther(CETH).balanceOf(address(this)));
        uint seizeAmount = address(this).balance;

        // Convert ETH to WETH
        IWETH(WETH).deposit{value: address(this).balance}();
            
        // Compute debt and pay back pair
        (uint reserveOut, uint reserveIn) = UniswapV2Library.getReserves(FACTORY, source, WETH);
        IERC20(WETH).transfer(msg.sender, UniswapV2Library.getAmountIn(amount, reserveIn, reserveOut)); 
            
        IWETH(WETH).withdraw(IWETH(WETH).balanceOf(address(this)));
           
        uint profit = address(this).balance;
        withdraw(ETHER);

        emit Liquidation(borrower, repayCToken, seizeCToken, amount, seizeAmount, profit);
    }

    function liquidationCaseFour(
        address borrower, 
        address repayCToken, 
        address seizeCToken, 
        address estuary, 
        address source, 
        uint amount
    ) internal {
        uint profit;
        // Perform the liquidation
        IERC20(source).safeApprove(repayCToken, amount);
        CErc20(repayCToken).liquidateBorrow(borrower, amount, seizeCToken);

        // Redeem cTokens for underlying ERC20 or ETH
        uint seized_uUnits = CErc20(seizeCToken).balanceOfUnderlying(address(this));
        CErc20(seizeCToken).redeem(IERC20(seizeCToken).balanceOf(address(this)));

        address seizeUToken = CErc20Storage(seizeCToken).underlying();
        uint seizeAmount = IERC20(seizeUToken).balanceOf(address(this));

        // Compute debt
        (uint reserveOut, uint reserveIn) = UniswapV2Library.getReserves(FACTORY, source, estuary);
        uint debt = UniswapV2Library.getAmountIn(amount, reserveIn, reserveOut);
        
        if (seizeUToken == estuary) {
            // Pay back pair
            IERC20(estuary).transfer(msg.sender, debt);
            profit = IERC20(seizeUToken).balanceOf(address(this));
            withdraw(seizeUToken);

            emit Liquidation(borrower, repayCToken, seizeCToken, amount, seizeAmount, profit);
            return;
        }

        IERC20(seizeUToken).safeApprove(ROUTER, seized_uUnits);
        // Define swapping path
        address[] memory path = new address[](2);
        path[0] = seizeUToken;
        path[1] = estuary;
       
        IUniswapV2Router02(ROUTER).swapTokensForExactTokens(debt, seized_uUnits, path, address(this), now + 1 minutes);
        IERC20(seizeUToken).safeApprove(ROUTER, 0);

        // Pay back pair
        IERC20(estuary).transfer(msg.sender, debt);

        profit = IERC20(seizeUToken).balanceOf(address(this));
        withdraw(seizeUToken);

        emit Liquidation(borrower, repayCToken, seizeCToken, amount, seizeAmount, profit);
    }

    function liquidationWithFundsInContract(address borrower, uint amount) internal{
        uint balance = address(this).balance;

        require(CEther(CETH).balanceOf(address(this)) >= amount, "Insufficient LAmount");

        CEther(CETH).liquidateBorrow{value: amount}(borrower, CETH);
        // Redeem cTokens for underlying ERC20 or ETH
        CEther(CETH).redeem(CEther(CETH).balanceOf(address(this)));
        
        balance = address(this).balance - balance;
        withdraw(ETHER);
    }

    function withdraw(address _assetAddress) internal {
        uint assetBalance;
        if (_assetAddress == ETHER) {
            address self = address(this);
            assetBalance = self.balance;
            require(assetBalance > 0, "Insufficient balance");
            recipient.transfer(assetBalance);
        } else {
            assetBalance = IERC20(_assetAddress).balanceOf(address(this));
            require(assetBalance > 0, "Insufficient balance");
            IERC20(_assetAddress).safeTransfer(recipient, assetBalance);
        }
        emit RevenueWithdrawn(recipient, _assetAddress, assetBalance);
    }

    function checkBalance(address _assetAddress) public view returns(uint assetBalance) {
        if (_assetAddress == ETHER) {
            address self = address(this);
            assetBalance = self.balance;
        } else {
            assetBalance = IERC20(_assetAddress).balanceOf(address(this));
        }
    }

    function assetU(address _asset) public view returns(address tokenU){
        tokenU = CErc20Storage(_asset).underlying();
    }

    function amountToBeLiquidatedSieze(address _cToken, address _cTokenCollateral, uint _actualRepayAmount) 
    public 
    view 
    returns (uint) 
    {
        (uint error, uint cTokenCollateralAmount) = comptroller
        .liquidateCalculateSeizeTokens(
        _cToken,
        _cTokenCollateral,
        _actualRepayAmount
        );
        require(error == 0, "error");
        uint underlyingConversion =  CErc20(_cTokenCollateral).exchangeRateStored();
        
        return (((cTokenCollateralAmount*underlyingConversion)/10**18));
    }

    function profitCalculator(
        uint amount, 
        address tRepay, 
        address tSeize, 
        address uRepay, 
        address uSeize
    ) public view returns(uint profit){
        uint reserveOut;
        uint reserveIn;
        uint debt;

        uint seizeAmountCal = amountToBeLiquidatedSieze(tRepay, tSeize, amount);
       
        if(uRepay == uSeize){
            debt = (amount * 1000 / 997) + 1;
            return seizeAmountCal-debt;
        }

        if (uRepay == CETH) {
            (reserveOut, reserveIn) = UniswapV2Library.getReserves(FACTORY, WETH, uSeize);
            debt =  UniswapV2Library.getAmountIn(amount, reserveIn, reserveOut);
            return seizeAmountCal-debt;
        }

        if(uSeize == CETH){
            (reserveOut, reserveIn) = UniswapV2Library.getReserves(FACTORY, uRepay, WETH);
            debt = UniswapV2Library.getAmountIn(amount, reserveIn, reserveOut);
            return seizeAmountCal-debt; 
        }

        uint underlyingPrice = priceOracle.getUnderlyingPrice(tSeize);

        //if price is less than 1 dollar 
        if(underlyingPrice <10**17){
            underlyingPrice = underlyingPrice/10**16;
            debt = (amount/underlyingPrice)/100;
            return (seizeAmountCal-debt)/100;
        }
        else if(underlyingPrice < 10**18){
            underlyingPrice = underlyingPrice/10**17;
            debt = (amount/underlyingPrice)/10;
            return (seizeAmountCal-debt)/10;
        }
        
        debt = amount/(priceOracle.getUnderlyingPrice(tSeize)/10**18);
        
        return seizeAmountCal-debt;

    }

    function profitCalculatorHelper(uint amount, address repay, address seize) 
    public 
    view 
    returns(uint,uint){
        uint reserveOut;
        uint reserveIn;
        uint debt;

        if (repay == CETH){
            (reserveOut, reserveIn) = UniswapV2Library.getReserves(FACTORY, WETH, seize);
            debt =  UniswapV2Library.getAmountIn(amount, reserveIn, reserveOut);
        }
        else {
            (reserveOut, reserveIn) = UniswapV2Library.getReserves(FACTORY, repay, WETH);
            debt = UniswapV2Library.getAmountIn(amount, reserveIn, reserveOut);
        }
          
        uint underlyingPrice = priceOracle.getUnderlyingPrice(seize);
        return (debt,underlyingPrice);
       
    }
}


