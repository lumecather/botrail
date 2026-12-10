"use strict";

const RPC = "https://rpc-test.qday.info";
const EXPLORER = "https://explorer-test.qday.info";
const CHAIN = 44005n;
const PUBLIC_RAIL = "0x3894926b4ce70fb023d53acb44bf500578b6dc7c";
const USD = "0x456569838f1d43009a91eba4263147afd7233483";
const ORIGINAL = "0x4653204784964fe1facd72ffb6ab80952d5cf4c4";
const ORIGINAL_TX = "0x35b1697e3a92e382f66f5d16a47b21aea3067263825f15ded227e33e0608f326";
const BROWSER_MARKET = "0x43934682a181abed531a9c5fd5d83c6401971762";
const BROWSER_TX = "0x56debfc182930388cdb20df88d963d332a5285647be86a29c12663e18e510524";
const SELLER = "0x0863affceda9c4caa097254ad7ad4e4bc4a7a422";
const BUYER = "0x165dc2da45c7bc7ba41a0a822d1b60ca2975075d";
const ASSET = "(address token,uint256 id,uint256 amount)";
const railAbi = [
  "error LimitExceeded()",
  "error NoPermission()",
  "error NotBotKey()",
  "function protocolFeeBps() view returns (uint256)",
  "function adapterAllowed(address) view returns (bool)",
  "function plans(uint256,uint256) view returns (uint16 feeBps,bool active)",
  "function viewBot(uint256) view returns ((address owner,address botKey,address feeRecipient,uint32 planCount,bool active,bool statsEnabled))",
  "function authorizations(address,uint256) view returns (address paymentToken,uint64 expiresAt,uint8 mode,bool allowAnyAsset,uint256 remainingBudget,uint256 maxPricePerBuy)",
  "function authorizeBot(uint256,(address,uint64,uint8,bool,uint256,uint256),uint256[],address[])",
  "function acceptedPlans(address,uint256,uint256) view returns (uint64 version,uint16 feeBps)",
  "function authorizationVersion(address,uint256) view returns (uint64)",
  "function allowedAssetVersion(address,uint256,address) view returns (uint64)",
  `function buy((address user,uint256 botId,uint256 planId,address adapter,address paymentToken,${ASSET} asset),uint256,bytes)`,
];
const marketAbi = [
  "function rail() view returns(address)", "function currency() view returns(address)",
  "function collection() view returns(address)", "function tokenId() view returns(uint256)",
  "function askingPrice() view returns(uint256)", "function seller() view returns(address)",
  "function closed() view returns(bool)",
];
const tokenAbi = [
  "function allowance(address,address) view returns(uint256)",
  "function balanceOf(address) view returns(uint256)",
  "function approve(address,uint256) returns(bool)",
];
const read = new ethers.JsonRpcProvider(RPC, Number(CHAIN), { batchMaxCount: 1 });
const token = new ethers.Contract(USD, tokenAbi, read);
const el = (id) => document.getElementById(id);
const same = (a, b) => a?.toLowerCase() === b?.toLowerCase();
const fmt = (n) => `${ethers.formatUnits(n, 6)} tUSD8`;
const short = (address) => `${address.slice(0, 8)}…${address.slice(-4)}`;
const params = new URLSearchParams(location.search);
const local = ["localhost", "127.0.0.1", "[::1]"].includes(location.hostname);
const customRail = local ? params.get("rail") : null;
const RAIL = customRail && ethers.isAddress(customRail) ? customRail : PUBLIC_RAIL;
const core = new ethers.Contract(RAIL, railAbi, read);
const marketAddress = params.get("market") || (params.get("proof") === "original" ? ORIGINAL : BROWSER_MARKET);
const proof = !customRail && (
  same(marketAddress, ORIGINAL) ? { hash: ORIGINAL_TX, price: 500000n, service: 10000n, fee: 5000n, budget: 85000n } :
    same(marketAddress, BROWSER_MARKET) ? { hash: BROWSER_TX, price: 250000n, service: 5000n, fee: 2500n, budget: 0n } : null
);
const wallet = window.rabby || window.ethereum?.providers?.find((provider) => provider.isRabby) || window.ethereum;
let data;
let account;
let busy = false;

function showReceipt(hash) {
  el("receipt").href = `${EXPLORER}/tx/${hash}`;
  el("receipt").hidden = false;
}

function updateButtons() {
  const buyer = el("buyer").value.trim();
  const ready = !busy && data?.active && !data.closed && ethers.isAddress(buyer) && !same(buyer, data.seller);
  el("authorize").disabled = !ready || !same(account, buyer);
  el("simulate").disabled = !ready;
  el("buy").disabled = !ready || !same(account, data.bot.botKey);
  el("verify").disabled = busy;
  el("replay").disabled = busy;
  el("connect").disabled = busy;
}

async function load() {
  if (customRail && !ethers.isAddress(customRail)) throw new Error("Enter a valid BotRail address.");
  if (!ethers.isAddress(marketAddress)) throw new Error("Enter a valid adapter address.");
  if (!(await core.adapterAllowed(marketAddress))) throw new Error("BotRail has not approved this adapter.");
  const market = new ethers.Contract(marketAddress, marketAbi, read);
  const [rail, currency, collection, id, price, closed, seller, bot, plan, bps] = await Promise.all([
    market.rail(), market.currency(), market.collection(), market.tokenId(), market.askingPrice(),
    market.closed(), market.seller(), core.viewBot(1), core.plans(1, 0), core.protocolFeeBps(),
  ]);
  if (!same(rail, RAIL) || !same(currency, USD)) throw new Error("This adapter uses a different rail or currency.");
  const nft = new ethers.Contract(collection, ["function ownerOf(uint256) view returns(address)"], read);
  const owner = await nft.ownerOf(id);
  const service = price * plan.feeBps / 10_000n;
  const protocol = price * bps / 10_000n;
  const total = price + service + protocol;
  data = { collection, id, price, closed, seller, bot, total, active: plan.active && bot.active };
  el("token-id").textContent = id;
  el("owner").textContent = short(owner);
  el("owner").title = owner;
  el("state").textContent = proof ? "Completed demo" : closed ? "Closed" : "Available";
  el("trade-form").hidden = closed;
  if (!proof) {
    el("price").textContent = fmt(price);
    el("service").textContent = fmt(service);
    el("protocol").textContent = fmt(protocol);
    el("total").textContent = fmt(total);
    document.querySelector(".total dt").textContent = "Maximum debit";
    el("budget-label").textContent = "Authorization budget";
    if (!el("spend").value) el("spend").value = ethers.formatUnits(total, 6);
    showBudget();
  }
  updateButtons();
}

function showBudget() {
  try { el("budget").textContent = fmt(ethers.parseUnits(el("spend").value.trim(), 6)); }
  catch { el("budget").textContent = "—"; }
}

function tradeArgs(buyer) {
  return [[buyer, 1, 0, marketAddress, USD, [data.collection, data.id, 1]], data.total, "0x"];
}

function errorText(error) {
  const value = error.data || error.info?.error?.data;
  const raw = typeof value === "string" ? value : value?.result || value?.data;
  if (error.revert?.name === "LimitExceeded" || raw?.slice(0, 10) === core.interface.getError("LimitExceeded").selector) {
    return "BotRail rejected the purchase because it exceeds the spend cap.";
  }
  if (error.revert?.name === "NoPermission") return "The buyer authorization is missing, expired or does not cover this trade.";
  return error.shortMessage || error.message;
}

async function aevumSigner() {
  if (!wallet) throw new Error("Open this page with Rabby or another browser wallet.");
  const chainId = ethers.toQuantity(CHAIN);
  if (await wallet.request({ method: "eth_chainId" }) !== chainId) {
    try {
      await wallet.request({ method: "wallet_switchEthereumChain", params: [{ chainId }] });
    } catch (error) {
      if (Number(error.code) !== 4902) throw error;
      await wallet.request({ method: "wallet_addEthereumChain", params: [{
        chainId, chainName: "QDay Aevum Testnet", rpcUrls: [RPC], blockExplorerUrls: [EXPLORER],
        nativeCurrency: { name: "Test QDAY", symbol: "tQDAY", decimals: 18 },
      }] });
    }
  }
  if (BigInt(await wallet.request({ method: "eth_chainId" })) !== CHAIN) {
    throw new Error("Switch the wallet to QDay Aevum (44005).");
  }
  const provider = new ethers.BrowserProvider(wallet);
  return provider.getSigner();
}

function setAccount(next) {
  const old = account;
  account = next;
  el("connect").textContent = account ? short(account) : "Connect wallet";
  if (data && account && !same(account, data.bot.botKey) && !same(account, data.seller) &&
      (!el("buyer").value || same(el("buyer").value.trim(), old))) el("buyer").value = account;
  updateButtons();
}

async function run(action) {
  if (busy) return;
  busy = true;
  updateButtons();
  try { await action(); }
  catch (error) { el("status").textContent = errorText(error); }
  finally { busy = false; updateButtons(); }
}

el("connect").onclick = () => run(async () => {
  if (!wallet) throw new Error("Open this page with Rabby or another browser wallet.");
  await wallet.request({ method: "eth_requestAccounts" });
  const signer = await aevumSigner();
  setAccount(await signer.getAddress());
  el("status").textContent = "Wallet connected on Aevum.";
});
wallet?.on?.("accountsChanged", (accounts) => setAccount(accounts[0]));
el("buyer").oninput = updateButtons;
el("spend").oninput = showBudget;
el("trade-form").onsubmit = (event) => event.preventDefault();

el("listing-form").onsubmit = (event) => {
  event.preventDefault();
  const market = el("market").value.trim();
  if (!ethers.isAddress(market)) { el("status").textContent = "Enter a valid adapter address."; return; }
  const next = new URLSearchParams({ market: market.toLowerCase() });
  if (customRail) next.set("rail", customRail);
  location.search = next.toString();
};

el("authorize").onclick = () => run(async () => {
  await load();
  const buyer = el("buyer").value.trim();
  const signer = await aevumSigner();
  if (data.closed || !data.active || same(buyer, data.seller) || !same(await signer.getAddress(), buyer)) {
    throw new Error("Connect the buyer wallet and use an active listing.");
  }
  let budget;
  try { budget = ethers.parseUnits(el("spend").value.trim(), 6); }
  catch { throw new Error("Enter a tUSD8 budget with up to six decimal places."); }
  if (budget <= 0n || budget > data.total) throw new Error(`Enter a budget greater than zero and at most ${fmt(data.total)}.`);
  if (await token.balanceOf(buyer) < data.total) throw new Error("Buyer has insufficient tUSD8.");
  if (await token.allowance(buyer, RAIL) !== data.total) {
    el("status").textContent = "Confirm the exact tUSD8 allowance in your wallet.";
    await (await token.connect(signer).approve(RAIL, data.total)).wait();
  }
  el("status").textContent = "Confirm the limited bot authorization in your wallet.";
  await (await core.connect(signer).authorizeBot(
    1, [USD, 0, 1, false, budget, data.price], [0], [data.collection],
  )).wait();
  el("status").textContent = `Authorized with a budget of ${fmt(budget)}. Simulate or switch to the bot wallet.`;
});

el("simulate").onclick = () => run(async () => {
  await load();
  if (data.closed || !data.active) throw new Error("Use an active listing.");
  const buyer = ethers.getAddress(el("buyer").value.trim());
  await core.buy.staticCall(...tradeArgs(buyer), { from: data.bot.botKey });
  el("status").textContent = "Simulation passed. No transaction was sent.";
});

el("buy").onclick = () => run(async () => {
  await load();
  const buyer = ethers.getAddress(el("buyer").value.trim());
  const signer = await aevumSigner();
  if (data.closed || !data.active || same(buyer, data.seller) || !same(await signer.getAddress(), data.bot.botKey)) {
    throw new Error("Use the registered bot wallet and an active listing.");
  }
  const [auth, allowance, version, plan, assetVersion] = await Promise.all([
    core.authorizations(buyer, 1), token.allowance(buyer, RAIL),
    core.authorizationVersion(buyer, 1), core.acceptedPlans(buyer, 1, 0),
    core.allowedAssetVersion(buyer, 1, data.collection),
  ]);
  if (auth.remainingBudget < data.total && auth.mode === 1n) {
    throw new Error("The purchase exceeds the buyer's remaining budget. Try Simulate purchase to check it against BotRail.");
  }
  if (auth.mode !== 1n || !same(auth.paymentToken, USD) ||
      auth.maxPricePerBuy < data.price || allowance < data.total || plan.version !== version ||
      (!auth.allowAnyAsset && assetVersion !== version)) {
    throw new Error("Authorize this buyer and collection before executing.");
  }
  el("status").textContent = "Confirm the bot purchase in your wallet.";
  const receipt = await (await core.connect(signer).buy(...tradeArgs(buyer))).wait();
  showReceipt(receipt.hash);
  sessionStorage.setItem(`purchase:${marketAddress.toLowerCase()}`, receipt.hash);
  await load();
  const after = await core.authorizations(buyer, 1);
  el("budget-label").textContent = "Budget remaining";
  el("budget").textContent = fmt(after.remainingBudget);
  document.querySelector(".total dt").textContent = "Total paid";
  el("status").textContent = "Purchase confirmed on Aevum.";
});

async function checkProof() {
  const [receipt, tx, nft] = await Promise.all([
    read.getTransactionReceipt(proof.hash),
    read.getTransaction(proof.hash),
    new ethers.Contract(marketAddress, marketAbi, read).collection(),
  ]);
  if (receipt?.status !== 1 || !same(tx?.to, RAIL) || !same(tx?.from, SELLER)) {
    throw new Error("The purchase receipt could not be verified.");
  }
  const args = core.interface.decodeFunctionData("buy", tx.data);
  const trade = args[0];
  if (!same(trade.user, BUYER) || !same(trade.adapter, marketAddress) || !same(trade.paymentToken, USD) ||
      !same(trade.asset.token, nft) || trade.asset.id !== 42n || trade.asset.amount !== 1n) {
    throw new Error("The transaction details do not match this listing.");
  }
  const transfer = ethers.id("Transfer(address,address,uint256)");
  const paid = (from, to, amounts) => {
    const found = receipt.logs.filter((log) => same(log.address, USD) && log.topics.length === 3 &&
      log.topics[0] === transfer && same(log.topics[1].slice(-40), from.slice(2)) &&
      same(log.topics[2].slice(-40), to.slice(2))).map((log) => BigInt(log.data));
    return amounts.every((value) => {
      const index = found.indexOf(value);
      if (index < 0) return false;
      found.splice(index, 1);
      return true;
    });
  };
  const delivered = receipt.logs.some((log) => same(log.address, nft) && log.topics.length === 4 &&
    log.topics[0] === transfer && same(log.topics[1].slice(-40), SELLER.slice(2)) &&
    same(log.topics[2].slice(-40), BUYER.slice(2)) && BigInt(log.topics[3]) === 42n);
  if (!delivered || !paid(BUYER, RAIL, [proof.price + proof.service + proof.fee]) ||
      !paid(marketAddress, SELLER, [proof.price]) || !paid(RAIL, SELLER, [proof.service, proof.fee])) {
    throw new Error("The receipt is missing an expected payment or NFT transfer.");
  }
  return { receipt, tx, args };
}

el("verify").onclick = () => run(async () => {
  el("status").textContent = "Reading the purchase receipt from Aevum…";
  const { receipt } = await checkProof();
  el("status").textContent = `Verified in block ${receipt.blockNumber}. NFT delivered, seller paid and both fees distributed.`;
});

el("replay").onclick = () => run(async () => {
  el("status").textContent = "Simulating against the state before the recorded purchase…";
  const { receipt, tx, args } = await checkProof();
  const cap = proof.price + proof.service + proof.fee - 1n;
  const call = (data) => read.send("eth_call", [
    { from: tx.from, to: tx.to, data }, ethers.toQuantity(receipt.blockNumber - 1),
  ]);
  try { await call(tx.data); }
  catch { throw new Error("The RPC could not replay the original purchase at the previous block. You can still verify its receipt."); }
  try { await call(core.interface.encodeFunctionData("buy", [args[0], cap, args[2]])); }
  catch (error) {
    const value = error.data || error.info?.error?.data;
    const raw = typeof value === "string" ? value : value?.result || value?.data;
    if (raw?.slice(0, 10) === core.interface.getError("LimitExceeded").selector) {
      el("status").textContent = `Verified by simulation. The original purchase passes, while a cap of ${fmt(cap)} is rejected by BotRail. No transaction was sent.`;
      return;
    }
    throw new Error("Aevum returned a simulation error without a verifiable spend-cap result.");
  }
  throw new Error("The lower-cap call was unexpectedly accepted.");
});

if (proof) {
  showReceipt(proof.hash);
  el("review").hidden = false;
  el("state").textContent = "Completed demo";
  el("price").textContent = fmt(proof.price);
  el("service").textContent = fmt(proof.service);
  el("protocol").textContent = fmt(proof.fee);
  el("total").textContent = fmt(proof.price + proof.service + proof.fee);
  el("budget").textContent = fmt(proof.budget);
}
else {
  el("state").textContent = "Checking listing";
  for (const id of ["owner", "price", "service", "protocol", "total", "budget"]) el(id).textContent = "—";
  const cached = sessionStorage.getItem(`purchase:${marketAddress.toLowerCase()}`);
  if (cached && /^0x[0-9a-f]{64}$/i.test(cached)) showReceipt(cached);
}
load().then(() => {
  el("status").textContent = proof ? "Recorded Aevum purchase. Verify the settlement or test a lower spend cap above." :
    data.closed ? "This listing is closed." : "Connect the buyer wallet to authorize the bot.";
}).catch((error) => {
  el("status").textContent = proof ? "Live chain check unavailable. Open the recorded transaction above." :
    error.shortMessage || error.message;
});
