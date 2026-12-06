`LiquidityAmounts.sol` is Triptych code built on Uniswap's SqrtPriceMath (v4-periphery dropped getAmountsForLiquidity).
`PoolAddress.sol` computes a v3 pool's CREATE2 address (the v3 adapter and the v3 router), as v3-periphery's does.
`UniswapV4State.sol` reads the PoolManager's storage for the v4 adapter (price, fee growth inside a range, a
position's last growth) in one `extsload`, on v4-core StateLibrary's slot layout. ~4,700 gas less per cold fee read than StateLibrary's five calls (measured 2026-11-07).

Uniswap's own libraries (TickMath, FullMath, FixedPoint96, BitMath, CustomRevert, SafeCast, SqrtPriceMath, UnsafeMath)
and the v4 PoolManager types the Uniswap v4 adapter uses come from the v4-core submodule (`@uniswap/v4-core/`).
