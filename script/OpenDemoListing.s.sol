// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.24;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BotRail} from "../src/BotRail.sol";
import {DemoMarketAdapter} from "../src/DemoMarketAdapter.sol";

contract RepeatDemoNFT is ERC721 {
    constructor(address seller) ERC721("BotRail Demo", "RAIL") {
        _mint(seller, 42);
    }
}

contract OpenDemoListing is Script {
    function run() external {
        require(block.chainid == 44005, "Wrong chain");
        BotRail rail = BotRail(0x3894926B4ce70Fb023d53Acb44bf500578B6dC7c);
        IERC20 usd = IERC20(0x456569838f1d43009A91ebA4263147Afd7233483);
        address seller = rail.owner();

        vm.startBroadcast(seller);
        RepeatDemoNFT nft = new RepeatDemoNFT(seller);
        DemoMarketAdapter market = new DemoMarketAdapter(address(rail), nft, 42, usd, 250_000);
        nft.approve(address(market), 42);
        rail.setAdapterAllowed(address(market), true);
        vm.stopBroadcast();
        console2.log("Market", address(market));
        console2.log("NFT", address(nft));
    }
}
