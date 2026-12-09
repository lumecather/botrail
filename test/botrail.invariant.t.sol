// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {BotRail, IBotRailAdapter, RailAsset} from "../src/BotRail.sol";
import {ERC721Holder} from "@openzeppelin/contracts/token/ERC721/utils/ERC721Holder.sol";

contract RailTestToken is ERC20 {
    constructor() ERC20("Test Payment", "PAY") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract RailTestNFT is ERC721 {
    constructor() ERC721("Test NFT", "TNFT") {}

    function mint(address to, uint256 id) external {
        _mint(to, id);
    }
}

contract RailTestMarket is IBotRailAdapter, ERC721Holder {
    address immutable rail;

    constructor(address rail_) {
        rail = rail_;
    }

    function quoteBuy(address, RailAsset calldata, bytes calldata order) external pure returns (uint256 price) {
        (price,) = abi.decode(order, (uint256, bool));
    }

    function buy(address, RailAsset calldata asset, address buyer, uint256, bytes calldata order) external {
        require(msg.sender == rail);
        (, bool skipDelivery) = abi.decode(order, (uint256, bool));
        if (skipDelivery) return;
        if (asset.id == 0) {
            require(ERC20(asset.token).transfer(buyer, asset.amount));
        } else {
            ERC721(asset.token).transferFrom(address(this), buyer, asset.id);
        }
    }

    function sell(address payment, RailAsset calldata asset, bytes calldata order) external {
        require(msg.sender == rail);

        (address buyer, uint256 price) = abi.decode(order, (address, uint256));

        ERC721(asset.token).transferFrom(address(this), buyer, asset.id);
        require(ERC20(payment).transfer(rail, price));
    }
}

contract BotRailHandler is Test {
    struct PurchaseCase {
        uint256 price;
        uint256 service;
        uint256 protocol;
        uint256 total;
        uint256 maxTotal;
        bool direct;
        bool wrongCaller;
        bool skipDelivery;
    }

    uint256 public constant START_BALANCE = 1e30;
    uint256 public constant PROTOCOL_BPS = 100;
    uint256 private constant MAX_BOTS = 5;
    uint256 private constant MAX_PLANS = 5;
    address public constant BUYER = address(0xB001);
    address public constant ADMIN = address(0xA001);
    address public constant OUTSIDER = address(0xDEAD);

    BotRail public immutable rail;
    RailTestToken public immutable payment;
    RailTestToken public immutable assetToken;
    RailTestNFT public immutable nft;
    RailTestMarket public immutable market;

    uint256 public botCount;
    uint256 public attempts;
    uint256 public grossPaid;
    uint256 public feesPaidToProtocol;
    uint256 public totalDebited;
    uint256 public assetUnitsBought;
    bool public adapterEnabled = true;

    mapping(uint256 => BotRail.Bot) private expectedBots;
    mapping(uint256 => mapping(uint256 => BotRail.Plan)) private expectedPlans;
    mapping(uint256 => BotRail.Authorization) private expectedAuth;
    mapping(uint256 => uint64) private expectedVersion;
    mapping(uint256 => uint256) private selectedPlan;
    mapping(uint256 => address) private selectedAsset;
    mapping(uint256 => BotRail.Stats) private expectedStats;
    mapping(address => uint256) private feesPaidToService;
    mapping(uint256 => address) public expectedNFTOwner;

    constructor(
        BotRail rail_,
        RailTestToken payment_,
        RailTestToken assetToken_,
        RailTestNFT nft_,
        RailTestMarket market_
    ) {
        rail = rail_;
        payment = payment_;
        assetToken = assetToken_;
        nft = nft_;
        market = market_;
    }

    function register(uint256 seed, bool invalid) external {
        if (botCount == MAX_BOTS) return;
        uint256 id = botCount + 1;
        address owner = address(uint160(0x1000 + seed % 3));
        address key = address(uint160(0x2000 + id));
        address recipient = feeRecipient(seed);
        vm.prank(owner);
        (bool success, bytes memory result) =
            address(rail).call(abi.encodeCall(rail.registerBot, (invalid ? address(0) : key, recipient)));
        _expect(success, result, invalid ? abi.encodeWithSelector(BotRail.ZeroAddress.selector) : bytes(""));
        if (invalid) return;
        assertEq(abi.decode(result, (uint256)), id);
        botCount = id;
        expectedBots[id] = BotRail.Bot(owner, key, recipient, 0, true, true);
    }

    function feeRecipient(uint256 seed) public pure returns (address) {
        return address(uint160(0x3000 + seed % 4));
    }

    function addPlan(uint256 botSeed, uint256 rateSeed, bool outsider) external {
        if (botCount == 0) return;
        uint256 id = 1 + botSeed % botCount;
        BotRail.Bot storage bot = expectedBots[id];
        if (bot.planCount == MAX_PLANS) return;
        uint16 rate = uint16(rateSeed % 3201);
        bytes memory errorData;
        if (outsider) errorData = abi.encodeWithSelector(BotRail.NotBotOwner.selector, id);
        else if (rate > 3000) errorData = abi.encodeWithSelector(BotRail.FeeTooHigh.selector, rate, 3000);
        vm.prank(outsider ? OUTSIDER : bot.owner);
        (bool success, bytes memory result) = address(rail).call(abi.encodeCall(rail.addPlan, (id, "Test", rate)));
        _expect(success, result, errorData);
        if (!success) return;
        assertEq(abi.decode(result, (uint256)), bot.planCount);
        expectedPlans[id][bot.planCount] = BotRail.Plan(rate, true);
        ++bot.planCount;
    }

    function manageBot(uint256 botSeed, uint256 seed, uint8 action, bool enabled, bool outsider) external {
        if (botCount == 0) return;
        uint256 id = 1 + botSeed % botCount;
        BotRail.Bot storage bot = expectedBots[id];
        address key = address(uint160(0x2100 + seed % 4));
        address recipient = feeRecipient(seed);
        uint256 kind = action % 3;
        bytes memory callData = kind == 0
            ? abi.encodeCall(rail.updateBot, (id, key, recipient))
            : kind == 1
                ? abi.encodeCall(rail.setBotActive, (id, enabled))
                : abi.encodeCall(rail.setBotStatsEnabled, (id, enabled));
        vm.prank(outsider ? OUTSIDER : bot.owner);
        (bool success, bytes memory result) = address(rail).call(callData);
        _expect(success, result, outsider ? abi.encodeWithSelector(BotRail.NotBotOwner.selector, id) : bytes(""));
        if (!success) return;
        if (kind == 0) {
            bot.botKey = key;
            bot.feeRecipient = recipient;
        } else if (kind == 1) {
            bot.active = enabled;
        } else {
            bot.statsEnabled = enabled;
        }
    }

    function managePlan(uint256 botSeed, uint256 planSeed, bool enabled, bool outsider) external {
        if (botCount == 0) return;
        uint256 id = 1 + botSeed % botCount;
        BotRail.Bot storage bot = expectedBots[id];
        uint256 planId = planSeed % (uint256(bot.planCount) + 1);
        bytes memory errorData;
        if (outsider) errorData = abi.encodeWithSelector(BotRail.NotBotOwner.selector, id);
        else if (planId == bot.planCount) errorData = abi.encodeWithSelector(BotRail.PlanNotFound.selector, id, planId);
        vm.prank(outsider ? OUTSIDER : bot.owner);
        (bool success, bytes memory result) =
            address(rail).call(abi.encodeCall(rail.setPlanActive, (id, planId, enabled)));
        _expect(success, result, errorData);
        if (success) expectedPlans[id][planId].active = enabled;
    }

    function authorize(uint256 botSeed, uint256 planSeed, uint256 seed, uint8 modeSeed) external {
        if (botCount == 0) return;
        uint256 id = 1 + botSeed % botCount;
        BotRail.Bot storage bot = expectedBots[id];
        if (bot.planCount == 0) return;
        uint256 planId = planSeed % bot.planCount;
        uint256 mode = modeSeed % 3;
        bool limited = mode != 2;
        BotRail.Authorization memory settings = BotRail.Authorization({
            paymentToken: limited ? address(payment) : address(0),
            expiresAt: seed % 2 == 0 ? 0 : uint64(block.timestamp + 30),
            mode: limited ? BotRail.TradeMode.Limited : BotRail.TradeMode.Unrestricted,
            allowAnyAsset: mode == 1,
            remainingBudget: limited ? seed % 2401 : 0,
            maxPricePerBuy: limited ? 300 + seed % 701 : 0
        });
        uint256[] memory planIds = new uint256[](1);
        planIds[0] = planId;
        address[] memory allowedAssets = new address[](mode == 0 ? 1 : 0);
        if (mode == 0) allowedAssets[0] = seed % 4 < 2 ? address(nft) : address(assetToken);
        bytes memory errorData;
        if (!bot.active) {
            errorData = abi.encodeWithSelector(BotRail.BotNotActive.selector, id);
        } else if (!expectedPlans[id][planId].active) {
            errorData = abi.encodeWithSelector(BotRail.PlanNotActive.selector, id, planId);
        }
        vm.prank(BUYER);
        (bool success, bytes memory result) =
            address(rail).call(abi.encodeCall(rail.authorizeBot, (id, settings, planIds, allowedAssets)));
        _expect(success, result, errorData);
        if (!success) return;
        expectedAuth[id] = settings;
        selectedPlan[id] = planId;
        selectedAsset[id] = mode == 0 ? allowedAssets[0] : address(0);
        ++expectedVersion[id];
    }

    function revoke(uint256 seed) external {
        if (botCount == 0) return;
        uint256 id = 1 + seed % botCount;
        vm.prank(BUYER);
        rail.revokeBot(id);
        delete expectedAuth[id];
    }

    function advanceTime(uint256 seed) external {
        vm.warp(block.timestamp + seed % 61);
    }

    function allowAdapter(bool enabled) external {
        vm.prank(ADMIN);
        rail.setAdapterAllowed(address(market), enabled);
        adapterEnabled = enabled;
    }

    function purchase(uint256 botSeed, uint256 planSeed, uint256 priceSeed, uint8 variant) external {
        if (botCount == 0) return;
        uint256 id = 1 + botSeed % botCount;
        BotRail.Bot storage bot = expectedBots[id];
        if (bot.planCount == 0) return;
        uint256 planId = planSeed % bot.planCount;
        PurchaseCase memory scenario;
        scenario.price = 1 + priceSeed % 1000;
        scenario.direct = (variant & 1) != 0;
        scenario.wrongCaller = variant % 8 >= 6;
        bool tooExpensive = variant % 5 == 0;
        scenario.skipDelivery = variant % 7 == 0 && !tooExpensive;
        scenario.service = scenario.price * expectedPlans[id][planId].feeBps / 10_000;
        scenario.protocol = scenario.price * PROTOCOL_BPS / 10_000;
        scenario.total = scenario.price + scenario.service + scenario.protocol;
        scenario.maxTotal = tooExpensive ? scenario.total - 1 : scenario.total;
        bool useERC20 = (variant & 2) != 0;
        uint256 attempt = ++attempts;
        RailAsset memory asset =
            useERC20 ? RailAsset(address(assetToken), 0, 1 + priceSeed % 10) : RailAsset(address(nft), attempt, 1);
        if (!useERC20) {
            nft.mint(address(market), attempt);
            expectedNFTOwner[attempt] = address(market);
        }
        BotRail.Trade memory trade = BotRail.Trade(BUYER, id, planId, address(market), address(payment), asset);
        if (!_submitPurchase(trade, scenario, bot.botKey)) return;
        if (!scenario.direct && expectedAuth[id].mode == BotRail.TradeMode.Limited) {
            expectedAuth[id].remainingBudget -= scenario.total;
        }
        if (useERC20) assetUnitsBought += asset.amount;
        else expectedNFTOwner[attempt] = BUYER;
        totalDebited += scenario.total;
        grossPaid += scenario.price;
        feesPaidToProtocol += scenario.protocol;
        feesPaidToService[bot.feeRecipient] += scenario.service;
        if (bot.statsEnabled) {
            BotRail.Stats storage summary = expectedStats[id];
            ++summary.buys;
            summary.buyVolume += scenario.price;
            summary.serviceFees += scenario.service;
            summary.protocolFees += scenario.protocol;
        }
    }

    function _submitPurchase(BotRail.Trade memory trade, PurchaseCase memory scenario, address key)
        internal
        returns (bool)
    {
        bytes memory order = abi.encode(scenario.price, scenario.skipDelivery);
        bytes memory errorData = _purchaseError(trade, scenario);
        bytes memory callData = scenario.direct
            ? abi.encodeCall(rail.buyNow, (trade, scenario.maxTotal, order))
            : abi.encodeCall(rail.buy, (trade, scenario.maxTotal, order));
        vm.prank(scenario.wrongCaller ? OUTSIDER : (scenario.direct ? BUYER : key));
        (bool success, bytes memory result) = address(rail).call(callData);
        _expect(success, result, errorData);
        return success;
    }

    function _purchaseError(BotRail.Trade memory trade, PurchaseCase memory scenario)
        internal
        view
        returns (bytes memory)
    {
        uint256 id = trade.botId;
        uint256 planId = trade.planId;
        if (scenario.direct && scenario.wrongCaller) return abi.encodeWithSelector(BotRail.NoPermission.selector);
        if (!expectedBots[id].active) return abi.encodeWithSelector(BotRail.BotNotActive.selector, id);
        if (scenario.wrongCaller) return abi.encodeWithSelector(BotRail.NotBotKey.selector);
        BotRail.Authorization storage auth = expectedAuth[id];
        bool limited = auth.mode == BotRail.TradeMode.Limited;
        if (
            !scenario.direct
                && (auth.mode == BotRail.TradeMode.None
                    || (auth.expiresAt != 0 && auth.expiresAt <= block.timestamp)
                    || selectedPlan[id] != planId)
        ) return abi.encodeWithSelector(BotRail.NoPermission.selector);
        if (!expectedPlans[id][planId].active) {
            return abi.encodeWithSelector(BotRail.PlanNotActive.selector, id, planId);
        }
        if (!adapterEnabled) return abi.encodeWithSelector(BotRail.AdapterNotAllowed.selector);
        if (!scenario.direct && limited && !auth.allowAnyAsset && selectedAsset[id] != trade.asset.token) {
            return abi.encodeWithSelector(BotRail.NoPermission.selector);
        }
        if (
            scenario.total > scenario.maxTotal
                || (!scenario.direct
                    && limited
                    && (scenario.price > auth.maxPricePerBuy || scenario.total > auth.remainingBudget))
        ) {
            return abi.encodeWithSelector(BotRail.LimitExceeded.selector);
        }
        if (scenario.skipDelivery) return abi.encodeWithSelector(BotRail.BadSettlement.selector);
        return "";
    }

    function _expect(bool success, bytes memory result, bytes memory expectedError) internal pure {
        if (expectedError.length == 0) {
            assertTrue(success, "expected successful action");
        } else {
            assertFalse(success, "expected action to revert");
            assertEq(result, expectedError, "unexpected revert data");
        }
    }

    function checkRegistry() external view {
        assertEq(rail.nextBotId(), botCount + 1);
        assertEq(rail.adapterAllowed(address(market)), adapterEnabled);
        for (uint256 id = 1; id <= botCount; ++id) {
            assertEq(abi.encode(rail.viewBot(id)), abi.encode(expectedBots[id]));
            BotRail.Plan[] memory plans = rail.viewPlans(id);
            assertEq(plans.length, expectedBots[id].planCount);
            for (uint256 planId; planId < plans.length; ++planId) {
                (uint16 fee, bool active) = rail.plans(id, planId);
                bytes memory expected = abi.encode(expectedPlans[id][planId]);
                assertEq(abi.encode(plans[planId]), expected);
                assertEq(abi.encode(fee, active), expected);
            }
        }
    }

    function checkAuthorizationAndStats() external view {
        for (uint256 id = 1; id <= botCount; ++id) {
            {
                (
                    address token,
                    uint64 expiresAt,
                    BotRail.TradeMode mode,
                    bool anyAsset,
                    uint256 budget,
                    uint256 maxPrice
                ) = rail.authorizations(BUYER, id);
                assertEq(abi.encode(token, expiresAt, mode, anyAsset, budget, maxPrice), abi.encode(expectedAuth[id]));
            }
            assertEq(rail.authorizationVersion(BUYER, id), expectedVersion[id]);
            if (expectedAuth[id].mode != BotRail.TradeMode.None) {
                (uint64 version, uint16 fee) = rail.acceptedPlans(BUYER, id, selectedPlan[id]);
                assertEq(version, expectedVersion[id]);
                assertEq(fee, expectedPlans[id][selectedPlan[id]].feeBps);
                if (selectedAsset[id] != address(0)) {
                    assertEq(rail.allowedAssetVersion(BUYER, id, selectedAsset[id]), version);
                }
            }
            (
                uint256 buys,
                uint256 sells,
                uint256 buyVolume,
                uint256 sellVolume,
                uint256 serviceFees,
                uint256 protocolFees
            ) = rail.stats(id, address(payment));
            assertEq(
                abi.encode(buys, sells, buyVolume, sellVolume, serviceFees, protocolFees), abi.encode(expectedStats[id])
            );
        }
    }

    function checkSettlement() external view {
        assertEq(payment.balanceOf(BUYER), START_BALANCE - totalDebited);
        assertEq(payment.balanceOf(address(market)), grossPaid);
        assertEq(payment.balanceOf(ADMIN), feesPaidToProtocol);
        assertEq(payment.balanceOf(address(rail)), 0);
        assertEq(assetToken.balanceOf(BUYER), assetUnitsBought);
        uint256 totalService;
        for (uint256 i; i < 4; ++i) {
            address recipient = feeRecipient(i);
            assertEq(payment.balanceOf(recipient), feesPaidToService[recipient]);
            totalService += feesPaidToService[recipient];
        }
        assertEq(totalDebited, grossPaid + totalService + feesPaidToProtocol);
        for (uint256 attempt = 1; attempt <= attempts; ++attempt) {
            address expected = expectedNFTOwner[attempt];
            if (expected != address(0)) assertEq(nft.ownerOf(attempt), expected);
        }
    }
}

/// forge-config: default.invariant.fail-on-revert = true
contract BotRailInvariantTest is StdInvariant, Test {
    BotRailHandler private handler;

    function setUp() public {
        address admin = address(0xA001);
        vm.prank(admin);
        BotRail rail = new BotRail(100);
        RailTestToken payment = new RailTestToken();
        RailTestToken assetToken = new RailTestToken();
        RailTestNFT nft = new RailTestNFT();
        RailTestMarket market = new RailTestMarket(address(rail));
        handler = new BotRailHandler(rail, payment, assetToken, nft, market);
        vm.prank(admin);
        rail.setAdapterAllowed(address(market), true);
        payment.mint(handler.BUYER(), handler.START_BALANCE());
        assetToken.mint(address(market), handler.START_BALANCE());
        vm.prank(handler.BUYER());
        payment.approve(address(rail), type(uint256).max);

        handler.register(0, false);
        handler.addPlan(0, 200, false);
        handler.authorize(0, 0, 120, 1);

        bytes4[] memory selectors = new bytes4[](9);
        selectors[0] = handler.register.selector;
        selectors[1] = handler.addPlan.selector;
        selectors[2] = handler.manageBot.selector;
        selectors[3] = handler.managePlan.selector;
        selectors[4] = handler.authorize.selector;
        selectors[5] = handler.revoke.selector;
        selectors[6] = handler.advanceTime.selector;
        selectors[7] = handler.allowAdapter.selector;
        selectors[8] = handler.purchase.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector(address(handler), selectors));
    }

    function invariant_RegistryAuthorizationAndSettlement() external view {
        handler.checkRegistry();
        handler.checkAuthorizationAndStats();
        handler.checkSettlement();
    }

    function test_BotBuysNftWithinBudget() external {
        handler.purchase(0, 0, 99, 4);
        assertEq(handler.totalDebited(), 103);
        assertEq(handler.expectedNFTOwner(1), handler.BUYER());
        handler.checkAuthorizationAndStats();
        handler.checkSettlement();
    }

    function test_BotSellsNftWithMandate() external {
        RailTestNFT nft = handler.nft();
        BotRail rail = handler.rail();
        address seller = handler.BUYER();
        nft.mint(seller, 42);
        vm.prank(seller);
        nft.approve(address(rail), 42);
        assertEq(nft.getApproved(42), address(rail));
        assertEq(nft.ownerOf(42), seller);
        RailAsset memory asset = RailAsset(address(nft), 42, 1);

        vm.prank(seller);
        uint256 mandateId = rail.createSellMandate(1, asset, 97, 0);

        assertEq(rail.viewMandate(mandateId).user, seller);
        RailTestMarket market = handler.market();
        RailTestToken payment = handler.payment();
        address buyer = address(0xCAFE);

        payment.mint(address(market), 100);
        uint256 sellerBalanceBefore = payment.balanceOf(seller);

        BotRail.Trade memory t = BotRail.Trade({
            user: seller, botId: 1, planId: 0, adapter: address(market), paymentToken: address(payment), asset: asset
        });

        bytes memory order = abi.encode(buyer, uint256(100));
        BotRail.Bot memory bot = rail.viewBot(1);

        vm.prank(bot.botKey);
        rail.sell(t, mandateId, 0, order);

        assertEq(nft.ownerOf(42), buyer);
        assertEq(payment.balanceOf(seller), sellerBalanceBefore + 97);
        assertEq(payment.balanceOf(bot.feeRecipient), 2);
        assertEq(payment.balanceOf(rail.owner()), 1);
        assertEq(rail.viewMandate(mandateId).user, address(0));
    }

    function test_RejectedDeliveryRollsBackPaymentAndBudget() external {
        handler.purchase(0, 0, 99, 28);
        assertEq(handler.totalDebited(), 0);
        handler.checkAuthorizationAndStats();
        handler.checkSettlement();
    }

    function test_DirectERC20PurchaseAfterRevocationWithStatsDisabled() external {
        handler.revoke(0);
        handler.manageBot(0, 0, 2, false, false);
        handler.purchase(0, 0, 99, 3);
        assertEq(handler.totalDebited(), 103);
        assertEq(handler.assetUnitsBought(), 10);
        handler.checkRegistry();
        handler.checkAuthorizationAndStats();
        handler.checkSettlement();
    }

    struct SaleFixture {
        BotRail rail;
        RailTestNFT nft;
        RailTestToken payment;
        RailTestMarket market;
        BotRail.Trade trade;
        address seller;
        address buyer;
        address botKey;
        bytes order;
    }

    function _prepareNftSale() internal returns (SaleFixture memory s) {
        s.rail = handler.rail();
        s.nft = handler.nft();
        s.payment = handler.payment();
        s.market = handler.market();
        s.seller = handler.BUYER();
        s.buyer = address(0xCAFE);
        s.botKey = s.rail.viewBot(1).botKey;

        s.nft.mint(s.seller, 42);
        s.payment.mint(address(s.market), 100);

        vm.prank(s.seller);
        s.nft.approve(address(s.rail), 42);

        s.trade = BotRail.Trade({
            user: s.seller,
            botId: 1,
            planId: 0,
            adapter: address(s.market),
            paymentToken: address(s.payment),
            asset: RailAsset(address(s.nft), 42, 1)
        });

        s.order = abi.encode(s.buyer, uint256(100));
    }

    function test_SellBelowMinNetRevertsAndKeepsMandate() external {
        SaleFixture memory s = _prepareNftSale();
        uint256 sellerBefore = s.payment.balanceOf(s.seller);

        vm.prank(s.seller);
        uint256 id = s.rail.createSellMandate(1, s.trade.asset, 98, 0);

        vm.expectRevert(BotRail.LimitExceeded.selector);
        vm.prank(s.botKey);
        s.rail.sell(s.trade, id, 0, s.order);

        assertEq(s.nft.ownerOf(42), s.seller);
        assertEq(s.payment.balanceOf(s.seller), sellerBefore);
        assertEq(s.payment.balanceOf(address(s.market)), 100);
        assertEq(s.payment.balanceOf(address(s.rail)), 0);

        BotRail.SellMandate memory mandate = s.rail.viewMandate(id);
        assertEq(mandate.user, s.seller);
        assertEq(mandate.minNet, 98);
    }

    function test_SellWithCancelledMandateReverts() external {
        SaleFixture memory s = _prepareNftSale();

        vm.startPrank(s.seller);
        uint256 id = s.rail.createSellMandate(1, s.trade.asset, 97, 0);
        s.rail.cancelSellMandate(id);
        vm.stopPrank();

        assertEq(s.rail.viewMandate(id).user, address(0));

        vm.expectRevert(BotRail.InvalidMandate.selector);
        vm.prank(s.botKey);
        s.rail.sell(s.trade, id, 0, s.order);

        assertEq(s.nft.ownerOf(42), s.seller);
        assertEq(s.payment.balanceOf(address(s.market)), 100);
    }

    function test_SellCannotReuseExecutedMandate() external {
        SaleFixture memory s = _prepareNftSale();
        uint256 sellerBefore = s.payment.balanceOf(s.seller);

        vm.prank(s.seller);
        uint256 id = s.rail.createSellMandate(1, s.trade.asset, 97, 0);

        vm.prank(s.botKey);
        s.rail.sell(s.trade, id, 0, s.order);

        assertEq(s.rail.viewMandate(id).user, address(0));

        vm.expectRevert(BotRail.InvalidMandate.selector);
        vm.prank(s.botKey);
        s.rail.sell(s.trade, id, 0, s.order);

        assertEq(s.nft.ownerOf(42), s.buyer);
        assertEq(s.payment.balanceOf(s.seller), sellerBefore + 97);
    }

    function test_SellUnrestrictedWithoutMandate() external {
        SaleFixture memory s = _prepareNftSale();
        uint256 sellerBefore = s.payment.balanceOf(s.seller);

        BotRail.Authorization memory settings = BotRail.Authorization({
            paymentToken: address(0),
            expiresAt: 0,
            mode: BotRail.TradeMode.Unrestricted,
            allowAnyAsset: true,
            remainingBudget: 0,
            maxPricePerBuy: 0
        });

        uint256[] memory planIds = new uint256[](1);
        planIds[0] = 0;
        address[] memory allowedAssets = new address[](0);

        vm.prank(s.seller);
        s.rail.authorizeBot(1, settings, planIds, allowedAssets);

        vm.prank(s.botKey);
        s.rail.sell(s.trade, 0, 0, s.order);

        assertEq(s.nft.ownerOf(42), s.buyer);
        assertEq(s.payment.balanceOf(s.seller), sellerBefore + 97);
        assertEq(s.payment.balanceOf(s.rail.viewBot(1).feeRecipient), 2);
        assertEq(s.payment.balanceOf(s.rail.owner()), 1);
        assertEq(s.payment.balanceOf(address(s.rail)), 0);
    }
}
