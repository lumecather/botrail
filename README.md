# BotRail

BotRail lets an NFT trading bot pay a seller and collect service fees in the same transaction. The buyer selects a plan and authorizes a currency, collection and spending limit. The bot executes through an approved marketplace adapter. BotRail enforces the limit and distributes the payment in tUSD8 on QDay Aevum.

[Interactive demo](https://lumecather.github.io/botrail/) · [Confirmed Aevum purchase](https://explorer-test.qday.info/tx/0x35b1697e3a92e382f66f5d16a47b21aea3067263825f15ded227e33e0608f326)

## What ran on Aevum

The registered bot bought Demo NFT #42. The buyer spent **0.515 tUSD8** from a **0.60 tUSD8** budget. The sale price was **0.50 tUSD8**, the service fee **0.01 tUSD8**, and the protocol fee **0.005 tUSD8**. The seller, service fee recipient and protocol owner shared one address for this deployment. The transaction contains separate transfers for the three amounts.

The browser demo also completed a [second purchase through Rabby](https://explorer-test.qday.info/tx/0x56debfc182930388cdb20df88d963d332a5285647be86a29c12663e18e510524). The buyer spent **0.2575 tUSD8** and received NFT #42 from a fresh collection. The transaction paid **0.25 tUSD8** to the seller, **0.005 tUSD8** in service fees, and **0.0025 tUSD8** in protocol fees.

| Contract | Aevum testnet address |
|---|---|
| BotRail | [`0x3894926B4ce70Fb023d53Acb44bf500578B6dC7c`](https://explorer-test.qday.info/address/0x3894926B4ce70Fb023d53Acb44bf500578B6dC7c) |
| Original demo marketplace | [`0x4653204784964fe1FaCD72fFB6ab80952D5Cf4C4`](https://explorer-test.qday.info/address/0x4653204784964fe1FaCD72fFB6ab80952D5Cf4C4) |
| Original demo NFT | [`0xF5086EFeF4f4f2bA5cf3E8fd0121b91D6287E979`](https://explorer-test.qday.info/address/0xF5086EFeF4f4f2bA5cf3E8fd0121b91D6287E979) |
| tUSD8 | [`0x456569838f1d43009A91ebA4263147Afd7233483`](https://explorer-test.qday.info/address/0x456569838f1d43009A91ebA4263147Afd7233483) |

## Try the interface

The default page shows the executed trade and its explorer link. Open **another demo listing** to run a fresh purchase with the deployment's test wallets.

1. As the deployment owner, run the script below and paste the printed **Market** address into the page.
2. Connect the buyer wallet on Aevum. Enter its address and click **Authorize bot**. Confirm the exact tUSD8 allowance and the limited authorization. The buyer needs at least **0.2575 tUSD8** and both wallets need tQDAY for gas.
3. Switch the selected account in the wallet to the registered bot key. Keep the buyer address in the form. Click **Execute as bot** and confirm the transaction. The page shows the new owner, the remaining authorization budget and a transaction link.

```bash
forge script script/OpenDemoListing.s.sol:OpenDemoListing \
  --rpc-url https://rpc-test.qday.info --account botrail-seller \
  --sender 0x0863afFcEDa9c4caa097254aD7AD4E4bc4A7a422 \
  --optimize --legacy --broadcast --slow
```

The script deploys a new collection and listing at **0.25 tUSD8**. Each demo adapter represents a single sale. The page talks to Aevum over JSON-RPC and the browser wallet signs locally.

## Architecture

- `BotRail.sol` tracks bot plans, versioned user authorizations and spending limits. A bot purchase checks the caller, active plan, approved adapter and asset restriction before spending. Service and protocol fees are paid in the settlement currency.
- `DemoMarketAdapter.sol` provides a fixed-price NFT listing. It validates the asset, currency and price and fills orders from the authorized BotRail instance.
- `test/` includes Foundry tests for bot management, purchases, sales, mandate lifecycle and the demo marketplace.
- `docs/` hosts the static demo. In GitHub Pages settings, publish the `/docs` folder from `main`.

## Build and test

```bash
git submodule update --init --recursive
forge build --optimize
FOUNDRY_INVARIANT_FAIL_ON_REVERT=true forge test --optimize -vv
```

The demo targets Aevum testnet (chain ID 44005) and uses Solidity 0.8.24, Foundry and OpenZeppelin Contracts v5.0.2 (MIT). The website bundles ethers under its MIT license in `docs/vendor/`.
