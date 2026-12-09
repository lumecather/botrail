// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.24;
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC1155} from "@openzeppelin/contracts/token/ERC1155/IERC1155.sol";
import {ERC165Checker} from "@openzeppelin/contracts/utils/introspection/ERC165Checker.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @dev For ERC-20, id is zero and amount is the token quantity. For ERC-721, id is the token ID and amount is one.
struct RailAsset {
    address token;
    uint256 id;
    uint256 amount;
}

/// @title BotRail Marketplace Adapter
/// @notice Quotes and executes orders on a specific marketplace.
interface IBotRailAdapter {
    /// @notice Quotes the purchase price of the asset for the supplied marketplace order.
    /// @param payment ERC-20 token whose smallest unit is used for the price and fees.
    /// @param asset Asset contract, token ID and quantity as encoded in RailAsset.
    /// @param order Order data encoded for the selected adapter.
    /// @return price Price in the smallest unit of payment, excluding protocol and service fees.
    function quoteBuy(address payment, RailAsset calldata asset, bytes calldata order)
        external
        view
        returns (uint256 price);
    /// @notice Fills the order funded by BotRail and delivers the asset to the buyer.
    /// @dev The adapter must match the payment token, asset, price and recipient against the order and restrict execution to the trusted BotRail contract.
    /// @param payment ERC-20 token whose smallest unit is used for the price and fees.
    /// @param asset Asset contract, token ID and quantity as encoded in RailAsset.
    /// @param buyer Wallet that must receive the asset.
    /// @param price Purchase price in the settlement token before fees.
    /// @param order Order data encoded for the selected adapter.
    function buy(address payment, RailAsset calldata asset, address buyer, uint256 price, bytes calldata order) external;
    /// @notice Sells the asset supplied by BotRail and returns the gross proceeds to BotRail in the payment token.
    /// @dev The adapter must validate the marketplace order and accept execution calls only from the trusted BotRail contract.
    /// @param payment ERC-20 token whose smallest unit is used for the price and fees.
    /// @param asset Asset contract, token ID and quantity as encoded in RailAsset.
    /// @param order Order data encoded for the selected adapter.
    function sell(address payment, RailAsset calldata asset, bytes calldata order) external;
}

/// @title BotRail
/// @notice Routes ERC-20 and ERC-721 purchases and sales through approved adapters.
/// @dev Prices, budgets and fees use the smallest unit of the settlement token.
contract BotRail is Ownable, ReentrancyGuard {
    /// @notice Protocol fee as a share of the gross trade price, in basis points.
    uint256 public immutable protocolFeeBps;
    /// @notice Maximum protocol fee rate, equal to 1% of the gross trade price.
    uint256 public constant MAX_PROTOCOL_FEE_BPS = 100;
    /// @notice Maximum service fee rate, equal to 30% of the gross trade price.
    uint256 public constant MAX_FEE_BPS = 3000;

    using SafeERC20 for IERC20;
    uint256 private constant BPS = 10_000;

    /// @dev Asset types supported for order execution.
    enum AssetKind {
        ERC20,
        ERC721
    }
    /// @notice Whether the protocol permits trades through the adapter.
    mapping(address => bool) public adapterAllowed;

    /// @dev Identifies the parties, plan, adapter, settlement token and asset for a trade.
    struct Trade {
        address user;
        uint256 botId;
        uint256 planId;
        address adapter;
        address paymentToken;
        RailAsset asset;
    }

    /// @dev A single-use instruction to sell a specific asset for at least the specified net proceeds.
    struct SellMandate {
        address user;
        uint256 botId;
        uint64 version;
        uint64 expiresAt;
        RailAsset asset;
        uint256 minNet;
    }
    /// @notice ID of the next single-use sell mandate.
    uint256 public nextMandateId = 1;
    mapping(uint256 => SellMandate) private mandates;

    /// @dev Both fees are denominated in the settlement token's smallest unit.
    struct Fees {
        uint256 service;
        uint256 protocol;
    }

    /// @dev Totals for successful trades executed while counters were enabled.
    struct Stats {
        uint256 buys;
        uint256 sells;
        uint256 buyVolume;
        uint256 sellVolume;
        uint256 serviceFees;
        uint256 protocolFees;
    }
    /// @notice Totals by bot and settlement token for periods when counters were enabled.
    mapping(uint256 => mapping(address => Stats)) public stats;

    /// @notice The configuration is incompatible with the selected mode or action.
    error InvalidConfig();
    /// @notice The asset, quantity or settlement token is unsupported.
    error UnsupportedAsset();
    /// @notice The protocol has not approved the selected adapter.
    error AdapterNotAllowed();
    /// @notice The caller is not the bot's current execution key.
    error NotBotKey();
    /// @notice The trade does not satisfy the authorization requirements.
    error NoPermission();
    /// @notice The price, total debit or net proceeds violate a trade limit.
    error LimitExceeded();
    /// @notice The transfer amounts or resulting asset ownership differ from the expected outcome.
    error BadSettlement();
    /// @notice The sell mandate is missing or its terms do not match the trade.
    error InvalidMandate();
    /// @notice Emitted when the protocol sets an adapter's permission.
    /// @param adapter Marketplace adapter contract address.
    /// @param enabled True to enable and false to disable.
    event AdapterConfigured(address indexed adapter, bool enabled);
    /// @notice Emitted when a user creates a sell mandate for a bot.
    /// @param id Sell mandate ID.
    /// @param user User's wallet address.
    /// @param botId Registered bot ID.
    event MandateCreated(uint256 indexed id, address indexed user, uint256 indexed botId);
    /// @notice Emitted when a sell mandate is executed or cancelled.
    /// @param id Sell mandate ID.
    /// @param executed True if executed and false if cancelled.
    event MandateClosed(uint256 indexed id, bool executed);
    /// @notice Emitted for every successful trade, even when trade counters are disabled.
    /// @param botId Registered bot ID.
    /// @param user User's wallet address.
    /// @param payment ERC-20 token whose smallest unit is used for the price and fees.
    /// @param isBuy True for a purchase and false for a sale.
    /// @param trade Parameters of the completed trade.
    /// @param gross Gross trade price before fees.
    /// @param fees Service and protocol fees in the settlement token.
    event TradeExecuted(
        uint256 indexed botId,
        address indexed user,
        address indexed payment,
        bool isBuy,
        Trade trade,
        uint256 gross,
        Fees fees
    );

    /// @dev Stores the bot owner, execution key, service fee recipient and bot settings.
    struct Bot {
        address owner;
        address botKey;
        address feeRecipient;
        uint32 planCount;
        bool active;
        bool statsEnabled;
    }

    /// @dev Stores the service fee rate in basis points and whether the plan is active.
    struct Plan {
        uint16 feeBps;
        bool active;
    }

    /// @dev None disables authorization. Limited enforces the configured restrictions. Unrestricted permits trades without those user-defined limits.
    enum TradeMode {
        None,
        Limited,
        Unrestricted
    }

    /// @dev In Limited mode, the budget is denominated in paymentToken and includes fees. maxPricePerBuy caps the price before fees. allowAnyAsset permits any supported asset. An expiresAt of zero means the authorization has no expiry.
    struct Authorization {
        address paymentToken;
        uint64 expiresAt;
        TradeMode mode;
        bool allowAnyAsset;
        uint256 remainingBudget;
        uint256 maxPricePerBuy;
    }

    /// @dev Stores the authorization version and the service fee rate accepted by the user.
    struct AcceptedPlan {
        uint64 version;
        uint16 feeBps;
    }

    /// @notice Authorization version in which the user allowed this asset for the bot.
    mapping(address => mapping(uint256 => mapping(address => uint64))) public allowedAssetVersion;

    /// @notice Latest authorization version for a user and bot.
    mapping(address => mapping(uint256 => uint64)) public authorizationVersion;

    /// @notice Bot plans accepted by each user, with the authorization version and fee rate.
    mapping(address => mapping(uint256 => mapping(uint256 => AcceptedPlan))) public acceptedPlans;

    /// @notice Authorization settings by user address and bot ID.
    mapping(address => mapping(uint256 => Authorization)) public authorizations;

    /// @notice ID of the next bot registration.
    uint256 public nextBotId = 1;

    /// @notice Registration details by bot ID.
    mapping(uint256 => Bot) public bots;
    /// @notice Plan details by bot ID and bot-local plan ID.
    mapping(uint256 => mapping(uint256 => Plan)) public plans;

    /// @notice Emitted when a service registers a bot.
    /// @param botId Registered bot ID.
    /// @param owner Owner of the bot registration.
    /// @param botKey Address authorized to submit trades for the bot.
    /// @param feeRecipient Wallet that receives service fees.
    event BotRegistered(uint256 indexed botId, address indexed owner, address botKey, address feeRecipient);
    /// @notice Emitted when the bot key and service fee recipient are updated.
    /// @param botId Registered bot ID.
    /// @param botKey Address authorized to submit trades for the bot.
    /// @param feeRecipient Wallet that receives service fees.
    event BotUpdated(uint256 indexed botId, address botKey, address feeRecipient);
    /// @notice Emitted when a bot's active status is set.
    /// @param botId Registered bot ID.
    /// @param active New active status.
    event BotActiveSet(uint256 indexed botId, bool active);
    /// @notice Emitted when the bot's trade counters are enabled or paused.
    /// @param botId Registered bot ID.
    /// @param enabled True to enable and false to disable.
    event BotStatsSet(uint256 indexed botId, bool enabled);
    /// @notice Emitted when a bot owner adds a plan.
    /// @param botId Registered bot ID.
    /// @param planId Plan ID within the bot.
    /// @param name Plan name for display in the user interface.
    /// @param feeBps Service fee rate in basis points (100 equals 1%).
    event PlanAdded(uint256 indexed botId, uint256 indexed planId, string name, uint16 feeBps);
    /// @notice Emitted when a plan's active status is set.
    /// @param botId Registered bot ID.
    /// @param planId Plan ID within the bot.
    /// @param active New active status.
    event PlanActiveSet(uint256 indexed botId, uint256 indexed planId, bool active);
    /// @notice Emitted when a user revokes a bot authorization.
    /// @param user User's wallet address.
    /// @param botId Registered bot ID.
    event BotRevoked(address indexed user, uint256 indexed botId);
    /// @notice Emitted when a user saves a new authorization version.
    /// @param user User's wallet address.
    /// @param botId Registered bot ID.
    /// @param version User's authorization version.
    event BotAuthorized(address indexed user, uint256 indexed botId, uint64 version);

    /// @notice A required address was zero.
    error ZeroAddress();
    /// @notice Only the bot owner may change its registration or plans.
    /// @param botId Registered bot ID.
    error NotBotOwner(uint256 botId);
    /// @notice The specified plan does not exist for this bot.
    /// @param botId Registered bot ID.
    /// @param planId Plan ID within the bot.
    error PlanNotFound(uint256 botId, uint256 planId);
    /// @notice The bot does not exist or is inactive.
    /// @param botId Registered bot ID.
    error BotNotActive(uint256 botId);
    /// @notice Authorization requires an active trading mode.
    error TradeModIsNone();

    /// @notice The specified expiry has already passed.
    /// @param expiresAt Unix expiry timestamp. Zero means the mandate has no separate expiry.
    error InvalidExpiry(uint64 expiresAt);
    /// @notice The user selected no plans.
    error NoPlansSelected();
    /// @notice An asset list was supplied while all assets were allowed.
    error UnexpectedAssetList();

    /// @notice The plan is inactive for authorization or trading.
    /// @param botId Registered bot ID.
    /// @param planId Plan ID within the bot.
    error PlanNotActive(uint256 botId, uint256 planId);
    /// @notice The supplied fee rate exceeds the permitted maximum.
    /// @param fee Supplied rate in basis points.
    /// @param max Maximum permitted fee rate in basis points.
    error FeeTooHigh(uint256 fee, uint256 max);

    /// @notice Deploys BotRail with a fixed protocol fee rate. The current contract owner receives protocol fees.
    /// @param _protocolFeeBps Protocol fee on the gross trade price, up to 100 basis points (1%).
    constructor(uint256 _protocolFeeBps) Ownable(msg.sender) {
        if (_protocolFeeBps > MAX_PROTOCOL_FEE_BPS) revert FeeTooHigh(_protocolFeeBps, MAX_PROTOCOL_FEE_BPS);
        protocolFeeBps = _protocolFeeBps;
    }

    /// @dev Restricts registration and plan changes to the specified bot's owner.
    /// @param botId Registered bot ID.
    modifier onlyBotOwner(uint256 botId) {
        if (bots[botId].owner != msg.sender) revert NotBotOwner(botId);
        _;
    }

    /// @notice Registers a bot owned by the caller with trade counters enabled.
    /// @param botKey Address authorized to submit trades for the bot.
    /// @param feeRecipient Wallet that receives service fees.
    /// @return botId New bot ID, starting at one.
    function registerBot(address botKey, address feeRecipient) external returns (uint256 botId) {
        if (botKey == address(0) || feeRecipient == address(0)) revert ZeroAddress();

        botId = nextBotId;
        ++nextBotId;

        bots[botId] = Bot({
            owner: msg.sender,
            botKey: botKey,
            feeRecipient: feeRecipient,
            planCount: 0,
            active: true,
            statsEnabled: true
        });

        emit BotRegistered(botId, msg.sender, botKey, feeRecipient);
    }

    /// @notice Updates the bot's execution key and the address that receives service fees.
    /// @param botId Registered bot ID.
    /// @param botKey Address authorized to submit trades for the bot.
    /// @param feeRecipient Wallet that receives service fees.
    function updateBot(uint256 botId, address botKey, address feeRecipient) external onlyBotOwner(botId) {
        if (botKey == address(0) || feeRecipient == address(0)) revert ZeroAddress();

        Bot storage bot = bots[botId];
        bot.botKey = botKey;
        bot.feeRecipient = feeRecipient;

        emit BotUpdated(botId, botKey, feeRecipient);
    }

    /// @notice Enables or pauses authorizations and trades for the bot.
    /// @param botId Registered bot ID.
    /// @param active New active status.
    function setBotActive(uint256 botId, bool active) external onlyBotOwner(botId) {
        bots[botId].active = active;
        emit BotActiveSet(botId, active);
    }

    /// @notice Enables or pauses updates to the bot's cumulative trade counters.
    /// @dev Existing totals are preserved. Every successful trade emits TradeExecuted regardless of this setting.
    /// @param botId Registered bot ID.
    /// @param enabled True to enable and false to disable.
    function setBotStatsEnabled(uint256 botId, bool enabled) external onlyBotOwner(botId) {
        bots[botId].statsEnabled = enabled;
        emit BotStatsSet(botId, enabled);
    }

    /// @notice Creates an active plan with a fixed service fee rate.
    /// @dev The display name is available in the PlanAdded event.
    /// @param botId Registered bot ID.
    /// @param name Plan name for display in the user interface.
    /// @param feeBps Service fee rate in basis points (100 equals 1%).
    /// @return planId New plan ID within the bot, starting at zero.
    function addPlan(uint256 botId, string calldata name, uint16 feeBps)
        external
        onlyBotOwner(botId)
        returns (uint256 planId)
    {
        if (feeBps > MAX_FEE_BPS) revert FeeTooHigh(feeBps, MAX_FEE_BPS);

        Bot storage bot = bots[botId];
        planId = bot.planCount;
        ++bot.planCount;

        plans[botId][planId] = Plan({feeBps: feeBps, active: true});

        emit PlanAdded(botId, planId, name, feeBps);
    }

    /// @notice Activates or deactivates a plan for authorizations and trades.
    /// @param botId Registered bot ID.
    /// @param planId Plan ID within the bot.
    /// @param active New active status.
    function setPlanActive(uint256 botId, uint256 planId, bool active) external onlyBotOwner(botId) {
        if (planId >= bots[botId].planCount) revert PlanNotFound(botId, planId);
        plans[botId][planId].active = active;
        emit PlanActiveSet(botId, planId, active);
    }

    /// @notice Returns the bot's registration details.
    /// @param botId Registered bot ID.
    /// @return Bot registration. All fields have their default values for an unknown bot ID.
    function viewBot(uint256 botId) external view returns (Bot memory) {
        return bots[botId];
    }

    /// @notice Returns all plans for a bot, including inactive plans.
    /// @param botId Registered bot ID.
    /// @return Plans ordered by ID. Each array index equals the corresponding plan ID.
    function viewPlans(uint256 botId) external view returns (Plan[] memory) {
        uint256 count = bots[botId].planCount;
        Plan[] memory result = new Plan[](count);

        for (uint256 i = 0; i < count; ++i) {
            result[i] = plans[botId][i];
        }

        return result;
    }

    /// @notice Authorizes a bot to trade for the caller under the selected terms.
    /// @dev Renewing authorization invalidates earlier plan selections, asset permissions and sell mandates. A Limited budget includes fees. Unrestricted mode allows a settlement token per trade. Token approvals are granted separately.
    /// @param botId Registered bot ID.
    /// @param settings Authorization mode, expiry and trading limits.
    /// @param planIds Active plans whose fee rates the user accepts.
    /// @param allowedAssets Assets permitted in Limited mode. Supply an empty list when allowing any asset.
    function authorizeBot(
        uint256 botId,
        Authorization calldata settings,
        uint256[] calldata planIds,
        address[] calldata allowedAssets
    ) external {
        if (!bots[botId].active) revert BotNotActive(botId);
        if (settings.mode == TradeMode.None) revert TradeModIsNone();
        if (settings.mode == TradeMode.Limited) {
            _requireCurrency(settings.paymentToken);
        } else if (settings.paymentToken != address(0) || settings.remainingBudget != 0 || settings.maxPricePerBuy != 0)
        {
            revert InvalidConfig();
        }
        if (settings.expiresAt != 0 && settings.expiresAt <= block.timestamp) revert InvalidExpiry(settings.expiresAt);
        if (planIds.length == 0) revert NoPlansSelected();
        if ((settings.mode == TradeMode.Unrestricted || settings.allowAnyAsset) && allowedAssets.length != 0) {
            revert UnexpectedAssetList();
        }
        uint256 planCount = bots[botId].planCount;
        uint64 version = ++authorizationVersion[msg.sender][botId];
        for (uint256 i = 0; i < planIds.length; ++i) {
            uint256 planId = planIds[i];

            if (planId >= planCount) revert PlanNotFound(botId, planId);
            Plan storage plan = plans[botId][planId];
            if (!plan.active) revert PlanNotActive(botId, planId);

            acceptedPlans[msg.sender][botId][planId] = AcceptedPlan({version: version, feeBps: plan.feeBps});
        }

        for (uint256 i = 0; i < allowedAssets.length; ++i) {
            address asset = allowedAssets[i];
            if (asset == address(0)) revert ZeroAddress();
            if (asset.code.length == 0 || asset == settings.paymentToken) revert UnsupportedAsset();

            allowedAssetVersion[msg.sender][botId][asset] = version;
        }

        authorizations[msg.sender][botId] = settings;
        emit BotAuthorized(msg.sender, botId, version);
    }

    /// @notice Revokes the bot's trading authorization for the caller's wallet.
    /// @dev The version counter persists so reconnecting cannot revive old mandates. Token approvals are managed separately.
    /// @param botId Registered bot ID.
    function revokeBot(uint256 botId) external {
        delete authorizations[msg.sender][botId];
        emit BotRevoked(msg.sender, botId);
    }

    /// @notice Allows the owner to renounce ownership when the protocol fee rate is zero.
    /// @dev Use transferOwnership to change the protocol fee recipient while the rate is nonzero.
    function renounceOwnership() public override onlyOwner {
        if (protocolFeeBps != 0) revert InvalidConfig();
        super.renounceOwnership();
    }

    /// @notice Grants or revokes permission to use a marketplace adapter.
    /// @dev Only the protocol owner can change this setting. An adapter must have deployed code to be enabled.
    /// @param adapter Marketplace adapter contract address.
    /// @param enabled True to enable and false to disable.
    function setAdapterAllowed(address adapter, bool enabled) external onlyOwner {
        if (enabled && adapter.code.length == 0) revert InvalidConfig();
        adapterAllowed[adapter] = enabled;
        emit AdapterConfigured(adapter, enabled);
    }

    /// @dev Rejects addresses without code, contracts identifying as NFTs and contracts without the expected totalSupply response. These checks cannot establish ERC-20 compliance.
    /// @param token Token contract address.
    function _requireCurrency(address token) internal view {
        if (
            token.code.length == 0 || ERC165Checker.supportsERC165InterfaceUnchecked(token, type(IERC721).interfaceId)
                || ERC165Checker.supportsERC165InterfaceUnchecked(token, type(IERC1155).interfaceId)
        ) {
            revert UnsupportedAsset();
        }
        (bool ok, bytes memory data) = token.staticcall(abi.encodeCall(IERC20.totalSupply, ()));
        if (!ok || data.length != 32) revert UnsupportedAsset();
    }

    /// @dev Validates the quantity and identifies the traded asset type for the given settlement token.
    /// @param asset Asset contract, token ID and quantity as encoded in RailAsset.
    /// @param payment ERC-20 token whose smallest unit is used for the price and fees.
    /// @return Supported asset type, either ERC20 or ERC721.
    function _checkAsset(RailAsset calldata asset, address payment) internal view returns (AssetKind) {
        if (asset.token == payment || asset.amount == 0 || asset.token.code.length == 0) revert UnsupportedAsset();
        if (ERC165Checker.supportsInterface(asset.token, type(IERC721).interfaceId)) {
            if (asset.amount != 1) revert UnsupportedAsset();
            return AssetKind.ERC721;
        }
        if (asset.id != 0) revert UnsupportedAsset();
        _requireCurrency(asset.token);
        return AssetKind.ERC20;
    }

    /// @dev Checks the bot key, authorization expiry, plan, adapter and user restrictions.
    /// @param t User, bot, plan, adapter, settlement token and asset for this trade.
    /// @return rate Service fee rate accepted in the current authorization version, in basis points.
    function _checkPermission(Trade calldata t) internal view returns (uint16 rate) {
        Bot storage bot = bots[t.botId];
        if (!bot.active) revert BotNotActive(t.botId);
        if (msg.sender != bot.botKey) revert NotBotKey();
        Authorization storage a = authorizations[t.user][t.botId];
        if (a.mode == TradeMode.None || (a.expiresAt != 0 && a.expiresAt <= block.timestamp)) revert NoPermission();
        if (a.mode == TradeMode.Limited && t.paymentToken != a.paymentToken) revert NoPermission();
        _requireCurrency(t.paymentToken);
        uint64 version = authorizationVersion[t.user][t.botId];
        AcceptedPlan storage accepted = acceptedPlans[t.user][t.botId][t.planId];
        if (version == 0 || accepted.version != version) revert NoPermission();
        if (!plans[t.botId][t.planId].active) revert PlanNotActive(t.botId, t.planId);
        if (!adapterAllowed[t.adapter]) revert AdapterNotAllowed();
        if (
            a.mode == TradeMode.Limited && !a.allowAnyAsset
                && allowedAssetVersion[t.user][t.botId][t.asset.token] != version
        ) revert NoPermission();
        return accepted.feeBps;
    }

    /// @dev Calculates each fee independently from the gross price, rounding down.
    /// @param gross Gross trade price before fees.
    /// @param rate Applicable service fee rate in basis points.
    /// @return f Service and protocol fee amounts in the settlement token's smallest unit.
    function _fees(uint256 gross, uint16 rate) internal view returns (Fees memory f) {
        f.service = Math.mulDiv(gross, rate, BPS);
        f.protocol = Math.mulDiv(gross, protocolFeeBps, BPS);
    }

    /// @dev Transfers ERC-20 tokens and checks the exact balance changes on both sides. Fee-on-transfer payments revert.
    /// @param token Token contract address.
    /// @param from Address debited by the transfer.
    /// @param to Address credited by the transfer.
    /// @param amount Amount to transfer in the token's smallest unit.
    function _transferExact(IERC20 token, address from, address to, uint256 amount) internal {
        if (from == to) revert BadSettlement();
        uint256 fromBefore = token.balanceOf(from);
        uint256 toBefore = token.balanceOf(to);
        if (from == address(this)) token.safeTransfer(to, amount);
        else token.safeTransferFrom(from, to, amount);
        if (
            fromBefore < amount || token.balanceOf(from) != fromBefore - amount
                || token.balanceOf(to) != toBefore + amount
        ) revert BadSettlement();
    }

    /// @dev Pays the service and the current protocol owner in the settlement token.
    /// @param token Token contract address.
    /// @param recipient Address owed the service fee.
    /// @param f Calculated service and protocol fee amounts.
    function _payFees(IERC20 token, address recipient, Fees memory f) internal {
        if (f.service != 0) _transferExact(token, address(this), recipient, f.service);
        if (f.protocol != 0) _transferExact(token, address(this), owner(), f.protocol);
    }

    /// @dev Funds the order and verifies delivery by checking NFT ownership or the increase in the buyer's ERC-20 balance.
    /// @param t User, bot, plan, adapter, settlement token and asset for this trade.
    /// @param payment ERC-20 token whose smallest unit is used for the price and fees.
    /// @param kind Validated asset type.
    /// @param price Purchase price in the settlement token before fees.
    /// @param order Order data encoded for the selected adapter.
    function _buyAtMarket(Trade calldata t, IERC20 payment, AssetKind kind, uint256 price, bytes calldata order)
        internal
    {
        uint256 beforeAsset;
        if (kind == AssetKind.ERC721) {
            if (IERC721(t.asset.token).ownerOf(t.asset.id) == t.user) revert BadSettlement();
        } else {
            beforeAsset = IERC20(t.asset.token).balanceOf(t.user);
        }
        _transferExact(payment, address(this), t.adapter, price);
        IBotRailAdapter(t.adapter).buy(address(payment), t.asset, t.user, price, order);
        if (kind == AssetKind.ERC721) {
            if (IERC721(t.asset.token).ownerOf(t.asset.id) != t.user) revert BadSettlement();
        } else {
            if (IERC20(t.asset.token).balanceOf(t.user) < beforeAsset + t.asset.amount) revert BadSettlement();
        }
    }

    /// @notice Buys an asset for an authorized user when called by the bot's current key.
    /// @dev In Limited mode, the price cap applies before fees and the full debit counts against the budget.
    /// @param t User, bot, plan, adapter, settlement token and asset for this trade.
    /// @param maxTotal Maximum buyer debit, including both fees.
    /// @param order Order data encoded for the selected adapter.
    function buy(Trade calldata t, uint256 maxTotal, bytes calldata order) external nonReentrant {
        uint16 rate = _checkPermission(t);
        _executeBuy(t, maxTotal, order, rate, true);
    }

    /// @notice Buys an asset for the caller in one transaction under the selected plan.
    /// @dev Requires t.user to equal msg.sender and sufficient settlement token allowance for BotRail. This purchase neither enables bot trading nor spends a bot budget.
    /// @param t User, bot, plan, adapter, settlement token and asset for this trade.
    /// @param maxTotal Maximum buyer debit, including both fees.
    /// @param order Order data encoded for the selected adapter.
    function buyNow(Trade calldata t, uint256 maxTotal, bytes calldata order) external nonReentrant {
        if (t.user != msg.sender) revert NoPermission();
        if (!bots[t.botId].active) revert BotNotActive(t.botId);
        Plan storage plan = plans[t.botId][t.planId];
        if (!plan.active) revert PlanNotActive(t.botId, t.planId);
        if (!adapterAllowed[t.adapter]) revert AdapterNotAllowed();
        _requireCurrency(t.paymentToken);
        _executeBuy(t, maxTotal, order, plan.feeBps, false);
    }

    /// @dev Enforces the purchase price cap and deducts the full cost, including fees, from the Limited budget.
    /// @param t User, bot, plan, adapter, settlement token and asset for this trade.
    /// @param price Purchase price in the settlement token before fees.
    /// @param total Total user debit, including fees.
    function _chargeBotBudget(Trade calldata t, uint256 price, uint256 total) internal {
        Authorization storage a = authorizations[t.user][t.botId];
        if (a.mode == TradeMode.Limited) {
            if (price > a.maxPricePerBuy || total > a.remainingBudget) revert LimitExceeded();
            a.remainingBudget -= total;
        }
    }

    /// @dev Settles the order, delivers the asset, pays fees and records the completed purchase.
    /// @param t User, bot, plan, adapter, settlement token and asset for this trade.
    /// @param maxTotal Maximum buyer debit, including both fees.
    /// @param order Order data encoded for the selected adapter.
    /// @param rate Applicable service fee rate in basis points.
    /// @param botOrder True for an authorized bot purchase and false for a direct purchase by the caller.
    function _executeBuy(Trade calldata t, uint256 maxTotal, bytes calldata order, uint16 rate, bool botOrder)
        internal
    {
        IERC20 payment = IERC20(t.paymentToken);
        AssetKind kind = _checkAsset(t.asset, address(payment));
        uint256 price = IBotRailAdapter(t.adapter).quoteBuy(address(payment), t.asset, order);
        if (price == 0) revert BadSettlement();
        Fees memory f = _fees(price, rate);
        uint256 total = price + f.service + f.protocol;
        if (total > maxTotal) revert LimitExceeded();
        if (botOrder) _chargeBotBudget(t, price, total);
        address recipient = bots[t.botId].feeRecipient;
        _transferExact(payment, t.user, address(this), total);
        _buyAtMarket(t, payment, kind, price, order);
        _payFees(payment, recipient, f);
        _record(t, address(payment), true, price, f);
    }

    /// @notice Authorizes a bot in Limited mode to sell the specified asset once.
    /// @dev The mandate applies only to the current authorization version. Its minimum is measured after both fees.
    /// @param botId Registered bot ID.
    /// @param asset Asset contract, token ID and quantity as encoded in RailAsset.
    /// @param minNet Minimum proceeds the user must receive after both fees.
    /// @param expiresAt Unix expiry timestamp. Zero means the mandate has no separate expiry.
    /// @return id ID of the new sell mandate.
    function createSellMandate(uint256 botId, RailAsset calldata asset, uint256 minNet, uint64 expiresAt)
        external
        returns (uint256 id)
    {
        Authorization storage a = authorizations[msg.sender][botId];
        if (a.mode != TradeMode.Limited || !bots[botId].active) revert NoPermission();
        if (a.expiresAt != 0 && a.expiresAt <= block.timestamp) revert InvalidExpiry(a.expiresAt);
        if (expiresAt != 0 && expiresAt <= block.timestamp) revert InvalidExpiry(expiresAt);
        _checkAsset(asset, a.paymentToken);
        uint64 version = authorizationVersion[msg.sender][botId];
        if (!a.allowAnyAsset && allowedAssetVersion[msg.sender][botId][asset.token] != version) revert NoPermission();
        if (minNet == 0) revert InvalidMandate();
        id = nextMandateId++;
        mandates[id] = SellMandate(msg.sender, botId, version, expiresAt, asset, minNet);
        emit MandateCreated(id, msg.sender, botId);
    }

    /// @notice Returns the terms of a single-use sell mandate.
    /// @param id Sell mandate ID.
    /// @return Sell mandate record. A zero user address indicates that no active record exists for this ID.
    function viewMandate(uint256 id) external view returns (SellMandate memory) {
        return mandates[id];
    }

    /// @notice Cancels a sell mandate created by the caller.
    /// @param id Sell mandate ID.
    function cancelSellMandate(uint256 id) external {
        if (mandates[id].user != msg.sender) revert InvalidMandate();
        delete mandates[id];
        emit MandateClosed(id, false);
    }

    /// @dev Validates and consumes the sell mandate before execution. A reverted sale restores the mandate.
    /// @param t User, bot, plan, adapter, settlement token and asset for this trade.
    /// @param id Sell mandate ID.
    /// @return minNet User's minimum proceeds after fees, or zero in Unrestricted mode.
    function _consumeMandate(Trade calldata t, uint256 id) internal returns (uint256 minNet) {
        if (authorizations[t.user][t.botId].mode == TradeMode.Unrestricted) {
            if (id != 0) revert InvalidMandate();
            return 0;
        }
        SellMandate storage m = mandates[id];
        if (m.user != t.user || m.botId != t.botId || m.version != authorizationVersion[t.user][t.botId]) {
            revert InvalidMandate();
        }
        if (m.expiresAt != 0 && m.expiresAt <= block.timestamp) revert InvalidExpiry(m.expiresAt);
        if (m.asset.token != t.asset.token || m.asset.id != t.asset.id || m.asset.amount != t.asset.amount) {
            revert InvalidMandate();
        }
        minNet = m.minNet;
        delete mandates[id];
        emit MandateClosed(id, true);
    }

    /// @dev Delivers the asset to the adapter and measures proceeds by the increase in BotRail's token balance.
    /// @param t User, bot, plan, adapter, settlement token and asset for this trade.
    /// @param payment ERC-20 token whose smallest unit is used for the price and fees.
    /// @param kind Validated asset type.
    /// @param order Order data encoded for the selected adapter.
    /// @return gross Gross proceeds in the settlement token's smallest unit.
    function _sellAtMarket(Trade calldata t, IERC20 payment, AssetKind kind, bytes calldata order)
        internal
        returns (uint256 gross)
    {
        uint256 beforePayment = payment.balanceOf(address(this));
        if (kind == AssetKind.ERC721) {
            IERC721(t.asset.token).safeTransferFrom(t.user, t.adapter, t.asset.id);
        } else {
            _transferExact(IERC20(t.asset.token), t.user, t.adapter, t.asset.amount);
        }
        IBotRailAdapter(t.adapter).sell(address(payment), t.asset, order);
        uint256 afterPayment = payment.balanceOf(address(this));
        if (afterPayment <= beforePayment) revert BadSettlement();
        gross = afterPayment - beforePayment;
    }

    /// @notice Sells an asset through an approved adapter and pays the user the net proceeds.
    /// @dev Limited mode requires a single-use sell mandate. The sale reverts if proceeds after fees fall below the applicable minimum.
    /// @param t User, bot, plan, adapter, settlement token and asset for this trade.
    /// @param mandateId Sell mandate ID in Limited mode or zero in Unrestricted mode.
    /// @param minNetFromBot Additional minimum net proceeds required by the bot.
    /// @param order Order data encoded for the selected adapter.
    function sell(Trade calldata t, uint256 mandateId, uint256 minNetFromBot, bytes calldata order)
        external
        nonReentrant
    {
        uint16 rate = _checkPermission(t);
        IERC20 payment = IERC20(t.paymentToken);
        AssetKind kind = _checkAsset(t.asset, address(payment));
        uint256 minNet = _consumeMandate(t, mandateId);
        address recipient = bots[t.botId].feeRecipient;
        uint256 gross = _sellAtMarket(t, payment, kind, order);
        Fees memory f = _fees(gross, rate);
        uint256 net = gross - f.service - f.protocol;
        if (net < minNet || net < minNetFromBot) revert LimitExceeded();
        _transferExact(payment, address(this), t.user, net);
        _payFees(payment, recipient, f);
        _record(t, address(payment), false, gross, f);
    }

    /// @dev Emits TradeExecuted and, when counters are enabled, updates totals for this bot and settlement token.
    /// @param t User, bot, plan, adapter, settlement token and asset for this trade.
    /// @param payment ERC-20 token whose smallest unit is used for the price and fees.
    /// @param isBuy True for a purchase and false for a sale.
    /// @param gross Gross trade price before fees.
    /// @param f Calculated service and protocol fee amounts.
    function _record(Trade calldata t, address payment, bool isBuy, uint256 gross, Fees memory f) internal {
        if (bots[t.botId].statsEnabled) {
            Stats storage s = stats[t.botId][payment];
            if (isBuy) {
                ++s.buys;
                s.buyVolume += gross;
            } else {
                ++s.sells;
                s.sellVolume += gross;
            }
            s.serviceFees += f.service;
            s.protocolFees += f.protocol;
        }
        emit TradeExecuted(t.botId, t.user, payment, isBuy, t, gross, f);
    }
}
