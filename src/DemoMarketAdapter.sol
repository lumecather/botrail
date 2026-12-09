// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.24;

import {IBotRailAdapter, RailAsset} from "./BotRail.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @title Single-listing NFT market for the BotRail demo
/// @notice The deployer offers one ERC-721 at a fixed ERC-20 price and keeps custody until purchase.
contract DemoMarketAdapter is IBotRailAdapter {
    using SafeERC20 for IERC20;

    address public immutable rail;
    address public immutable seller;
    IERC721 public immutable collection;
    uint256 public immutable tokenId;
    IERC20 public immutable currency;
    uint256 public immutable askingPrice;
    bool public closed;

    error InvalidListing();
    error WrongOrder();
    error ListingClosed();
    error OnlyRail();
    error OnlySeller();
    error InexactPayment();
    error SellNotSupported();

    event Purchased(address indexed buyer, uint256 price);
    event Cancelled();

    /// @dev Deploy from the seller wallet, then approve this adapter on the NFT contract.
    constructor(address rail_, IERC721 collection_, uint256 id_, IERC20 currency_, uint256 price_) {
        if (
            rail_.code.length == 0 || address(currency_).code.length == 0 || address(collection_) == address(currency_)
                || price_ == 0 || collection_.ownerOf(id_) != msg.sender
        ) revert InvalidListing();
        rail = rail_;
        seller = msg.sender;
        collection = collection_;
        tokenId = id_;
        currency = currency_;
        askingPrice = price_;
    }

    function cancel() external {
        if (msg.sender != seller) revert OnlySeller();
        if (closed) revert ListingClosed();
        closed = true;
        emit Cancelled();
    }

    /// @dev The listing is identified by this adapter's address, so order must be empty.
    function quoteBuy(address payment, RailAsset calldata asset, bytes calldata order)
        external
        view
        override
        returns (uint256)
    {
        _checkListing(payment, asset, order);
        return askingPrice;
    }

    function buy(address payment, RailAsset calldata asset, address buyer, uint256 price, bytes calldata order)
        external
        override
    {
        if (msg.sender != rail) revert OnlyRail();
        _checkListing(payment, asset, order);
        if (price != askingPrice || buyer == address(0) || buyer == seller) revert WrongOrder();

        // A failed transfer reverts the entire purchase and reopens the listing.
        closed = true;
        collection.safeTransferFrom(seller, buyer, tokenId);

        // BotRail has already funded the adapter with the gross price.
        uint256 beforePayment = currency.balanceOf(seller);
        currency.safeTransfer(seller, price);
        if (currency.balanceOf(seller) != beforePayment + price) revert InexactPayment();
        emit Purchased(buyer, price);
    }

    /// @notice This market accepts purchases of its listed NFT.
    function sell(address, RailAsset calldata, bytes calldata) external pure override {
        revert SellNotSupported();
    }

    function _checkListing(address payment, RailAsset calldata asset, bytes calldata order) private view {
        if (closed) revert ListingClosed();
        if (
            payment != address(currency) || asset.token != address(collection) || asset.id != tokenId
                || asset.amount != 1 || order.length != 0
        ) revert WrongOrder();
    }
}
