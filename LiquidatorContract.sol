// SPDX-License-Identifier: MIT
pragma solidity >0.5.0 <0.9.0;
pragma experimental ABIEncoderV2;

import "./UniswapFlashSwapper.sol";
import "./CErc20.sol";
import "./CEth.sol";

contract LiquidatorContract is UniswapFlashSwapper{

    IERC20 public token;
    CErc20 public ctoken;
    CEth public cEth;
    Comptroller public comptroller = Comptroller(0x3d9819210A31b4961b30EF54bE2aeD79B9c9Cd3B);
    PriceFeed public priceFeed = PriceFeed(0x922018674c12a7F0D394ebEEf9B58F186CdE13c1);
    address public CompoundETH = 0x4Ddc2D193948926D02f9B1fE9e1daa0718270ED5;
    address public admin;

    constructor(address _CompoundWETH, address _WETH, Comptroller _comptroller)
    public 
    UniswapFlashSwapper(_CompoundWETH, _WETH, _comptroller) {
        admin = msg.sender;
    }

    modifier onlyOwner(){
        require(msg.sender == admin, "Unauthorized");
        _;
    }

    event adminChange(address oldAdmin, address newAdmin);
    event FlashSwap(address target, address tokenRepay, address tokenSeized, uint256 repayAmount, uint256 profit);

    function changeAdmin(address _admin) public onlyOwner{
        admin = _admin;
        emit adminChange(msg.sender, _admin);
    } 

    // @notice Flash-borrows _amount of _tokenBorrow from a Uniswap V2 pair and repays using _tokenBorrow
    // @param _tokenBorrow The address of the token you want to flash-borrow, use 0x0 for ETH
    // @param _amount The amount of _tokenBorrow you will borrow
    // @param _tokenCollateral The address of the token you want to use to payback the flash-borrow
    function flashSwap(address _tokenBorrow, uint256 _amount, address _tokenCollateral, address _targetAccount) 
    public
    onlyOwner
    {
        // Start the flash swap
        // This will acuire _amount of the _tokenBorrow token for this contract and then
        // run the `execute` function below
        bytes memory data = abi.encode(
            _targetAccount
        );
        if(_tokenBorrow != address(0)){
            settoken(CErc20Storage(_tokenBorrow).underlying());
            setctoken(_tokenBorrow);
            startSwap(address(token), _amount, _tokenCollateral, data);
        }
        else
            startSwap(_tokenBorrow, _amount, _tokenCollateral, data);
    }

    // @dev When this code executes, this contract will hold _amount of _tokenBorrow
    // @dev It is important that, by the end of the execution of this function, this contract holds
    //     at least _amountToRepay of the _tokenPay token
    // @dev Paying back the flash-loan happens automatically 
    // @param _tokenBorrow The address of the token you flash-borrowed, address(0) indicates ETH
    // @param _amount The amount of the _tokenBorrow token you borrowed
    // @param _tokenPay The address of the token in which you'll repay the flash-borrow
    // @param _amountToRepay The amount of the _tokenPay token that will be auto-removed from this contract to pay back
    //        the flash-borrow when this function finishes executing
    // @param _userData Holds the address of target User
    function execute(address _tokenBorrow, uint _amount, address _tokenPay, uint _amountToRepay, bytes memory _userData) 
    internal 
    {
        if(_tokenBorrow == address(0)){
            _tokenBorrow = CompoundWETH;
        } else if(_tokenPay == address(0)){
            _tokenPay = CompoundWETH;
        }
        (
            address _target
        ) = abi.decode(_userData, (address));
        
        liquidate(_target, _tokenBorrow, _amount,_tokenPay, _amountToRepay);
    }


    function settoken(address _token) internal {
        token = IERC20(_token);
    }

    function setctoken(address _ctoken) internal {
        ctoken = CErc20(_ctoken);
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
        return cTokenCollateralAmount;
    }

    function liquidate(address _borrower, address _cTokenBorrow, uint _repayAmount, address _cTokenCollateral, uint _amountToRepay) 
    internal
    {
        uint profit;

        if(_cTokenBorrow == CompoundETH){
            CEth(CompoundETH).liquidateBorrow.value(_repayAmount)(_borrower, _cTokenCollateral);
            profit = amountToBeLiquidatedSieze(address(CEth(CompoundETH)), address(CErc20(_cTokenCollateral)), _repayAmount) - _amountToRepay;
            
            if(profit > 0)
            CErc20(_cTokenCollateral).redeem(profit);
        }
        else if(_cTokenCollateral == CompoundETH){
            token.approve(address(ctoken), _repayAmount);
            require(ctoken.liquidateBorrow(_borrower, _repayAmount, CompoundETH) == 0, "liquidation failed");
            profit = amountToBeLiquidatedSieze(address(ctoken), address(CEth(CompoundETH)), _repayAmount) - _amountToRepay;
            
            if(profit > 0)
            CEth(CompoundETH).redeem(profit);
        }
        else {
            token.approve(address(ctoken), _repayAmount);
            require(ctoken.liquidateBorrow(_borrower, _repayAmount, _cTokenCollateral) == 0, "liquidation failed");
            profit = amountToBeLiquidatedSieze(address(ctoken), address(CErc20(_cTokenCollateral)), _repayAmount) - _amountToRepay;
           
            if(profit>0)
            CErc20(_cTokenCollateral).redeem(profit);
        }

        emit FlashSwap(_borrower, _cTokenBorrow, _cTokenCollateral, _repayAmount, profit);
    }

}

