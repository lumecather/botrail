// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {BotRail, RailAsset} from "../src/BotRail.sol";
import {DemoMarketAdapter} from "../src/DemoMarketAdapter.sol";
import {RailTestNFT, RailTestToken} from "./botrail.invariant.t.sol";

contract DemoMarketAdapterTest is Test {
    BotRail rail;
    DemoMarketAdapter market;
    RailTestNFT nft;
    RailTestToken pay;
    address constant SELLER = address(0x5151);
    address constant BUYER = address(0xB001);
    address constant KEY = address(0xB07);
    address constant SERVICE = address(0xFEE);

    function setUp() public {
        rail = new BotRail(100);
        nft = new RailTestNFT();
        pay = new RailTestToken();
        nft.mint(SELLER, 42);
        vm.startPrank(SELLER);
        market = new DemoMarketAdapter(address(rail), nft, 42, pay, 100);
        nft.approve(address(market), 42);
        vm.stopPrank();

        rail.setAdapterAllowed(address(market), true);
        uint256 id = rail.registerBot(KEY, SERVICE);
        uint256[] memory plans = new uint256[](1);
        plans[0] = rail.addPlan(id, "Demo", 200);
        pay.mint(BUYER, 120);
        vm.startPrank(BUYER);
        pay.approve(address(rail), 120);
        rail.authorizeBot(
            id,
            BotRail.Authorization(address(pay), 0, BotRail.TradeMode.Limited, true, 120, 100),
            plans,
            new address[](0)
        );
        vm.stopPrank();
    }

    function trade() internal view returns (BotRail.Trade memory) {
        return BotRail.Trade(BUYER, 1, 0, address(market), address(pay), RailAsset(address(nft), 42, 1));
    }

    function test_BotBuysListedNft() external {
        BotRail.Trade memory t = trade();
        vm.prank(KEY);
        rail.buy(t, 103, "");
        assertEq(nft.ownerOf(42), BUYER);
        assertEq(pay.balanceOf(BUYER), 17);
        assertEq(pay.balanceOf(SELLER), 100);
        assertEq(pay.balanceOf(SERVICE), 2);
        assertEq(pay.balanceOf(address(this)), 1);
        (,,,, uint256 budget,) = rail.authorizations(BUYER, 1);
        assertEq(budget, 17);
        assertTrue(market.closed());
        vm.expectRevert(DemoMarketAdapter.ListingClosed.selector);
        market.quoteBuy(address(pay), t.asset, "");
    }

    function test_CancelBlocksBotPurchase() external {
        vm.prank(SELLER);
        market.cancel();
        BotRail.Trade memory t = trade();
        vm.expectRevert(DemoMarketAdapter.ListingClosed.selector);
        vm.prank(KEY);
        rail.buy(t, 103, "");
        assertEq(nft.ownerOf(42), SELLER);
        assertEq(pay.balanceOf(BUYER), 120);
    }

    function test_RejectsWrongAssetAndDirectFill() external {
        RailAsset memory asset = RailAsset(address(nft), 43, 1);
        vm.expectRevert(DemoMarketAdapter.WrongOrder.selector);
        market.quoteBuy(address(pay), asset, "");
        asset.id = 42;
        vm.expectRevert(DemoMarketAdapter.OnlyRail.selector);
        market.buy(address(pay), asset, BUYER, 100, "");
    }
}
