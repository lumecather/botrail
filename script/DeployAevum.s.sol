// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.24;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BotRail, RailAsset} from "../src/BotRail.sol";
import {DemoMarketAdapter} from "../src/DemoMarketAdapter.sol";

contract AevumDemoNFT is ERC721 {
    constructor(address seller) ERC721("BotRail Demo", "RAIL") {
        _mint(seller, 42);
    }
}

/// @notice Run each phase with the corresponding local Foundry keystore signer.
contract DeployAevum is Script {
    IERC20 constant USD = IERC20(0x456569838f1d43009A91ebA4263147Afd7233483);
    uint256 constant PRICE = 500_000;
    uint256 constant TOTAL = 515_000;
    uint256 constant BUDGET = 600_000;

    modifier aevum() {
        require(block.chainid == 44005 && address(USD).code.length > 0, "Wrong network");
        _;
    }

    function deploy(address botKey, address service) external aevum {
        require(service != address(0) && botKey != address(0), "Missing address");
        vm.startBroadcast();
        BotRail rail = new BotRail(100);
        address seller = rail.owner();
        AevumDemoNFT nft = new AevumDemoNFT(seller);
        DemoMarketAdapter market = new DemoMarketAdapter(address(rail), nft, 42, USD, PRICE);
        nft.approve(address(market), 42);
        rail.setAdapterAllowed(address(market), true);
        uint256 id = rail.registerBot(botKey, service);
        rail.addPlan(id, "Demo 2%", 200);
        vm.stopBroadcast();
        console2.log("BotRail", address(rail));
        console2.log("NFT", address(nft));
        console2.log("Market", address(market));
        console2.log("Bot ID", id);
    }

    function authorize(DemoMarketAdapter market) external aevum {
        require(!market.closed() && address(market.currency()) == address(USD), "Invalid market");
        BotRail rail = BotRail(market.rail());
        uint256[] memory plans = new uint256[](1);
        address[] memory assets = new address[](1);
        assets[0] = address(market.collection());
        vm.startBroadcast();
        require(USD.approve(address(rail), TOTAL), "Approve failed");
        rail.authorizeBot(
            1, BotRail.Authorization(address(USD), 0, BotRail.TradeMode.Limited, false, BUDGET, PRICE), plans, assets
        );
        vm.stopBroadcast();
    }

    function purchase(DemoMarketAdapter market, address buyer) external aevum {
        BotRail rail = BotRail(market.rail());
        require(!market.closed() && market.askingPrice() == PRICE, "Listing unavailable");
        require(buyer != market.seller() && USD.balanceOf(buyer) >= TOTAL, "Check buyer");
        BotRail.Trade memory t = BotRail.Trade(
            buyer, 1, 0, address(market), address(USD), RailAsset(address(market.collection()), market.tokenId(), 1)
        );
        vm.startBroadcast();
        rail.buy(t, TOTAL, "");
        vm.stopBroadcast();
        require(market.collection().ownerOf(market.tokenId()) == buyer, "Delivery failed");
    }
}
