# SwapRouter

- Contract (UUPS proxy): [`0x6267D296d16fB0fd8C421E6DBF03D68d430d8ABF`](https://bscscan.com/address/0x6267D296d16fB0fd8C421E6DBF03D68d430d8ABF#code) — current implementation [`0x4759842d4067f7FD38F5f793C91334Abaa35719d`](https://bscscan.com/address/0x4759842d4067f7FD38F5f793C91334Abaa35719d) (V6, 2026-12-15: adds the BTCB payer gateway, MIT)
- Form: UUPS upgradeable proxy (`Initializable + OwnableUpgradeable + UUPSUpgradeable + ReentrancyGuard`, deployed via `initialize(...)`); implementation swaps are owner-only, and the owner can otherwise only adjust runtime parameters (fees, limits, router addresses)
- Compiler: solc `v0.8.24`, viaIR, optimizer 200 runs, evmVersion `cancun`
- Dependencies: OpenZeppelin Contracts v5 (OwnableUpgradeable / UUPSUpgradeable / ReentrancyGuard / IERC20 / SafeERC20)

> **BTCB payer gateway (V6)**: `btcbPayer` whitelist + `takeBtcbFor(to, amount)` — the payout vault keeps a single router pointer on this proxy, while whitelisted sub-routers (see [SwapRouterFlat](#swaprouterflat-non-upgradeable-edition)) draw BTCB through the gateway. The whitelist is an owner-controlled kill switch (`setBtcbPayer`).

## Modules

This repository also hosts the following modules (each in its own directory with its own README and license):

| Module | Language | Description |
|---|---|---|
| [`ERC8004-pay/`](./ERC8004-pay) | Solidity (Foundry) | **ERC-8004 — AI Agent Payment Standard**: a draft EIP and reference implementation for agent-to-agent payments on EVM chains |
| [`omnicore/`](./omnicore) | C++17 | **Omni Core (Omni Layer)**: a fast, portable implementation of the Omni protocol — a Bitcoin-anchored layer-2 token & smart-contract platform (consensus engine, RPC, DEX, crowdsale and metadata logic packaged as a standalone library) |
| [`uniswap-dualpool/`](./uniswap-dualpool) | Solidity (Foundry) | **DualPool**: a Uniswap-style AMM over two ERC-4626 yield-bearing vaults (GPL-2.0) |

---

## BTCA → BTCB (one-way)

**Entry points**: `swapBTCAToBTCB(btcaIn)`; `swapBTCAToBTCBWithNfts(btcaIn, ringIds, fitIds)` (with NFT fee discount)

Flow — BTCA is truly burned, BTCB is paid out from the BTCBVault:

1. **Pricing**: oracle-quoted — BTCB out = BTCA amount × BTCA price ÷ BTC price
2. **Vault health**: if the vault health factor (HF) < 1, the output is scaled down by HF to protect reserves; a pre-check additionally reverts upfront whenever the vault reserve cannot cover the payout (prevents burn-without-payout)
3. **Temperature ladder discount** (via PowerRelease): ≥51° lossless; below 50° the payout rate follows a stepped table (down to 0.3% near 0°), and high-temperature burn tiers apply at ≥4000° (70% payout) and ≥5000° (50% payout). The discounted shortfall is only recorded per user (`frozenBTCB`), never paid out
4. **Tiered fee** (by per-swap BTCA amount, taken on the discounted amount):

   | Per swap (BTCA) | Fee |
   |---|---|
   | < 100 | 3% |
   | 100 – 1,000 | 6% |
   | 1,000 – 10,000 | 9% |
   | 10,000 – 100,000 | 12% |
   | ≥ 100,000 | 15% |

5. **NFT discount on the fee**: selected SwimRing / Fitness NFT ids discount the **fee** (`nftSaved = fee × nftBps`, sum of the selected ids per class, total capped at 80%); the selected NFTs are burned once the swap succeeds; the saved fee accrues to `lpFeePool`
6. **Fee usage**: half of the user-paid fee buys BTCA at the oracle price, and the other half pairs with that BTCA into **PancakeSwap BTCB/BTCA LP** to support the market
7. **Limits** (owner-adjustable): per swap ≥ 1 BTCA; per address within a rolling 24h window at most 3 swaps and 10,000 BTCA cumulative

> The reverse direction (BTCB → BTCA) is permanently disabled (`swapBTCBToBTCA` always reverts). The companion pair BTCS → BTCC is likewise one-way (`swapBTCCToBTCS` always reverts; incoming BTCS is sent to the dead address).

## SwapRouterFlat (non-upgradeable edition)

- Contract: [`0x4A37d4Bd621b192c71D6597DB8Adfbe1a3Da0787`](https://bscscan.com/address/0x4A37d4Bd621b192c71D6597DB8Adfbe1a3Da0787) (deployed 2026-12-15, MIT; source: [`SwapRouterFlat.sol`](./SwapRouterFlat.sol))
- Form: plain single contract (no proxy / no initializer / no storage gaps), `Ownable + ReentrancyGuard + constructor` deployment; logic is fixed once deployed — the owner can only adjust runtime parameters (fees, limits, router addresses)
- Same logic as the upgradeable SwapRouter above, with one difference: **all BTCB payouts (user leg + fee leg) are drawn through the `btcbPayer` gateway** (`takeBtcbFor` on the proxy) instead of calling the vault directly, so the vault keeps a single router pointer while both routers coexist
- All other semantics (tiered fee, temperature ladder, NFT discount on the fee, fee-split LP, rolling-window limits, one-way directions) are identical

## Security & Governance

- **Upgrade boundary**: UUPS implementation swaps are owner-only (`_authorizeUpgrade` gated by `onlyOwner`); storage layout is append-only via `__gap` bookkeeping
- **Owner boundary**: parameter-only setters (fees / limits / slippage / router addresses / pause switch); user-asset paths cannot be altered
- **Emergency withdrawal**: `rescue(token, amount)` recovers mistakenly sent tokens; `rescueLpFeePool(to)` extracts the accrued discount pool
- **Pause switch**: `setBtcaToBtcbPaused(true)` halts the BTCA→BTCB direction in an emergency
- **Reentrancy**: all swap entry points are `nonReentrant`

---

## BnbPowerClaim (claim contract)

- Contract: [`0x7f174D5E98FF48Fac50A2D3ef98FE574577BA48C`](https://bscscan.com/address/0x7f174D5E98FF48Fac50A2D3ef98FE574577BA48C#code) (verified on BscScan, MIT)

A dedicated free claim contract. Claim directly from a browser: open the contract on BscScan, connect a wallet, and call `claim()` — nothing to type, nothing to pay. It releases tokens already unlocked by the DualPool mining pool and shares the same per-user ledger and 24h cooldown as the site frontend claim.

**Write Contract (claim)**

- `claim()` — claim today's unlocked BTCA / BTCC

**Read Contract (queries)**

- `claimable(user)` — whether the user can claim right now (`true` / `false`)
- `pending(user)` — the BTCA / BTCC amounts claimable right now (returns 0, 0 while on cooldown)
- `nextClaimAt(user)` — timestamp of the next allowed claim (= last claim + 24h)

## References

Open-source projects referenced by this repository:

- [bitcoin/bitcoin](https://github.com/bitcoin/bitcoin) — Bitcoin Core, the reference Bitcoin full-node client (C++)
- [suebtwist/btcx-files](https://github.com/suebtwist/btcx-files) — 2018 mining-software data dumps (`.bin`) with structure-scanning parser scripts
- [tornadocash/tornado-core](https://github.com/tornadocash/tornado-core) — zkSNARK-based private transaction circuits and contracts

## License

MIT
