// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.24;
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol"; // Стандартный интерфейс для расчётных и торгуемых токенов.
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol"; // Обрабатывает возврат false и токены без возвращаемого значения.
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol"; // Позволяет проверить владельца NFT и передать конкретный tokenId.
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol"; // Не даёт внешнему контракту повторно войти в торговую операцию.
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol"; // mulDiv точно считает долю без переполнения промежуточного произведения.

struct RailAsset { // Единое описание актива для ядра и адаптера.
    address token; // Адрес контракта ERC-20 или коллекции ERC-721.
    uint256 id; // Для NFT это tokenId, для ERC-20 требуется ноль.
    uint256 amount; // Количество минимальных единиц ERC-20 или ровно одна NFT.
} // Конец описания актива.

interface IBotRailAdapter { // Каждый подключаемый рынок реализует этот интерфейс.
    function quoteBuy(address payment, RailAsset calldata asset, bytes calldata order) external view returns (uint256 price); // Адаптер читает точную стоимость указанного актива по ордеру.
    function buy(address payment, RailAsset calldata asset, address buyer, uint256 price, bytes calldata order) external; // Ядро заранее переводит ровно price; адаптер обязан проверить рынок и ордер, потратить эту сумму и доставить актив покупателю.
    function sell(address payment, RailAsset calldata asset, bytes calldata order) external; // Адаптер продаёт заранее полученный актив и переводит полную выручку вызывающему ядру. Обе торговые функции адаптера должны принимать вызовы только от доверенного BotRail.
} // Конец интерфейса; реализация для каждого рынка пишется отдельно.

contract BotRail is Ownable, ReentrancyGuard { // Блокируем повторный вход в buy и sell во время исполнения сделки.
    uint256 public immutable protocolFeeBps; // Ставка от цены сделки фиксируется при деплое.
    uint256 public constant MAX_PROTOCOL_FEE_BPS = 100; // Предлагаемый потолок комиссии протокола: 100 bps, то есть 1% от цены сделки.
    uint256 public constant MAX_FEE_BPS = 3000;

    using SafeERC20 for IERC20; // Включаем безопасные переводы для переменных типа IERC20.
    uint256 private constant BPS = 10_000; // Делитель для ставок: 100 базисных пунктов соответствуют 1%.

    enum AssetKind { Unknown, ERC20, ERC721 } // Тип актива задаёт администратор, поэтому бот не может выдать NFT за взаимозаменяемый токен.
    mapping(address => AssetKind) public assetKind; // Перечень проверенных активов, с которыми умеет работать ядро.
    mapping(address => bool) public paymentAllowed; // Отдельный список ERC-20, в которых разрешено рассчитываться.
    mapping(address => bool) public adapterAllowed; // Разрешение на использование конкретной реализации адаптера.

    struct Trade { // Параметры операции, которые передаёт бот.
        address user; // Владелец подключения и конечный получатель актива или денег.
        uint256 botId; // Зарегистрированный бот, который исполняет поручение.
        uint256 planId; // Одобренный пользователем тариф.
        address adapter; // Контракт для работы с конкретным рынком.
        RailAsset asset; // Точная коллекция и tokenId либо адрес и количество ERC-20.
    } // Конец параметров сделки.

    struct SellMandate { // Разовое поручение на продажу в режиме Limited.
        address user; // Только этот кошелёк может отменить поручение.
        uint256 botId; // Только указанный бот может его исполнить.
        uint64 version; // Смена подключения делает старое поручение недействительным.
        uint64 expiresAt; // Момент окончания поручения; ноль означает отсутствие отдельного срока.
        RailAsset asset; // Бот обязан продать именно этот актив и это количество.
        uint256 minNet; // Минимальная сумма пользователю после обеих комиссий.
    } // Конец описания поручения.
    uint256 public nextMandateId = 1; // Нулевой ID зарезервирован для свободной продажи без поручения.
    mapping(uint256 => SellMandate) private mandates; // Поручения хранятся по глобальному номеру.

    struct Fees { // Обе комиссии вычисляются независимо от одной и той же цены.
        uint256 service; // Сумма сервису по принятому тарифу.
        uint256 protocol; // Сумма протоколу по ставке деплоя.
    } // Конец структуры комиссий.
    struct Stats { // Сводка по одному боту в одной валюте расчёта.
        uint256 buys; // Количество завершённых покупок.
        uint256 sells; // Количество завершённых продаж.
        uint256 buyVolume; // Сумма рыночных цен покупок до комиссий.
        uint256 sellVolume; // Валовая выручка от продаж до комиссий.
        uint256 serviceFees; // Сколько заработал сервис в этой валюте.
        uint256 protocolFees; // Сколько заработал протокол в этой валюте.
    } // Конец сводки.
    mapping(uint256 => mapping(address => Stats)) public stats; // Разные токены и их единицы измерения учитываются отдельно.

    error InvalidConfig(); // Администратор или пользователь указал несовместимые параметры.
    error UnsupportedAsset(); // Вид актива, количество либо валюта не поддерживаются.
    error AdapterNotAllowed(); // Администратор не разрешил применять этот адаптер.
    error NotBotKey(); // Сделку отправил адрес, отличный от действующего ключа бота.
    error NoPermission(); // Нет подходящего подключения, тарифа или разрешения на актив.
    error LimitExceeded(); // Запрошенная цена или полный расход превышает ограничение.
    error BadSettlement(); // Контракт не получил ожидаемый результат исполнения.
    error InvalidMandate(); // Поручение отсутствует, устарело или не совпало со сделкой.
    event AssetConfigured(address indexed token, AssetKind kind, bool payment); // Сообщает сайту тип актива и статус расчётной валюты.
    event AdapterConfigured(address indexed adapter, bool enabled); // Позволяет найти разрешённые площадки.
    event MandateCreated(uint256 indexed id, address indexed user, uint256 indexed botId); // Уведомляет бота о новом поручении.
    event MandateClosed(uint256 indexed id, bool executed); // Различает успешную продажу и отмену пользователем.
    event TradeExecuted(uint256 indexed botId, address indexed user, address indexed payment, bool isBuy, Trade trade, uint256 gross, Fees fees); // Сохраняет актив, площадку, тариф, цену и комиссии для истории и рейтинга.


    struct Bot {
        address owner;
        address botKey;
        address feeRecipient;
        uint32 planCount;   
        bool active;
    }

    struct Plan {
        uint16 feeBps;
        bool active; 
    }

    enum TradeMode {
        None,
        Limited,
        Unrestricted
    }

    struct Authorization {
        address paymentToken;
        uint64 expiresAt;
        TradeMode mode;
        uint256 remainingBudget;
        uint256 maxPricePerBuy;
    }

    struct AcceptedPlan {
        uint64 version;
        uint16 feeBps;
    }

    mapping(address => mapping(uint256 => mapping(address => uint64))) public allowedAssetVersion;

    mapping(address => mapping(uint256 => uint64)) public authorizationVersion;

    mapping(address => mapping(uint256 => mapping(uint256 => AcceptedPlan))) public acceptedPlans;

    mapping(address => mapping(uint256 => Authorization)) public authorizations;

    uint256 public nextBotId = 1;

    mapping(uint256 => Bot) public bots;
    mapping(uint256 => mapping(uint256 => Plan)) public plans;

    event BotRegistered(uint256 indexed botId, address indexed owner, address botKey, address feeRecipient);
    event BotUpdated(uint256 indexed botId, address botKey, address feeRecipient);
    event BotActiveSet(uint256 indexed botId, bool active);
    event PlanAdded(uint256 indexed botId, uint256 indexed planId, string name, uint16 feeBps);
    event PlanActiveSet(uint256 indexed botId, uint256 indexed planId, bool active);
    event BotRevoked(address indexed user, uint256 indexed botId);
    event BotAuthorized(address indexed user, uint256 indexed botId, uint64 version);

    error ZeroAddress();
    error NotBotOwner(uint256 botId);
    error PlanNotFound(uint256 botId, uint256 planId);
    error BotNotActive(uint256 botId);
    error TradeModIsNone();

    error InvalidExpiry(uint64 expiresAt);
    error NoPlansSelected();
    error UnexpectedAssetList();

    error PlanNotActive(uint256 botId, uint256 planId);
    error FeeTooHigh(uint256 fee, uint256 max);

    constructor(uint256 _protocolFeeBps) Ownable(msg.sender) {
        if (_protocolFeeBps > MAX_PROTOCOL_FEE_BPS) revert FeeTooHigh(_protocolFeeBps, MAX_PROTOCOL_FEE_BPS);
        protocolFeeBps = _protocolFeeBps;
    }

    modifier onlyBotOwner(uint256 botId) {
        if (bots[botId].owner != msg.sender) revert NotBotOwner(botId);
        _;
    }

    function registerBot(address botKey, address feeRecipient) external returns (uint256 botId) {
        if (botKey == address(0) || feeRecipient == address(0)) revert ZeroAddress();

        botId = nextBotId;
        ++nextBotId;

        bots[botId] = Bot({
            owner: msg.sender,
            botKey: botKey,
            feeRecipient: feeRecipient,
            planCount: 0,
            active: true
        });

        emit BotRegistered(botId, msg.sender, botKey, feeRecipient);
    }

    function updateBot(uint256 botId, address botKey, address feeRecipient) external onlyBotOwner(botId) {
        if (botKey == address(0) || feeRecipient == address(0)) revert ZeroAddress();

        Bot storage bot = bots[botId];
        bot.botKey = botKey;
        bot.feeRecipient = feeRecipient;

        emit BotUpdated(botId, botKey, feeRecipient);
    }

    function setBotActive(uint256 botId, bool active) external onlyBotOwner(botId) {
        bots[botId].active = active;
        emit BotActiveSet(botId, active);
    }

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

    function setPlanActive(uint256 botId, uint256 planId, bool active) external onlyBotOwner(botId) {
        if (planId >= bots[botId].planCount) revert PlanNotFound(botId, planId);
        plans[botId][planId].active = active;
        emit PlanActiveSet(botId, planId, active);
    }

    function viewBot(uint256 botId) external view returns (Bot memory) {
        return bots[botId];
    }

    function viewPlans(uint256 botId) external view returns (Plan[] memory) {
        uint256 count = bots[botId].planCount;
        Plan[] memory result = new Plan[](count);

        for (uint256 i = 0; i < count; ++i) {
            result[i] = plans[botId][i];
        }

        return result;
    }

    function authorizeBot(uint256 botId, Authorization calldata settings, uint256[] calldata planIds, address[] calldata allowedAssets) external {
        if (!bots[botId].active) revert BotNotActive(botId);
        if (settings.mode == TradeMode.None) revert TradeModIsNone();
        if (settings.paymentToken == address(0)) revert ZeroAddress();
        if (!paymentAllowed[settings.paymentToken]) revert UnsupportedAsset(); // Проверяем валюту выбранной сети уже при подключении.
        if (settings.expiresAt != 0 && settings.expiresAt <= block.timestamp) revert InvalidExpiry(settings.expiresAt);
        if (planIds.length == 0) revert NoPlansSelected();
        if (settings.mode == TradeMode.Unrestricted && allowedAssets.length != 0) revert UnexpectedAssetList();
        uint256 planCount = bots[botId].planCount;
        uint64 version = ++authorizationVersion[msg.sender][botId];
        for (uint256 i = 0; i < planIds.length; ++i) {
            uint256 planId = planIds[i];

            if (planId >= planCount) revert PlanNotFound(botId, planId);
            Plan storage plan = plans[botId][planId];
            if (!plan.active) revert PlanNotActive(botId, planId);

            acceptedPlans[msg.sender][botId][planId] = AcceptedPlan({
                version: version,
                feeBps: plan.feeBps
            });
        }

        for (uint256 i = 0; i < allowedAssets.length; ++i) {
            address asset = allowedAssets[i];
            if (asset == address(0)) revert ZeroAddress();
            if (assetKind[asset] == AssetKind.Unknown || asset == settings.paymentToken) revert UnsupportedAsset(); // Разрешать можно только поддерживаемый актив, отличный от валюты расчёта.

            allowedAssetVersion[msg.sender][botId][asset] = version;
        }

        authorizations[msg.sender][botId] = settings;
        emit BotAuthorized(msg.sender, botId, version);

    }

    function revokeBot(uint256 botId) external {
        delete authorizations[msg.sender][botId];
        emit BotRevoked(msg.sender, botId);
    }

    function renounceOwnership() public override onlyOwner { // Не допускаем исчезновения получателя действующей комиссии.
        if (protocolFeeBps != 0) revert InvalidConfig(); // При ненулевой ставке владелец может передать управление другому адресу через transferOwnership.
        super.renounceOwnership(); // При нулевой ставке применяем стандартное поведение Ownable.
    } // Конец проверки отказа от владения.

    function configureAsset(address token, AssetKind kind, bool payment) external onlyOwner { // Администратор настраивает проверенный контракт; для демо включает tUSD8 и тестовые активы.
        if (token.code.length == 0 || (payment && kind != AssetKind.ERC20)) revert InvalidConfig(); // Расчётной валютой может быть только контракт ERC-20.
        assetKind[token] = kind; // Unknown отключает новые сделки с активом.
        paymentAllowed[token] = payment; // Эту валюту можно независимо отключить для расчётов.
        emit AssetConfigured(token, kind, payment); // Публикуем изменение конфигурации.
    } // Конец настройки актива.

    function setAdapterAllowed(address adapter, bool enabled) external onlyOwner { // Только администратор добавляет или выключает реализацию адаптера.
        if (enabled && adapter.code.length == 0) revert InvalidConfig(); // Включать можно только адрес с развёрнутым кодом.
        adapterAllowed[adapter] = enabled; // Сделки проверяют актуальный флаг при каждом вызове.
        emit AdapterConfigured(adapter, enabled); // Сайт узнает об изменении списка.
    } // Конец настройки площадки.

    function _checkAsset(RailAsset calldata asset, address payment) internal view returns (AssetKind kind) { // Проверяем, какой актив и в каких единицах передаётся.
        kind = assetKind[asset.token]; // Вид берём из реестра, а не из заявления бота.
        if (!paymentAllowed[payment] || asset.token == payment || kind == AssetKind.Unknown) revert UnsupportedAsset(); // Требуем разрешённую валюту и отдельный поддерживаемый актив.
        if (asset.amount == 0 || (kind == AssetKind.ERC721 && asset.amount != 1)) revert UnsupportedAsset(); // Нельзя торговать нулём или несколькими экземплярами одного tokenId.
        if (kind == AssetKind.ERC20 && asset.id != 0) revert UnsupportedAsset(); // Для взаимозаменяемых монет используем единственное каноническое значение id.
    } // Конец проверки пары.

    function _checkPermission(Trade calldata t) internal view returns (uint16 rate) { // Общая проверка прав на покупку и продажу.
        Bot storage bot = bots[t.botId]; // Читаем регистрацию бота по номеру сделки.
        if (!bot.active) revert BotNotActive(t.botId); // Выключенный или отсутствующий бот торговать не может.
        if (msg.sender != bot.botKey) revert NotBotKey(); // Транзакцию подписывает действующий ключ бота.
        Authorization storage a = authorizations[t.user][t.botId]; // Для торгового вызова пользователь передан отдельно от подписанта.
        if (a.mode == TradeMode.None || (a.expiresAt != 0 && a.expiresAt <= block.timestamp)) revert NoPermission(); // Отозванное или просроченное подключение не действует.
        uint64 version = authorizationVersion[t.user][t.botId]; // Текущая версия связывает настройки, тарифы, активы и поручения.
        AcceptedPlan storage accepted = acceptedPlans[t.user][t.botId][t.planId]; // Получаем ставку, принятую именно этим пользователем.
        if (version == 0 || accepted.version != version) revert NoPermission(); // Отсекаем отсутствующие и устаревшие согласия.
        if (!plans[t.botId][t.planId].active) revert PlanNotActive(t.botId, t.planId); // Даже принятый тариф может быть выключен сервисом.
        if (!adapterAllowed[t.adapter]) revert AdapterNotAllowed(); // Средства можно направлять только в проверенный адаптер.
        if (a.mode == TradeMode.Limited && allowedAssetVersion[t.user][t.botId][t.asset.token] != version) revert NoPermission(); // В ограниченном режиме актив должен быть разрешён в текущей версии.
        return accepted.feeBps; // В расчёт пойдёт ставка, сохранённая при подключении.
    } // Конец проверки торговых полномочий.

    function _fees(uint256 gross, uint16 rate) internal view returns (Fees memory f) { // gross выражен в минимальных единицах платёжного токена.
        f.service = Math.mulDiv(gross, rate, BPS); // Сервис получает свой процент, округлённый вниз до минимальной единицы.
        f.protocol = Math.mulDiv(gross, protocolFeeBps, BPS); // BotRail получает свою долю от цены даже при бесплатном тарифе сервиса.
    } // Конец расчёта комиссий.

    function _payFees(IERC20 token, address recipient, Fees memory f) internal { // Обе комиссии перечисляются в валюте сделки.
        if (f.service != 0) token.safeTransfer(recipient, f.service); // Перевод сервису пропускается при нулевой комиссии.
        if (f.protocol != 0) token.safeTransfer(owner(), f.protocol); // Доля протокола идёт действующему владельцу BotRail.
    } // Конец распределения комиссий.

    function _buyAtMarket(Trade calldata t, IERC20 payment, AssetKind kind, uint256 price, bytes calldata order) internal { // Доставляем оплату адаптеру и проверяем результат на кошельке пользователя.
        uint256 beforeAsset; // Начальный баланс нужен для проверки покупки ERC-20.
        if (kind == AssetKind.ERC721) { // Для уже выпущенной NFT проверяем смену владельца.
            if (IERC721(t.asset.token).ownerOf(t.asset.id) == t.user) revert BadSettlement(); // Пользователь не может оплатить «покупку» собственной NFT.
        } else { // Для монет фиксируем число единиц до исполнения.
            beforeAsset = IERC20(t.asset.token).balanceOf(t.user); // Снимок делаем до вызова площадки.
        } // Начальное состояние зафиксировано.
        payment.safeTransfer(t.adapter, price); // Доверенный адаптер получает только стоимость этой покупки.
        IBotRailAdapter(t.adapter).buy(address(payment), t.asset, t.user, price, order); // Адаптер исполняет типизированную операцию с заданным получателем.
        if (kind == AssetKind.ERC721) { // Проверяем именно указанные коллекцию и номер NFT.
            if (IERC721(t.asset.token).ownerOf(t.asset.id) != t.user) revert BadSettlement(); // Владелец после покупки должен совпадать с пользователем.
        } else { // Для ERC-20 результатом считается прирост баланса.
            if (IERC20(t.asset.token).balanceOf(t.user) < beforeAsset + t.asset.amount) revert BadSettlement(); // Недопоставка даже одной минимальной единицы откатывает всю сделку.
        } // Проверка доставки завершена.
    } // Конец исполнения покупки на рынке.

    function buy(Trade calldata t, uint256 maxTotal, bytes calldata order) external nonReentrant { // maxTotal ограничивает полную цену заявки вместе с комиссиями.
        uint16 rate = _checkPermission(t); // Проверяем подписанта, выбранный тариф и площадку.
        Authorization storage a = authorizations[t.user][t.botId]; // Для Limited будем уменьшать сохранённый бюджет.
        IERC20 payment = IERC20(a.paymentToken); // Валюту определяет пользователь при подключении.
        AssetKind kind = _checkAsset(t.asset, address(payment)); // Бартер NFT на NFT не входит в эту схему расчётов.
        uint256 price = IBotRailAdapter(t.adapter).quoteBuy(address(payment), t.asset, order); // Читаем цену конкретного ордера до перевода средств.
        if (price == 0) revert BadSettlement(); // Бесплатная передача не является оплаченной торговой операцией.
        Fees memory f = _fees(price, rate); // Фиксируем комиссии этой сделки.
        uint256 total = price + f.service + f.protocol; // Сумма, которую предстоит списать с пользователя.
        if (total > maxTotal) revert LimitExceeded(); // Проверяем верхнюю границу, которую бот указал для данного исполнения.
        if (a.mode == TradeMode.Limited) { // В Limited дополнительно соблюдаем настройки владельца кошелька.
            if (price > a.maxPricePerBuy || total > a.remainingBudget) revert LimitExceeded(); // Цена сравнивается до комиссий, бюджет учитывает все списания.
            a.remainingBudget -= total; // Сначала учитываем расход; при откате средства бюджета восстановятся.
        } // Unrestricted допускает расход в пределах фактического баланса и allowance.
        address recipient = bots[t.botId].feeRecipient; // Фиксируем адрес сервиса до внешних переводов.
        uint256 beforePayment = payment.balanceOf(address(this)); // Старые остатки ядра не должны субсидировать новую покупку.
        payment.safeTransferFrom(t.user, address(this), total); // Получаем сумму в пределах ранее выданного ядру allowance.
        if (payment.balanceOf(address(this)) != beforePayment + total) revert BadSettlement(); // Отклоняем неполное поступление расчётной валюты.
        _buyAtMarket(t, payment, kind, price, order); // Исполняем ордер и проверяем доставку актива.
        _payFees(payment, recipient, f); // Платим только при подтверждённой доставке пользователю.
        _record(t, address(payment), true, price, f); // Обновляем статистику после успешных переводов.
    } // Конец покупки.

    function createSellMandate(uint256 botId, RailAsset calldata asset, uint256 minNet, uint64 expiresAt) external returns (uint256 id) { // Пользователь формулирует одно точное поручение ограниченному боту.
        Authorization storage a = authorizations[msg.sender][botId]; // Мы создаём поручение исключительно от своего кошелька.
        if (a.mode != TradeMode.Limited || !bots[botId].active) revert NoPermission(); // Для Unrestricted отдельное поручение не требуется.
        if (a.expiresAt != 0 && a.expiresAt <= block.timestamp) revert InvalidExpiry(a.expiresAt); // Родительское подключение должно действовать.
        if (expiresAt != 0 && expiresAt <= block.timestamp) revert InvalidExpiry(expiresAt); // Собственный срок поручения может быть короче.
        _checkAsset(asset, a.paymentToken); // Проверяем тип и количество продаваемого актива.
        uint64 version = authorizationVersion[msg.sender][botId]; // Связываем поручение с конкретным подключением.
        if (allowedAssetVersion[msg.sender][botId][asset.token] != version) revert NoPermission(); // Актив должен входить в разрешённый список пользователя.
        if (minNet == 0) revert InvalidMandate(); // Для Limited пользователь явно указывает положительный минимум на руки.
        id = nextMandateId++; // Выделяем новый номер поручения.
        mandates[id] = SellMandate(msg.sender, botId, version, expiresAt, asset, minNet); // Сохраняем актив, сумму и условия продажи.
        emit MandateCreated(id, msg.sender, botId); // Индексатор получает номер для чтения условий.
    } // Конец выдачи поручения.

    function viewMandate(uint256 id) external view returns (SellMandate memory) { // Сайт или бот читает все условия одной продажи.
        return mandates[id]; // У закрытого или отсутствующего поручения user равен нулю.
    } // Конец чтения поручения.

    function cancelSellMandate(uint256 id) external { // Пользователь может отменить продажу независимо от состояния бота.
        if (mandates[id].user != msg.sender) revert InvalidMandate(); // Отменять чужие поручения нельзя.
        delete mandates[id]; // После удаления исполнение этого номера невозможно.
        emit MandateClosed(id, false); // false означает отмену пользователем.
    } // Конец отмены поручения.

    function _consumeMandate(Trade calldata t, uint256 id) internal returns (uint256 minNet) { // Возвращаем минимальную чистую выручку для этой продажи.
        if (authorizations[t.user][t.botId].mode == TradeMode.Unrestricted) { // При свободной торговле цену выбирает бот.
            if (id != 0) revert InvalidMandate(); // В свободном режиме нужно явно передать нулевой номер поручения.
            return 0; // Дополнительный предел всё ещё может указать сам бот в заявке sell.
        } // Далее обрабатывается только ограниченное подключение.
        SellMandate storage m = mandates[id]; // Находим точное поручение пользователя.
        if (m.user != t.user || m.botId != t.botId || m.version != authorizationVersion[t.user][t.botId]) revert InvalidMandate(); // Проверяем владельца, бота и поколение разрешения.
        if (m.expiresAt != 0 && m.expiresAt <= block.timestamp) revert InvalidExpiry(m.expiresAt); // Просроченное поручение не исполняется.
        if (m.asset.token != t.asset.token || m.asset.id != t.asset.id || m.asset.amount != t.asset.amount) revert InvalidMandate(); // Подмена коллекции, номера NFT или количества запрещена.
        minNet = m.minNet; // Копируем минимум до удаления записи.
        delete mandates[id]; // Поручение одноразовое; неудачная продажа откатит удаление.
        emit MandateClosed(id, true); // true означает исполнение при успешном завершении транзакции.
    } // Конец обработки поручения.

    function _sellAtMarket(Trade calldata t, IERC20 payment, AssetKind kind, bytes calldata order) internal returns (uint256 gross) { // Вычисляем выручку по движению средств, а не по числу из ответа адаптера.
        uint256 beforePayment = payment.balanceOf(address(this)); // Начальный баланс не входит в результат текущей сделки.
        if (kind == AssetKind.ERC721) { // Передаём адаптеру только NFT из заявки.
            IERC721(t.asset.token).safeTransferFrom(t.user, t.adapter, t.asset.id); // Адаптер должен уметь принимать ERC-721.
        } else { // Для токена передаём ровно указанное количество минимальных единиц.
            IERC20(t.asset.token).safeTransferFrom(t.user, t.adapter, t.asset.amount); // Allowance для продаваемого токена выдаётся ядру.
        } // Актив получен доверенным исполнителем.
        IBotRailAdapter(t.adapter).sell(address(payment), t.asset, order); // Адаптер обязан проверить привязку ордера и направить оплату ядру.
        uint256 afterPayment = payment.balanceOf(address(this)); // Читаем баланс после рыночной операции.
        if (afterPayment <= beforePayment) revert BadSettlement(); // Без положительной выручки передача актива тоже откатывается.
        gross = afterPayment - beforePayment; // Только поступившая разница участвует в комиссиях и статистике.
    } // Конец исполнения продажи на рынке.

    function sell(Trade calldata t, uint256 mandateId, uint256 minNetFromBot, bytes calldata order) external nonReentrant { // Бот продаёт актив и может задать дополнительный минимум на исполнение.
        uint16 rate = _checkPermission(t); // Проверяем подписанта и согласованную ставку.
        IERC20 payment = IERC20(authorizations[t.user][t.botId].paymentToken); // Из подключения берём валюту выручки.
        AssetKind kind = _checkAsset(t.asset, address(payment)); // Проверяем актив и допустимость расчётной пары.
        uint256 minNet = _consumeMandate(t, mandateId); // Limited требует подходящее поручение; для Unrestricted допустим номер 0.
        address recipient = bots[t.botId].feeRecipient; // Запоминаем получателя комиссии сервиса до вызова рынка.
        uint256 gross = _sellAtMarket(t, payment, kind, order); // Определяем реальное поступление от продажи.
        Fees memory f = _fees(gross, rate); // Проценты считаются от полной выручки.
        uint256 net = gross - f.service - f.protocol; // Сумма, которая должна поступить пользователю.
        if (net < minNet || net < minNetFromBot) revert LimitExceeded(); // Даже хорошая валовая цена не подходит, если после комиссий получено мало.
        payment.safeTransfer(t.user, net); // Отправляем чистую выручку на кошелёк владельца.
        _payFees(payment, recipient, f); // Распределяем обе комиссии в той же транзакции.
        _record(t, address(payment), false, gross, f); // Отражаем завершённую операцию в статистике.
    } // Конец продажи.

    function _record(Trade calldata t, address payment, bool isBuy, uint256 gross, Fees memory f) internal { // Все показатели обновляются атомарно со сделкой.
        Stats storage s = stats[t.botId][payment]; // Один набор счётчиков для одной пары бот–валюта.
        if (isBuy) { // Покупки учитываем отдельно от продаж.
            ++s.buys; // Увеличиваем число успешных покупок.
            s.buyVolume += gross; // Прибавляем рыночную цену купленного актива.
        } else { // Здесь учитывается завершённая продажа.
            ++s.sells; // Увеличиваем число успешных продаж.
            s.sellVolume += gross; // Прибавляем выручку до удержания комиссий.
        } // Направление операции учтено.
        s.serviceFees += f.service; // Накопленная оплата сервиса в единицах payment.
        s.protocolFees += f.protocol; // Накопленная оплата BotRail в тех же единицах.
        emit TradeExecuted(t.botId, t.user, payment, isBuy, t, gross, f); // Сайт может восстановить историю отдельных сделок из логов.
    } // Конец записи статистики.
}
