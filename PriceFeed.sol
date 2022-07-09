// SPDX-License-Identifier: MIT
pragma solidity >0.5.0 <0.9.0;

//Compound price feed interface
interface PriceFeed {
  function getUnderlyingPrice(address cToken) external view returns (uint);
}