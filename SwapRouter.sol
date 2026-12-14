// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface IBucketToken {
    function mint(address to, uint256 amount) external;
    function burnToHole(uint256 amount) external;
    function balanceOf(address) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
}

interface IBTCBVault {
    function takeBtcb(address to, uint256 amount) external returns (uint256);
    function refillFromRouter(uint256 amount) external;
    function healthFactor() external view returns (uint256);
    function reserve() external view returns (uint256);
}

interface IPriceOracle {
    function getBTCAPrice() external view returns (uint256);
    function getBTCCPrice() external view returns (uint256);
    function getBTCSPrice() external view returns (uint256);
    function getBtcUsd() external view returns (uint256);
}

/// @dev PowerRelease V4: temperature source (temp x 1e8; 100 degrees = 1e10)
interface IPowerRelease {
    function getTemperature() external view returns (uint256);
}

/// @dev Minimal SwimRingNFT v2 interface (discount read / swap-time burn)
interface ISwimRingNFTLite {
    function heldLevel(address user) external view returns (uint8);
    function lockTopNFT(address user) external;
    function discountBpsOfIds(uint256[] calldata tokenIds, address user) external view returns (uint256);
    function burnNFTs(uint256[] calldata tokenIds, address user) external;
}

/// @dev Minimal FitnessNFT interface
interface IFitnessNFTLite {
    function heldLevel(address user) external view returns (uint8);
    function lockTopNFT(address user) external;
    function discountBpsOfIds(uint256[] calldata tokenIds, address user) external view returns (uint256);
    function burnNFTs(uint256[] calldata tokenIds, address user) external;
}

/// @dev PancakeSwap V2 router (BSC UniswapV2 standard). Fee-split LP calls go through here.
interface IUniswapV2Router02 {
    function factory() external view returns (address);
    function getAmountsOut(uint256 amountIn, address[] calldata path) external view returns (uint256[] memory);
    function addLiquidity(
        address tokenA, address tokenB,
        uint256 amountADesired, uint256 amountBDesired,
        uint256 amountAMin, uint256 amountBMin,
        address to, uint256 deadline
    ) external returns (uint256 amountA, uint256 amountB, uint256 liquidity);
}

/**
 * @title SwapRouter — NFTv2 Swap (UUPS upgradeable)
 */
contract SwapRouter is Initializable, OwnableUpgradeable, ReentrancyGuard, UUPSUpgradeable {
    using SafeERC20 for IERC20;

    IBucketToken public btca;
    IBucketToken public btcc;
    IERC20 public btcs;
    IERC20 public btcb;
    IBTCBVault public vault;
    IPriceOracle public oracle;

    uint256 public swapFeeBps;
    uint256 public constant BPS = 10_000;

    // ── Tiered fee (only swapBTCAToBTCB) ──────────────────────────────────
    // 5 thresholds: upper bounds for tiers 0-3; sentinel (max) makes the
    // 5th iteration always hit (tier 4 = catch-all for ≥100k BTCA).
    uint256[5] public tierThresholds;     // [100e18, 1e21, 1e22, 1e23, type(uint256).max]
    uint256[5] public tierFeesBps;        // [300, 600, 900, 1200, 1500]  (3%-15%)

    // ── Withdrawal limits (owner-configurable rolling window) ──────────────
    uint256 public withdrawWindowSec;     // default 86400 (1 day)
    uint256 public withdrawMaxCount;      // default 3
    uint256 public withdrawMaxAmount;     // default 10000e18

    // Per-user rolling window state. Three mappings, each 1 slot.
    mapping(address => uint256) public userWindowStart;   // window-start ts (0 = never)
    mapping(address => uint256) public userWindowCount;   // swaps in current window
    mapping(address => uint256) public userWindowAmount;  // BTCA spent in current window

    // ── Pause (only swapBTCAToBTCB) ────────────────────────────────────────
    bool public btcaToBtcbPaused;

    // ── Min swap amount (only swapBTCAToBTCB) ─────────────────────────────
    // Placed after btcaToBtcbPaused and before __gap (borrows 1 slot from __gap; no old-field shift)
    uint256 public minBtcaSwap;

    // ── BTCA→BTCB fee split (½ → buy BTCA, ½ → add PancakeSwap BTCB/BTCA LP together with that BTCA) ──
    // Placed after minBtcaSwap and before __gap (borrows 2 slots from __gap; no old-field shift)
    IUniswapV2Router02 public pancakeRouter;   // owner calls setPancakeRouter after deployment
    uint256 public lpSlippageBps;              // addLiquidity tolerance bps: amountMin = intended amount x (BPS-bps)/BPS; 0 = strictest full-amount floor, 10000 = truly unlimited (amountMin=0)
    // LP receiver address (borrows 1 more slot from __gap: 23 → 22). 0 = LP stays in this contract (old behavior)
    address public lpReceiver;                 // owner calls setLpReceiver after deployment

    // ── Temperature ladder discount + frozen balance (swapBTCAToBTCB; ladder payout rate in _tempDiscountBps) ──
    // Borrows 4 slots from __gap: 22 → 18
    IPowerRelease public powerRelease;       // owner calls setPowerRelease after deployment (0 = discount off)
    uint256 public maxDiscountBps;           // deprecated (no longer used by the V2 ladder version); storage slot kept to avoid slot shift
    mapping(address => uint256) public frozenBTCB;  // per-user cumulative frozen BTCB (shortfall caused by the discount; recorded only, never paid out)
    uint256 public totalFrozenBTCB;          // global cumulative frozen BTCB (statistics only)

    // ── NFT discount stack (added in the v2 upgrade; borrows 3 more slots from __gap: 18 → 15) ─────────────────
    /// @notice SwimRingNFT v2 contract address (0 = NFT discount off)
    ISwimRingNFTLite public swimRingV2;
    /// @notice FitnessNFT contract address (0 = NFT discount off)
    IFitnessNFTLite public fitnessNft;
    /// @notice NFT discount cap (bps; 8000 = 80%); owner-adjustable
    uint256 public maxNftDiscountBps;
    /// @notice Cumulative BTCB saved by NFT discounts (not burned or distributed in the current implementation; to be decided next version — owner emergency withdrawal only for now)
    uint256 public lpFeePool;

    event Swapped(address indexed user, string kind, uint256 inAmount, uint256 outAmount);
    event FeeSet(uint256 bps);
    event TierConfigSet(uint256[5] thresholds, uint256[5] feesBps);
    event WithdrawLimitsSet(uint256 windowSec, uint256 maxCount, uint256 maxAmount);
    event BtcaToBtcbPausedSet(bool paused);
    event TierUsed(address indexed user, uint256 tierIdx, uint256 feeBps);
    event MinBtcaSwapSet(uint256 min);
    event FeeSplitToLP(uint256 feeBtcb, uint256 btcaMinted, uint256 liquidity);
    event LpReceiverSet(address receiver);
    event PowerReleaseSet(address powerRelease);
    event MaxDiscountBpsDeprecated(uint256 previous);   // maxDiscountBps deprecated; setMaxDiscountBps emits this event instead
    event FrozenRecorded(address indexed user, uint256 btcbFrozen, uint256 tempBp);

    // ── NFT discount events ──
    event SwapRouterNftSet(address swimRingV2, address fitnessNft);
    event MaxNftDiscountBpsSet(uint256 bps);
    event NftDiscountUsed(address indexed user, uint256 nftBps, uint256 savedFee);
    event LpFeePoolRescued(address indexed to, uint256 amount);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() { _disableInitializers(); }

    function initialize(
        address initialOwner,
        address _btca,
        address _btcc,
        address _btcs,
        address _btcb,
        address _vault,
        address _oracle
    ) external initializer {
        __Ownable_init(initialOwner);
        btca = IBucketToken(_btca);
        btcc = IBucketToken(_btcc);
        btcs = IERC20(_btcs);
        btcb = IERC20(_btcb);
        vault = IBTCBVault(_vault);
        oracle = IPriceOracle(_oracle);
        swapFeeBps = 30;

        // Tier defaults: 10-100 BTCA → 3% ... 100k+ → 15%.
        // Lower bound stored in minBtcaSwap (default 1 BTCA, owner-adjustable).
        tierThresholds = [
            uint256(100)   * 1e18,
            uint256(1_000) * 1e18,
            uint256(10_000)* 1e18,
            uint256(100_000)* 1e18,
            type(uint256).max
        ];
        tierFeesBps = [uint256(300), uint256(600), uint256(900), uint256(1200), uint256(1500)];

        // Default withdrawal limits: 1 day / 3 swaps / 10k BTCA
        withdrawWindowSec = 86400;
        withdrawMaxCount = 3;
        withdrawMaxAmount = uint256(10_000) * 1e18;

        btcaToBtcbPaused = false;
        minBtcaSwap = 1 ether;

        // NFT discount cap 80% (default; owner-adjustable)
        maxNftDiscountBps = 8000;
    }

    function _authorizeUpgrade(address) internal override onlyOwner {}

    function _btcaErc() internal view returns (IERC20) { return IERC20(address(btca)); }
    function _btccErc() internal view returns (IERC20) { return IERC20(address(btcc)); }

    function _btcaToBtcb(uint256 btcaIn) internal view returns (uint256) {
        uint256 pA = oracle.getBTCAPrice();
        uint256 pB = oracle.getBtcUsd();
        require(pB > 0, "Bad BTC price");
        return btcaIn * pA / pB;
    }

    function _btcbToBtca(uint256 btcbIn) internal view returns (uint256) {
        uint256 pA = oracle.getBTCAPrice();
        uint256 pB = oracle.getBtcUsd();
        require(pA > 0, "Bad BTCA price");
        return btcbIn * pB / pA;
    }

    function _tierIndex(uint256 amount) internal view returns (uint256) {
        // tierThresholds has exactly 5 elements; the last is uint256.max so
        // the loop always returns within bounds. amount=0 lands on tier 0.
        for (uint256 i = 0; i < 5; i++) {
            if (amount < tierThresholds[i]) return i;
        }
        return 4; // unreachable; loop above covers all uint256
    }

    function _tierFeeBps(uint256 amount) internal view returns (uint256) {
        return tierFeesBps[_tierIndex(amount)];
    }

    /// @notice Temperature ladder discount (NFTv2.md:82-100 table; a discount exists only below 50 degrees)
    /// @dev  Returns 0 when powerRelease is not configured (discount off, legacy-compatible behavior)
    ///      Table (temperature → payout rate bps):
    ///        > 50      → 10000 (lossless; NFTv2.md: "≥51° lossless swap")
    ///        [50°, 51°) → 9500
    ///        [45°, 50°) → 9000
    ///        [40°, 45°) → 8000
    ///        [35°, 40°) → 7000
    ///        [30°, 35°) → 6000
    ///        [25°, 30°) → 5000
    ///        [20°, 25°) → 4000
    ///        [15°, 20°) → 3000
    ///        [10°, 15°) → 2000
    ///        [9°, 10°)  → 1000
    ///        [5°, 9°)   →  500
    ///        [4°, 5°)   →  400
    ///        [3°, 4°)   →  300
    ///        [2°, 3°)   →  200
    ///        [1°, 2°)   →  100
    ///        (0°, 1°)   →   30  (0.3%)
    ///        == 0°      →   30  (same as above)
    ///        < 0°       →    3  (0.03%; PR.getTemperature returns uint256 so theoretically unreachable, kept as a fallback)
    ///      Return value = BPS - payoutBps = the discount bps actually applied to the user
    function _tempDiscountBps() internal view returns (uint256) {
        if (address(powerRelease) == address(0)) return 0;
        uint256 tempBp = powerRelease.getTemperature();           // temp x 1e8 (100 degrees = 1e10)
        // 2026-11-06 high-temperature burn tiers ported in (same as the new system; coexists with the low-temperature ladder):
        //   ≥5000° payout 5000 (50%) → discount 5000 bps; ≥4000° payout 7000 (70%) → discount 3000 bps
        if (tempBp >= 5000 * 1e8) return BPS - 5000;
        if (tempBp >= 4000 * 1e8) return BPS - 7000;
        if (tempBp > 50 * 1e8) return 0;                            // ≥51°: lossless

        uint256 payoutBps;
        if      (tempBp >= 50 * 1e8) payoutBps = 9500;             // [50°, 51°)
        else if (tempBp >= 45 * 1e8) payoutBps = 9000;             // [45°, 50°)
        else if (tempBp >= 40 * 1e8) payoutBps = 8000;             // [40°, 45°)
        else if (tempBp >= 35 * 1e8) payoutBps = 7000;             // [35°, 40°)
        else if (tempBp >= 30 * 1e8) payoutBps = 6000;             // [30°, 35°)
        else if (tempBp >= 25 * 1e8) payoutBps = 5000;             // [25°, 30°)
        else if (tempBp >= 20 * 1e8) payoutBps = 4000;             // [20°, 25°)
        else if (tempBp >= 15 * 1e8) payoutBps = 3000;             // [15°, 20°)
        else if (tempBp >= 10 * 1e8) payoutBps = 2000;             // [10°, 15°)
        else if (tempBp >=  9 * 1e8) payoutBps = 1000;             // [9°, 10°)
        else if (tempBp >=  5 * 1e8) payoutBps =  500;             // [5°, 9°)
        else if (tempBp >=  4 * 1e8) payoutBps =  400;             // [4°, 5°)
        else if (tempBp >=  3 * 1e8) payoutBps =  300;             // [3°, 4°)
        else if (tempBp >=  2 * 1e8) payoutBps =  200;             // [2°, 3°)
        else if (tempBp >=  1 * 1e8) payoutBps =  100;             // [1°, 2°)
        else if (tempBp >  0)        payoutBps =   30;             // (0°, 1°)
        else if (tempBp == 0)        payoutBps =   30;             // == 0°: 0.3%
        else                         payoutBps =    3;             // < 0° (fallback): 0.03%

        return BPS - payoutBps;
    }

    /// @notice Stacked NFT discount (swapBTCAToBTCB only): take the highest held tier (%) of each NFT class and add them, capped at maxNftDiscountBps
    /// @dev    SwimRingNFT has 5 tiers (5%/10%/15%/20%/25%); FitnessNFT has 3 tiers (10%/20%/30%)
    ///         Classes are isolated naturally by contract address; a user holding both classes still only takes the maximum tier within each class
    ///         Return unit is bps (500 = 5%); 0 = no NFTs or discount addresses unconfigured
    function _nftDiscountBps(address user) internal view returns (uint256) {
        uint256 ringBps = address(swimRingV2) != address(0) ? uint256(swimRingV2.heldLevel(user)) * 100 : 0;
        uint256 fitBps  = address(fitnessNft)  != address(0) ? uint256(fitnessNft.heldLevel(user))  * 100 : 0;
        uint256 total = ringBps + fitBps;
        return total > maxNftDiscountBps ? maxNftDiscountBps : total;
    }

    /// @notice NFT discount view (auto mode: highest held tier per class; used by the frontend "potential" display)
    function nftDiscountBps(address user) external view returns (uint256) { return _nftDiscountBps(user); }

    /// @notice v2.1 multi-select mode: sum of discounts over the tokenIds the user ticked (bps; capped at maxNftDiscountBps)
    /// @dev    The NFT contracts validate ownership + not locked (invalid ids revert "Not owner"/"Locked")
    function _nftDiscountBpsOfIds(
        address user,
        uint256[] memory ringIds,
        uint256[] memory fitIds
    ) internal view returns (uint256) {
        uint256 ringBps = ringIds.length > 0 && address(swimRingV2) != address(0)
            ? swimRingV2.discountBpsOfIds(ringIds, user) : 0;
        uint256 fitBps = fitIds.length > 0 && address(fitnessNft) != address(0)
            ? fitnessNft.discountBpsOfIds(fitIds, user) : 0;
        uint256 total = ringBps + fitBps;
        return total > maxNftDiscountBps ? maxNftDiscountBps : total;
    }

    /// @notice v2.1 multi-select discount view (frontend dialog preview; same formula as swapBTCAToBTCBWithNfts)
    function nftDiscountBpsOfIds(
        address user,
        uint256[] calldata ringIds,
        uint256[] calldata fitIds
    ) external view returns (uint256) { return _nftDiscountBpsOfIds(user, ringIds, fitIds); }

    /// @notice v1-compatible entry: no NFT selection (no NFT discount, identical to pre-upgrade behavior)
    function swapBTCAToBTCB(uint256 btcaIn) external nonReentrant returns (uint256) {
        uint256[] memory empty = new uint256[](0);
        return _swapBTCAtoBTCBCore(btcaIn, empty, empty);
    }

    /// @notice v2 multi-select entry: with NFT selection (ticked NFT discounts summed, capped at maxNftDiscountBps; all selected NFTs are burned once the swap succeeds)
    function swapBTCAToBTCBWithNfts(
        uint256 btcaIn,
        uint256[] calldata ringIds,
        uint256[] calldata fitIds
    ) external nonReentrant returns (uint256) {
        return _swapBTCAtoBTCBCore(btcaIn, ringIds, fitIds);
    }

    function _swapBTCAtoBTCBCore(
        uint256 btcaIn,
        uint256[] memory ringIds,
        uint256[] memory fitIds
    ) private returns (uint256) {
        require(!btcaToBtcbPaused, "BTCA->BTCB paused");
        require(btcaIn >= minBtcaSwap, "Below min");

        // ── Rolling-window accounting (CEI: effects first) ──
        // Lazy reset: if window has expired OR never started, (re)initialise it.
        uint256 winStart = userWindowStart[msg.sender];
        if (winStart == 0 || block.timestamp > winStart + withdrawWindowSec) {
            userWindowStart[msg.sender] = block.timestamp;
            userWindowCount[msg.sender] = 0;
            userWindowAmount[msg.sender] = 0;
        }

        require(userWindowCount[msg.sender] < withdrawMaxCount, "Daily count exceeded");
        require(
            userWindowAmount[msg.sender] + btcaIn <= withdrawMaxAmount,
            "Daily amount exceeded"
        );
        userWindowCount[msg.sender] += 1;
        userWindowAmount[msg.sender] += btcaIn;

        // ── Price + HF (compute the full value first, then deduct fee) ──
        uint256 hf = vault.healthFactor();
        uint256 fullOut = _btcaToBtcb(btcaIn);
        if (hf < 1e18) fullOut = fullOut * hf / 1e18;

        // ── Temperature discount (the ladder applies below 100°; the shortfall is recorded as frozen, never paid out) ──
        uint256 discountBps = _tempDiscountBps();
        uint256 discountedOut = fullOut;
        uint256 frozen = 0;
        if (discountBps > 0) {
            discountedOut = fullOut * (BPS - discountBps) / BPS;
            frozen = fullOut - discountedOut;
        }

        // ── Tiered fee replaces flat swapFeeBps for this direction ──
        // fee is taken on the discounted amount (discount + fee never double-deduct; userOut = discounted - fee)
        uint256 tierBps = _tierFeeBps(btcaIn);
        uint256 feeBtcb = discountedOut * tierBps / BPS;

        // ── v2.1 stacked multi-select NFT discount (ticked NFT discounts summed, capped at maxNftDiscountBps) ──
        // Empty arrays = no discount (v1-compatible path); all ticked NFTs are burned together on the swap success path
        // 2026-12-01 semantics fix: the NFT discount applies to the **fee**, not the total payout — nftSaved = fee x nftBps
        // (e.g. 9% tier fee + 20% swim ring → effective fee 9% x 0.8 = 7.2%; the old formula total x 20% capped at the fee
        //   would zero the fee out entirely when nftBps ≥ tierBps, contrary to product semantics)
        uint256 nftBps = _nftDiscountBpsOfIds(msg.sender, ringIds, fitIds);
        uint256 nftSaved = 0;
        if (nftBps > 0) {
            nftSaved = feeBtcb * nftBps / BPS;
            if (nftSaved > feeBtcb) nftSaved = feeBtcb;  // theoretically unreachable (nftBps ≤ 8000); defensive fallback
            lpFeePool += nftSaved;
            emit NftDiscountUsed(msg.sender, nftBps, nftSaved);
        }
        uint256 userFee = feeBtcb - nftSaved;
        uint256 userOut = discountedOut - userFee;
        require(userOut > 0, "Zero user out");

        // ── 2026-09-03 fix: vault reserve pre-check ──
        // Lesson from a live incident: when the vault was empty, takeBtcb silently returned 0 while BTCA was already burned,
        // leaving the user without BTCB (block 119694348).
        // Pre-check here: the vault reserve must cover userOut + the fee split (if pancakeRouter is configured).
        // Double safeguard: (1) upfront revert here; (2) BTCBVault.takeBtcb has also been changed to revert when aBal < amount.
        uint256 totalDemand = userOut;
        if (feeBtcb > 0 && address(pancakeRouter) != address(0)) {
            totalDemand += feeBtcb;
        }
        require(vault.reserve() >= totalDemand, "Vault reserve insufficient");

        _btcaErc().safeTransferFrom(msg.sender, address(this), btcaIn);
        btca.burnToHole(btcaIn);
        uint256 userActual = vault.takeBtcb(msg.sender, userOut);

        // ── Cumulative frozen: BTCB shortfall caused by the discount (recording only, never paid out) ──
        if (frozen > 0) {
            frozenBTCB[msg.sender] += frozen;
            totalFrozenBTCB += frozen;
            emit FrozenRecorded(msg.sender, frozen, powerRelease.getTemperature());
        }

        // ── Fee split: ½ of the BTCB fee buys BTCA (at oracle price), the other ½ + that BTCA → PancakeSwap BTCB/BTCA LP ──
        // When no router is configured, the fee BTCB stays in the contract (owner can rescue); never blocks the main swap flow
        // The part saved by the NFT discount (nftSaved) does not enter the LP; it goes to lpFeePool, pending pro-rata distribution to LP holders in a future version
        // The vault pays out feeBtcb (userFee + nftSaved); the LP leg uses half of userFee for LP, the remaining nftSaved goes to lpFeePool
        uint256 btcaMinted = 0;
        uint256 liquidity = 0;
        if (feeBtcb > 0 && address(pancakeRouter) != address(0)) {
            uint256 feeActual = vault.takeBtcb(address(this), feeBtcb);
            uint256 lpFee = userFee / 2;     // what the LP leg actually gets (½ userFee buys BTCA + ½ adds LP)
            if (lpFee > 0) {
                uint256 pA = oracle.getBTCAPrice();
                uint256 pB = oracle.getBtcUsd();
                require(pA > 0 && pB > 0, "Bad price");
                btcaMinted = lpFee * pB / pA; // anchored to the oracle price to avoid first-LP price-difference arbitrage
                if (btcaMinted > 0) {
                    // V4: the LP leg takes BTCA from the unified payout vault first; falls back to this contract's own inventory when the pool is unconfigured
                    if (!_payoutFromPool(address(btca), address(this), btcaMinted)) {
                        require(btca.balanceOf(address(this)) >= btcaMinted, "BTCA inventory low");
                    }
                    // dual approve: half the BTCB + the newly minted BTCA
                    btcb.forceApprove(address(pancakeRouter), lpFee);
                    _btcaErc().forceApprove(address(pancakeRouter), btcaMinted);
                    uint256 slipMul = BPS - lpSlippageBps;
                    (uint256 usedA, uint256 usedB, uint256 lpOut) = pancakeRouter.addLiquidity(
                        address(btcb), address(btca),
                        lpFee, btcaMinted,
                        lpFee * slipMul / BPS, btcaMinted * slipMul / BPS,
                        _lpTo(),
                        block.timestamp + 300
                    );
                    liquidity = lpOut;
                    if (usedA < lpFee) {
                        btcb.forceApprove(address(pancakeRouter), 0);
                    }
                    if (usedB < btcaMinted) {
                        _btcaErc().forceApprove(address(pancakeRouter), 0);
                    }
                }
            }
            // feeActual residue = feeActual - lpFee (≈ nftSaved); stays in this contract, equivalent to lpFeePool accounting
            // the vault already paid out feeActual but only lpFee was used; leftover dust is handled by owner rescue()
        }

        // ── Ticked (auto-picked) NFTs are burned together once the main swap flow has succeeded (burning is the consumption) ──
        if (ringIds.length > 0 && address(swimRingV2) != address(0)) {
            swimRingV2.burnNFTs(ringIds, msg.sender);
        }
        if (fitIds.length > 0 && address(fitnessNft) != address(0)) {
            fitnessNft.burnNFTs(fitIds, msg.sender);
        }

        emit Swapped(msg.sender, "BTCA->BTCB", btcaIn, userActual);
        emit TierUsed(msg.sender, _tierIndex(btcaIn), tierBps);
        if (liquidity > 0) emit FeeSplitToLP(feeBtcb, btcaMinted, liquidity);
        return userActual;
    }

    /// @dev Decision of 2026-08-25: BTCA→BTCB is one-way; BTCB can no longer be swapped back to BTCA.
    ///      The function signature is kept as a placeholder (frontend ABI compatibility); calls always revert.
    ///      The original V2 logic (receive BTCB → vault.refill → mint BTCA) is retired.
    function swapBTCBToBTCA(uint256) external pure returns (uint256) {
        revert("BTCB->BTCA disabled");
    }

    /// @dev BTCS→BTCC is quoted by the oracle ratio (no longer fixed 1:1 since V2):
    ///      BTCC is anchored to BTC (oracle.getBTCCPrice = BTC/USD), BTCS = BTCS/BTCB pool price (oracle.getBTCSPrice).
    ///      Since 2026-08-31 the SC pair only allows BTCS→BTCC one-way; BTCC→BTCS still permanently reverts.
    ///      Since 2026-08-31 BTCS is sent straight to 0xdead (equivalent to burn; no longer accrues to router reserves).
    address public constant DEAD_ADDRESS = 0x000000000000000000000000000000000000dEaD;

    function swapBTCSToBTCC(uint256 btcsIn) external nonReentrant returns (uint256) {
        require(btcsIn > 0, "Zero in");
        uint256 pS = oracle.getBTCSPrice();
        uint256 pC = oracle.getBTCCPrice();
        require(pS > 0 && pC > 0, "Bad price");
        // out = btcsIn x pS / pC x (1 - fee), rounded down
        uint256 out = btcsIn * pS / pC;
        out = out * (BPS - swapFeeBps) / BPS;
        require(out > 0, "Out too small");

        btcs.safeTransferFrom(msg.sender, DEAD_ADDRESS, btcsIn);
        // V4: BTCC payout prefers the unified payout vault (straight to the user); falls back to this contract's own inventory when unconfigured
        if (!_payoutFromPool(address(btcc), msg.sender, out)) {
            require(btcc.transfer(msg.sender, out), "BTCC pay fail");
        }
        emit Swapped(msg.sender, "BTCS->BTCC", btcsIn, out);
        return out;
    }

    /// @dev Decision of 2026-08-31: BTCC→BTCS is permanently retired.
    ///      The function signature is kept as a placeholder (frontend ABI compatibility); calls always revert.
    ///      The original V2 logic (receive BTCC → burn → pay out BTCS) is retired.
    function swapBTCCToBTCS(uint256) external pure returns (uint256) {
        revert("BTCC->BTCS disabled");
    }

    function setFeeBps(uint256 bps) external onlyOwner {
        require(bps <= 1000, "Max 10%");
        swapFeeBps = bps;
        emit FeeSet(bps);
    }

    /// @notice Set tier config (onlyOwner). Owner can override defaults but
    ///         tierFeesBps[4] (the 15% top tier) cannot be raised above 2000 bps.
    function setTierConfig(uint256[5] calldata thresholds, uint256[5] calldata feesBps) external onlyOwner {
        // Thresholds must be strictly ascending, with last = uint256.max
        // (sentinel keeps the tier lookup loop well-defined).
        require(thresholds[4] == type(uint256).max, "Last threshold must be max");
        for (uint256 i = 1; i < 5; i++) {
            require(thresholds[i] > thresholds[i - 1], "Thresholds must ascend");
        }
        // Cap fees so the top tier can't be set to something egregious
        // (e.g., admin fat-fingering). 2000 bps = 20%.
        for (uint256 i = 0; i < 5; i++) {
            require(feesBps[i] <= 2000, "Fee too high");
        }
        tierThresholds = thresholds;
        tierFeesBps = feesBps;
        emit TierConfigSet(thresholds, feesBps);
    }

    function setWithdrawLimits(uint256 windowSec, uint256 maxCount, uint256 maxAmount) external onlyOwner {
        require(windowSec > 0, "Window must be > 0");
        require(maxCount > 0, "Max count must be > 0");
        require(maxAmount > 0, "Max amount must be > 0");
        withdrawWindowSec = windowSec;
        withdrawMaxCount = maxCount;
        withdrawMaxAmount = maxAmount;
        emit WithdrawLimitsSet(windowSec, maxCount, maxAmount);
    }

    function setBtcaToBtcbPaused(bool paused) external onlyOwner {
        btcaToBtcbPaused = paused;
        emit BtcaToBtcbPausedSet(paused);
    }

    /// @notice Minimum per-swap amount for BTCA→BTCB (default 1 BTCA; 0 would allow dust trades, hence disallowed)
    function setMinBtcaSwap(uint256 min) external onlyOwner {
        require(min > 0, "Min must be > 0");
        minBtcaSwap = min;
        emit MinBtcaSwapSet(min);
    }

    /// @notice Wire PowerRelease (the temperature source). address(0) = discount off (legacy behavior).
    function setPowerRelease(address _pr) external onlyOwner {
        powerRelease = IPowerRelease(_pr);
        emit PowerReleaseSet(_pr);
    }

    /// @notice Deprecated: the temperature discount moved to the NFTv2.md ladder table (see _tempDiscountBps); the single maxDiscountBps knob is no longer used.
    /// @dev  The function + storage slot are kept only to avoid slot shifts; calling it rewrites the storage value but does not affect discount behavior.
    ///      The new _tempDiscountBps ignores maxDiscountBps entirely and looks up a hardcoded ladder table.
    ///      An accidental owner call does no harm; the value is merely recorded (for post-hoc audit: a non-zero value = old code may still misread it).
    function setMaxDiscountBps(uint256 _bps) external onlyOwner {
        require(_bps <= 9000, "Max 90%");
        uint256 prev = maxDiscountBps;
        maxDiscountBps = _bps;
        emit MaxDiscountBpsDeprecated(prev);
    }

    /// @notice Returns (windowStart, count, amount). windowStart=0 means user has never swapped.
    function getUserWindowInfo(address user) external view returns (uint256 windowStart, uint256 count, uint256 amount) {
        windowStart = userWindowStart[user];
        count = userWindowCount[user];
        amount = userWindowAmount[user];
    }

    function previewTier(uint256 amount) external view returns (uint256 tierIdx, uint256 feeBps) {
        tierIdx = _tierIndex(amount);
        feeBps = tierFeesBps[tierIdx];
    }

    /// @notice Full BTCA→BTCB preview (same formula as the swapBTCAToBTCB main flow; for the frontend swap preview)
    /// @return fullOut       theoretical BTCB out before the discount (HF-scaled)
    /// @return discountBps   discount rate at the current temperature (bps; NFTv2.md ladder table lookup)
    /// @return discountedOut BTCB out after the discount
    /// @return tierBps       tiered fee (bps; 100 = 1%)
    /// @return feeBtcb       fee amount (based on discountedOut)
    /// @return userOut       BTCB the user actually receives (discountedOut - fee)
    /// @return frozen        BTCB "frozen" by the discount on this swap (fullOut - discountedOut)
    /// @return tempBp        temperature (x 1e8)
    /// @return vaultOk       added 2026-09-03: whether the vault reserve covers userOut + the fee split; for frontend disable / notices
    function previewSwapBTCAToBTCB(uint256 btcaIn) external view returns (
        uint256 fullOut, uint256 discountBps, uint256 discountedOut,
        uint256 tierBps, uint256 feeBtcb, uint256 userOut, uint256 frozen, uint256 tempBp,
        bool vaultOk
    ) {
        uint256 hf = vault.healthFactor();
        fullOut = _btcaToBtcb(btcaIn);
        if (hf < 1e18) fullOut = fullOut * hf / 1e18;

        discountBps = _tempDiscountBps();
        discountedOut = discountBps > 0 ? fullOut * (BPS - discountBps) / BPS : fullOut;
        frozen = fullOut - discountedOut;

        tierBps = _tierFeeBps(btcaIn);
        feeBtcb = discountedOut * tierBps / BPS;
        userOut = discountedOut - feeBtcb;

        tempBp = address(powerRelease) == address(0) ? 0 : powerRelease.getTemperature();

        // 2026-09-03: vaultOk reflects whether the vault reserve covers userOut + the fee split
        uint256 totalDemand = userOut;
        if (feeBtcb > 0 && address(pancakeRouter) != address(0)) {
            totalDemand += feeBtcb;
        }
        vaultOk = userOut > 0 && vault.reserve() >= totalDemand;
    }

    function depositBtcs(uint256 amount) external onlyOwner {
        btcs.safeTransferFrom(msg.sender, address(this), amount);
    }

    function setOracle(address _oracle) external onlyOwner { oracle = IPriceOracle(_oracle); }
    function setVault(address _vault) external onlyOwner { vault = IBTCBVault(_vault); }

    /// @notice Swap the BTCA token address (for generation migration: switch the btca pointer after the new token is deployed).
    ///         Pure pointer rewrite, storage layout unchanged; the fixed-supply token has no mint, payouts run on this contract's inventory.
    event BtcaSet(address indexed btca);
    function setBtca(address _b) external onlyOwner {
        require(_b != address(0), "Zero");
        btca = IBucketToken(_b);
        emit BtcaSet(_b);
    }

    /// @notice Swap the BTCC token address (for generation migration; fixed-supply payout runs on inventory, no precondition needed).
    event BtccSet(address indexed btcc);
    function setBtcc(address _b) external onlyOwner {
        require(_b != address(0), "Zero");
        btcc = IBucketToken(_b);
        emit BtccSet(_b);
    }

    /// @notice Set the PancakeSwap V2 router (entry point for the fee-split LP calls). Must be called once after deployment.
    function setPancakeRouter(address _r) external onlyOwner {
        require(_r != address(0), "Zero");
        pancakeRouter = IUniswapV2Router02(_r);
    }

    /// @notice Set the addLiquidity slippage tolerance (slipMul = BPS - bps; amountMin = intended amount x slipMul / BPS).
    ///         0 = strictest (pool price must exactly match the oracle-minted ratio); 10000 = truly unlimited (amountMin=0, the LP leg fills at pool price).
    ///         Decision of 2026-09-21: the LP leg is a market action, unrelated to the contract's internal oracle price → hard cap loosened from 2000 to BPS.
    ///         Pairing leftovers caused by the deviation stay in this contract, retrievable via owner rescue().
    function setLpSlippageBps(uint256 bps) external onlyOwner {
        require(bps <= BPS, "Max 100%");
        lpSlippageBps = bps;
    }

    /// @dev LP recipient: send to lpReceiver when configured, otherwise keep in this contract (old behavior)
    function _lpTo() internal view returns (address) {
        return lpReceiver != address(0) ? lpReceiver : address(this);
    }

    /// @notice Set the receiver of the fee-split LP (0 = LP stays in this contract)
    function setLpReceiver(address _r) external onlyOwner {
        lpReceiver = _r;
        emit LpReceiverSet(_r);
    }

    function rescue(address token, uint256 amount) external onlyOwner {
        IERC20(token).safeTransfer(owner(), amount);
    }

    /// @notice Wire the SwimRingNFT v2 contract (NFT discount source; 0 = swim ring discount off)
    function setSwimRingV2(address r) external onlyOwner {
        swimRingV2 = ISwimRingNFTLite(r);
        emit SwapRouterNftSet(address(swimRingV2), address(fitnessNft));
    }

    /// @notice Wire the FitnessNFT contract (NFT discount source; 0 = fitness discount off)
    function setFitnessNft(address r) external onlyOwner {
        fitnessNft = IFitnessNFTLite(r);
        emit SwapRouterNftSet(address(swimRingV2), address(fitnessNft));
    }

    /// @notice Set the NFT discount cap (bps; 8000 = 80%); owner-adjustable
    function setMaxNftDiscountBps(uint256 bps) external onlyOwner {
        require(bps <= 9000, "Max 90%");
        maxNftDiscountBps = bps;
        emit MaxNftDiscountBpsSet(bps);
    }

    /// @notice Emergency withdrawal: owner extracts the BTCB accumulated in lpFeePool (no LP-holder distribution this iteration; owner uses it for rescue)
    function rescueLpFeePool(address to) external onlyOwner {
        require(to != address(0), "Zero");
        uint256 amt = lpFeePool;
        lpFeePool = 0;
        btcb.safeTransfer(to, amt);
        emit LpFeePoolRescued(to, amt);
    }

    /// @notice v2 preview (with the NFT discount; for the frontend dialog display). The v1 previewSwapBTCAToBTCB is kept untouched for ABI compatibility
    /// @return fullOut       theoretical BTCB out before the discount (HF-scaled)
    /// @return discountBps   temperature discount rate (bps)
    /// @return discountedOut BTCB out after the temperature discount
    /// @return nftBps        NFT discount rate (bps; 0 = no NFTs)
    /// @return tierBps       tiered fee (bps)
    /// @return feeBtcb       original fee (discountedOut x tierBps)
    /// @return nftSaved      part saved by the NFT discount (feeBtcb x nftBps; goes to lpFeePool)
    /// @return userFee       fee the user actually pays (feeBtcb - nftSaved = fee x (1 - nftBps))
    /// @return userOut       BTCB the user actually receives (discountedOut - userFee)
    /// @return frozen        BTCB "frozen" by the temperature discount on this swap (fullOut - discountedOut)
    /// @return tempBp        temperature (x 1e8)
    /// @return vaultOk       whether the vault reserve covers userOut + the actual LP portion
    function previewSwapBTCAToBTCBv2(
        uint256 btcaIn,
        uint256[] calldata ringIds,
        uint256[] calldata fitIds
    ) external view returns (
        uint256 fullOut, uint256 discountBps, uint256 discountedOut,
        uint256 nftBps, uint256 tierBps, uint256 feeBtcb,
        uint256 nftSaved, uint256 userFee, uint256 userOut,
        uint256 frozen, uint256 tempBp, bool vaultOk
    ) {
        uint256 hf = vault.healthFactor();
        fullOut = _btcaToBtcb(btcaIn);
        if (hf < 1e18) fullOut = fullOut * hf / 1e18;

        discountBps = _tempDiscountBps();
        discountedOut = discountBps > 0 ? fullOut * (BPS - discountBps) / BPS : fullOut;
        frozen = fullOut - discountedOut;

        // v2.1: discount over the tokenIds the user ticked (same formula as swapBTCAToBTCBWithNfts)
        // 2026-12-01 semantics fix: nftSaved = fee x nftBps (the discount applies to the fee, same as the main flow)
        nftBps = _nftDiscountBpsOfIds(msg.sender, ringIds, fitIds);
        tierBps = _tierFeeBps(btcaIn);
        feeBtcb = discountedOut * tierBps / BPS;
        nftSaved = nftBps > 0 ? feeBtcb * nftBps / BPS : 0;
        if (nftSaved > feeBtcb) nftSaved = feeBtcb;
        userFee = feeBtcb - nftSaved;
        userOut = discountedOut - userFee;

        tempBp = address(powerRelease) == address(0) ? 0 : powerRelease.getTemperature();

        // vaultOk reflects whether the vault reserve covers userOut + the actual LP portion (lpFee = userFee / 2)
        uint256 totalDemand = userOut + (lpFeeOf(userFee) > 0 ? lpFeeOf(userFee) : 0);
        vaultOk = userOut > 0 && vault.reserve() >= totalDemand;
    }

    function lpFeeOf(uint256 userFee) internal pure returns (uint256) { return userFee / 2; }

    // ── V4: unified payout vault (PromotionTier) ────────────────────────────────
    //   BTCC swap payouts / the LP-leg BTCA prefer taking tokens from payoutPool; falls back to this contract's own inventory when unconfigured or empty.
    address public payoutPool;

    function setPayoutPool(address _p) external onlyOwner {
        require(_p != address(0), "Zero");
        payoutPool = _p;
        emit PayoutPoolSet(_p);
    }

    /// @dev Pay tokens out of payoutPool to `to`; returns false when the pool is unconfigured (caller falls back to own inventory)
    function _payoutFromPool(address token, address to, uint256 amount) internal returns (bool) {
        if (payoutPool == address(0)) return false;
        IPayoutPool(payoutPool).payoutTokens(token, to, amount);
        return true;
    }

    event PayoutPoolSet(address indexed pool);

    // minBtcaSwap borrows 1 slot from __gap: 26 → 25; the fee split borrows 2 more: 25 → 23; lpReceiver borrows 1 more: 23 → 22;
    // the temperature discount borrows 4 more: 22 → 18 (powerRelease / maxDiscountBps / frozenBTCB mapping / totalFrozenBTCB);
    // the NFT discount borrows 4 more: 18 → 14 (swimRingV2 / fitnessNft / maxNftDiscountBps / lpFeePool);
    // the unified payout vault borrows 1 more: 14 → 13 (payoutPool)
    uint256[13] private __gap;
}

/// @notice Unified payout vault interface (PromotionTier V10 payoutTokens)
interface IPayoutPool {
    function payoutTokens(address token, address to, uint256 amount) external;
}
