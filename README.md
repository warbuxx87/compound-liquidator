# Compound Liquidator

> Solidity liquidator contract that repays under-collateralised Compound-style loans using Uniswap V2 flash swaps.

<p>
<img src="https://img.shields.io/badge/Solidity-363636?style=flat-square&logo=solidity&logoColor=white" alt="Solidity" />
<img src="https://img.shields.io/badge/Uniswap-FF007A?style=flat-square&logo=uniswap&logoColor=white" alt="Uniswap" />
</p>

A capital-free liquidation contract for Compound-style money markets. It borrows the repay asset through a Uniswap V2 flash swap, liquidates the position, then swaps the seized collateral back to repay the swap.

## How it works

- `contracts/Liquidator.sol` is the liquidation entry point.
- `contracts/compound/` and `contracts/uniswap/` hold the interfaces and libraries.

## Stack

Solidity, Uniswap

## Running locally

Compile with your Solidity toolchain of choice (Solidity ^0.6.10).

## Credits

Built at Alkemi by Preethi Senthil (2022).

---
<sub>Part of <a href="https://github.com/warbuxx87">Ryan Breen's</a> work · <a href="https://www.linkedin.com/in/breen-ryan/">LinkedIn</a></sub>
