local Bridge = exports['community_bridge']:Bridge()

local json_decode = json.decode
local fmt = string.format
local insert = table.insert
local concat = table.concat

local function safe_json_decode(str, fallback)
    local ok, t = pcall(json_decode, str or "[]")
    return (ok and t) or (fallback or {})
end

local _redeemAttemptState = {}
local REDEEM_COOLDOWN_MS = 1500
local REDEEM_MAX_FAILURES = 10
local REDEEM_FAILURE_WINDOW_MS = 300000
local REDEEM_LOCKOUT_MS = 900000
local UI_STATE_CACHE_MS = 2500
local UI_STATE_THROTTLE_MS = 50
local _uiStateCache = {}
local _uiStateThrottle = {}

-- Globals: read by server/main.lua (validateRewardsPayload, etc.)
MAX_REWARDS_PER_CODE = 50
MAX_REWARD_AMOUNT = 100000000
MAX_ITEMS_JSON_BYTES = 65536
local ALLOWED_MONEY_ACCOUNTS = { cash = true, bank = true }

local REDEMPTION_CODE_SELECT = [[
    SELECT items, per_user_limit, redeemed_by, restricted_to_enabled, restricted_to_type, restricted_to_value,
           time_locked, time_restrictions, time_restrictions_active, cycle_based_limit, user_cycle_redemptions,
           uses, unlimited, expiry
    FROM midnight_codes
    WHERE code = ? AND (expiry IS NULL OR expiry > NOW())
    LIMIT 1
]]

local REDEEM_ERR_GENERIC, REDEEM_ERR_RATE, REDEEM_ERR_LOCKED

local function redeemErrorGeneric()
    return REDEEM_ERR_GENERIC or locales("NOTIFY_REDEEM_GENERIC_ERROR") or "Invalid code or not eligible to redeem."
end

local function redeemErrorRateLimit()
    return REDEEM_ERR_RATE or locales("NOTIFY_REDEEM_RATE_LIMIT") or "Please wait before trying again."
end

local function redeemErrorLocked()
    return REDEEM_ERR_LOCKED or locales("NOTIFY_REDEEM_LOCKED") or "Too many failed attempts. Please try again later."
end

CreateThread(function()
    REDEEM_ERR_GENERIC = locales("NOTIFY_REDEEM_GENERIC_ERROR") or "Invalid code or not eligible to redeem."
    REDEEM_ERR_RATE = locales("NOTIFY_REDEEM_RATE_LIMIT") or "Please wait before trying again."
    REDEEM_ERR_LOCKED = locales("NOTIFY_REDEEM_LOCKED") or "Too many failed attempts. Please try again later."
end)

local function getRateLimitKey(source)
    if type(getUserIdentifier) == "function" then
        local id = getUserIdentifier(source)
        if id then return id end
    end
    return ("src:%s"):format(tostring(source))
end

local function getRedeemAttemptState(key)
    if not key then return nil end
    if not _redeemAttemptState[key] then
        _redeemAttemptState[key] = {
            lastAttemptAt = 0,
            failureCount = 0,
            windowStart = 0,
            lockedUntil = 0,
        }
    end
    return _redeemAttemptState[key]
end

local function consumeRedeemRateLimit(source)
    local key = getRateLimitKey(source)
    local state = getRedeemAttemptState(key)
    if not state then return false, false, false end

    local now = GetGameTimer()
    if state.lockedUntil > now then
        return false, false, true
    end
    if (now - state.lastAttemptAt) < REDEEM_COOLDOWN_MS then
        return false, true, false
    end
    state.lastAttemptAt = now
    return true, false, false
end

local function recordRedeemFailure(source)
    local key = getRateLimitKey(source)
    local state = getRedeemAttemptState(key)
    if not state then return end

    local now = GetGameTimer()
    if state.windowStart == 0 or (now - state.windowStart) > REDEEM_FAILURE_WINDOW_MS then
        state.windowStart = now
        state.failureCount = 0
    end
    state.failureCount = state.failureCount + 1
    if state.failureCount >= REDEEM_MAX_FAILURES then
        state.lockedUntil = now + REDEEM_LOCKOUT_MS
        state.failureCount = 0
        state.windowStart = 0
    end
end

local function recordRedeemSuccess(source)
    local key = getRateLimitKey(source)
    local state = getRedeemAttemptState(key)
    if not state then return end
    state.failureCount = 0
    state.windowStart = 0
    state.lockedUntil = 0
end

local function logRedeemAttempt(source, code, reason)
    local id = getRateLimitKey(source)
    local masked = type(code) == "string" and #code > 4
        and (code:sub(1, 2) .. "..." .. code:sub(-2))
        or "?"
    print(("[midnight_redeem] Redeem denied (%s) player=%s code=%s"):format(
        tostring(reason), tostring(id), tostring(masked)
    ))
end

local function sanitizeRedeemCode(code)
    if type(code) ~= "string" then return nil end
    code = code:gsub("^%s+", ""):gsub("%s+$", "")
    if code == "" or #code > 60 then return nil end
    if #code < (Config.mincustomchar or 6) then return nil end
    return code
end

local function invalidateUiStateCache(src, code)
    local sanitized = sanitizeRedeemCode(code)
    if not sanitized then return end
    local cacheKey = getRateLimitKey(src) .. ":" .. sanitized
    _uiStateCache[cacheKey] = {
        at = GetGameTimer(),
        ready = false,
        showMoneyChoice = false,
    }
    _uiStateThrottle[getRateLimitKey(src)] = nil
end

local function itemsHasMoney(items)
    if type(items) ~= "table" then return false end
    for _, reward in ipairs(items) do
        if type(reward) == "table" and reward.money then
            return true
        end
    end
    return false
end

local function resolveMoneyAccount(clientAccount, items)
    if not itemsHasMoney(items) then
        return nil, true
    end
    local acct = tostring(clientAccount or "cash"):lower()
    if not ALLOWED_MONEY_ACCOUNTS[acct] then
        return nil, false
    end
    return acct, true
end

local _jsonPathCache = {}
local _jsonPathCacheCount = 0
local JSON_PATH_CACHE_MAX = 256

local function cacheJsonPath(key, path)
    if _jsonPathCache[key] then
        return path
    end
    if _jsonPathCacheCount >= JSON_PATH_CACHE_MAX then
        _jsonPathCache = {}
        _jsonPathCacheCount = 0
    end
    _jsonPathCache[key] = path
    _jsonPathCacheCount = _jsonPathCacheCount + 1
    return path
end

local function jsonPathForRedeemedKey(uniqueId)
    if not uniqueId or uniqueId == "" then
        return '$."unknown"'
    end
    local cacheKey = "r:" .. uniqueId
    local cached = _jsonPathCache[cacheKey]
    if cached then
        return cached
    end
    local escaped = uniqueId:gsub("\\", "\\\\"):gsub('"', '\\"')
    return cacheJsonPath(cacheKey, '$."' .. escaped .. '"')
end

local function jsonPathForCycleUser(cycleKey, uniqueId)
    local cacheKey = ("c:%s:%s"):format(tostring(cycleKey or ""), tostring(uniqueId or ""))
    local cached = _jsonPathCache[cacheKey]
    if cached then
        return cached
    end
    local escapedCycle = tostring(cycleKey or "unknown"):gsub("\\", "\\\\"):gsub('"', '\\"')
    local escapedUser = tostring(uniqueId or "unknown"):gsub("\\", "\\\\"):gsub('"', '\\"')
    return cacheJsonPath(cacheKey, '$."' .. escapedCycle .. '"."' .. escapedUser .. '"')
end

local function tryAtomicReserveRedemption(code, uniqueId, cycleCtx)
    local jsonPath = jsonPathForRedeemedKey(uniqueId)
    local cyclePath = ""
    local cycleSetSql = ""
    local cycleWhereSql = ""

    if cycleCtx and cycleCtx.active and cycleCtx.cycleKey and not cycleCtx.invalid then
        cyclePath = jsonPathForCycleUser(cycleCtx.cycleKey, uniqueId)
        cycleSetSql = ([[, user_cycle_redemptions = JSON_SET(
            COALESCE(user_cycle_redemptions, JSON_OBJECT()),
            '%s',
            CAST(IFNULL(JSON_EXTRACT(user_cycle_redemptions, '%s'), 0) AS UNSIGNED) + 1
        )]]):format(cyclePath, cyclePath)
        cycleWhereSql = ([[
          AND (
            cycle_based_limit = 0 OR cycle_based_limit IS NULL
            OR per_user_limit = 0
            OR CAST(IFNULL(JSON_EXTRACT(user_cycle_redemptions, '%s'), 0) AS UNSIGNED) < per_user_limit
          )
        ]]):format(cyclePath)
    end

    local sql = ([[
        UPDATE midnight_codes SET
            uses = IF(unlimited = 1, uses, uses - 1),
            redeemed_by = JSON_SET(
                COALESCE(redeemed_by, JSON_OBJECT()),
                '%s',
                CAST(IFNULL(JSON_EXTRACT(redeemed_by, '%s'), 0) AS UNSIGNED) + 1
            )%s
        WHERE code = ?
          AND (expiry IS NULL OR expiry > NOW())
          AND (unlimited = 1 OR uses > 0)
          AND (
            per_user_limit = 0
            OR CAST(IFNULL(JSON_EXTRACT(redeemed_by, '%s'), 0) AS UNSIGNED) < per_user_limit
          )%s
    ]]):format(jsonPath, jsonPath, cycleSetSql, jsonPath, cycleWhereSql)

    local affected = MySQL.update.await(sql, { code })
    return affected and affected > 0
end

local function rollbackAtomicReserve(code, uniqueId, cycleCtx)
    local jsonPath = jsonPathForRedeemedKey(uniqueId)
    local cycleSetSql = ""

    if cycleCtx and cycleCtx.active and cycleCtx.cycleKey and not cycleCtx.invalid then
        local cyclePath = jsonPathForCycleUser(cycleCtx.cycleKey, uniqueId)
        cycleSetSql = ([[, user_cycle_redemptions = JSON_SET(
            COALESCE(user_cycle_redemptions, JSON_OBJECT()),
            '%s',
            GREATEST(0, CAST(IFNULL(JSON_EXTRACT(user_cycle_redemptions, '%s'), 0) AS UNSIGNED) - 1)
        )]]):format(cyclePath, cyclePath)
    end

    local sql = ([[
        UPDATE midnight_codes SET
            uses = IF(unlimited = 1, uses, uses + 1),
            redeemed_by = JSON_SET(
                COALESCE(redeemed_by, JSON_OBJECT()),
                '%s',
                GREATEST(0, CAST(IFNULL(JSON_EXTRACT(redeemed_by, '%s'), 0) AS UNSIGNED) - 1)
            )%s
        WHERE code = ?
    ]]):format(jsonPath, jsonPath, cycleSetSql)
    MySQL.update.await(sql, { code })
end

local function buildCycleContext(row, uniqueId, timeRestrictions)
    if not row then
        return { active = false }
    end
    local cycleActive = (row.cycle_based_limit == 1 or row.cycle_based_limit == true)
        and (row.time_locked == 1 or row.time_locked == true)
        and (row.time_restrictions_active == 1 or row.time_restrictions_active == true)
    if not cycleActive then
        return { active = false }
    end
    local restrictions = timeRestrictions or safe_json_decode(row.time_restrictions, {})
    local currentCycle = TimeValidation.getCurrentCycle(restrictions)
    if not currentCycle then
        return { active = true, invalid = true }
    end
    return {
        active = true,
        cycleKey = currentCycle,
        userId = uniqueId,
        limit = tonumber(row.per_user_limit or 1) or 1,
    }
end

local function parseRedemptionRow(row, uniqueId)
    if not row then
        return nil
    end
    local timeRestrictions = safe_json_decode(row.time_restrictions, {})
    local redeemedBy = safe_json_decode(row.redeemed_by, {})
    return {
        timeRestrictions = timeRestrictions,
        redeemedBy = redeemedBy,
        items = safe_json_decode(row.items, {}),
        cycleCtx = buildCycleContext(row, uniqueId, timeRestrictions),
    }
end

local function evaluateRedemptionEligibility(src, row, uniqueId, parsed)
    if not row then
        return false, "not_found"
    end

    parsed = parsed or parseRedemptionRow(row, uniqueId)

    local restrictionPass, _restrictionError = enforcePlayerRestrictionForRow(src, row)
    if not restrictionPass then
        return false, "restriction"
    end

    if (row.time_locked == 1 or row.time_locked == true)
        and (row.time_restrictions_active == 1 or row.time_restrictions_active == true) then
        local isValid = TimeValidation.isCodeTimeValid(parsed.timeRestrictions)
        if not isValid then
            return false, "time_locked"
        end
    end

    local isUnlimited = row.unlimited == 1 or row.unlimited == true
    if not isUnlimited and tonumber(row.uses or 0) <= 0 then
        return false, "uses_exhausted"
    end

    local cycleCtx = parsed.cycleCtx
    if cycleCtx.invalid then
        return false, "cycle_invalid"
    end

    if cycleCtx.active and cycleCtx.cycleKey then
        local userCycleRedemptions = TimeValidation.getUserCycleRedemptions(row.user_cycle_redemptions, cycleCtx.cycleKey)
        local userRedemptionsInCycle = userCycleRedemptions[uniqueId] or 0
        local limit = tonumber(row.per_user_limit or 1) or 1
        if limit > 0 and userRedemptionsInCycle >= limit then
            return false, "cycle_limit"
        end
    end

    local perUserLimit = tonumber(row.per_user_limit or 1) or 1
    if perUserLimit > 0 then
        local used = parsed.redeemedBy[uniqueId]
        if type(used) == "number" and used >= perUserLimit then
            return false, "per_user_limit"
        end
    end

    return true, nil, parsed
end

local function recordRedeemStats(items, moneyAccount)
    CreateThread(function()
        pcall(function()
            local placeholders = {}
            local params = {}
            for _, reward in ipairs(items or {}) do
                local rewardType, rewardName, rewardAmount = nil, nil, nil
                if reward.item then
                    rewardType = "item"
                    rewardName = reward.item
                    rewardAmount = reward.amount or 1
                elseif reward.money then
                    rewardType = "money"
                    rewardName = moneyAccount or "cash"
                    rewardAmount = reward.amount or 0
                elseif reward.vehicle then
                    rewardType = "vehicle"
                    rewardName = type(reward.vehicle) == "string" and reward.vehicle or reward.model
                    rewardAmount = 1
                end
                if rewardType and rewardName then
                    placeholders[#placeholders + 1] = "(?, ?, ?, 1, NOW())"
                    params[#params + 1] = rewardType
                    params[#params + 1] = rewardName
                    params[#params + 1] = rewardAmount
                end
            end
            if #placeholders == 0 then
                return
            end
            MySQL.query.await(([[
                INSERT INTO midnight_redeem_stats (reward_type, reward_name, reward_amount, redemption_count, last_redeemed)
                VALUES %s
                ON DUPLICATE KEY UPDATE
                    redemption_count = redemption_count + 1,
                    last_redeemed = NOW(),
                    updated_at = NOW()
            ]]):format(table.concat(placeholders, ", ")), params)
        end)
    end)
end

local function grantRewardsFromRow(src, items, moneyAccount, playerName, uniqueId)
    local receivedSummary = {}
    local allRewardsSuccessful = true
    local rewardData = { money = nil, items = {}, vehicles = {} }

    for _, reward in ipairs(items or {}) do
        if reward.item then
            rewardData.items[#rewardData.items + 1] = {
                name = reward.item,
                amount = reward.amount or 1,
            }
            local success = false
            if Bridge.Inventory and Bridge.Inventory.AddItem then
                local bridgeResult = Bridge.Inventory.AddItem(src, reward.item, reward.amount)
                if bridgeResult then
                    success = true
                elseif Bridge.Framework and Bridge.Framework.AddItem then
                    success = Bridge.Framework.AddItem(src, reward.item, reward.amount)
                end
            elseif Bridge.Framework and Bridge.Framework.AddItem then
                success = Bridge.Framework.AddItem(src, reward.item, reward.amount)
            end
            if not success then
                allRewardsSuccessful = false
            else
                insert(receivedSummary, fmt("📦 %dx %s", reward.amount or 1, reward.item))
            end
        elseif reward.money then
            rewardData.money = (rewardData.money or 0) + (reward.amount or 0)
            local account = moneyAccount or "cash"
            local success = Bridge.Framework.AddAccountBalance(src, account, reward.amount)
            if not success then
                allRewardsSuccessful = false
            else
                insert(receivedSummary, fmt("💰 $%s (%s)", reward.amount or 0, account))
            end
        elseif reward.vehicle then
            local model = type(reward.vehicle) == "string" and reward.vehicle or reward.model
            if model then
                rewardData.vehicles[#rewardData.vehicles + 1] = model
            end
            local plate = addVehicleToGarage(model, playerName, uniqueId)
            if not plate then
                allRewardsSuccessful = false
                insert(receivedSummary, fmt("❌ Failed to add vehicle: %s", model or "Unknown"))
            else
                insert(receivedSummary, fmt("🚗 %s (Plate: %s)", model or "Unknown", plate))
            end
        end
    end

    if not rewardData.money or rewardData.money <= 0 then rewardData.money = nil end
    if #rewardData.items == 0 then rewardData.items = nil end
    if #rewardData.vehicles == 0 then rewardData.vehicles = nil end

    return allRewardsSuccessful, receivedSummary, rewardData
end

local function buildRedeemDiscordMessage(src, code, uniqueId, playerName, items, receivedSummary, moneyAccount, discordContext)
    local perUserLeftText, usesLeftText, expiryText = "N/A", "N/A", "Never"
    if discordContext then
        local limitVal = tonumber(discordContext.per_user_limit or 0) or 0
        local used = tonumber(discordContext.redeemedByUsed or 0) or 0
        if limitVal == 0 then
            perUserLeftText = "Unlimited"
        else
            local left = math.max(limitVal - used, 0)
            perUserLeftText = fmt("%d left (used %d/%d)", left, used, limitVal)
        end
        local usesLeft = discordContext.uses
        if usesLeft ~= nil then usesLeftText = tostring(usesLeft) end
        local ts
        local e = discordContext.expiry
        if e ~= nil then
            if type(e) == "string" then
                ts = iso_to_unix(e)
                if not ts then
                    local y, mo, d, h, mi = e:match("^(%d%d%d%d)%-(%d%d)%-(%d%d) (%d%d):(%d%d)$")
                    if y then
                        ts = os.time({
                            year = tonumber(y), month = tonumber(mo), day = tonumber(d),
                            hour = tonumber(h), min = tonumber(mi), sec = 0,
                        })
                    end
                end
            elseif type(e) == "number" then
                ts = (e > 1e12) and math.floor(e / 1000) or e
            end
        end
        if ts and ts > 0 then
            expiryText = "<t:" .. tostring(ts) .. ":f> (<t:" .. tostring(ts) .. ":R>)"
        end
    end

    local summary = (#receivedSummary > 0 and concat(receivedSummary, "\n")) or "N/A"
    return fmt(
        "**Redeemed By:** `%s`\n**Code:** `%s`\n**Uses Left:** `%s`\n**User limit Remaining:** %s\n**Expiry:** %s\n**Rewards:**\n%s\n**Identifiers:**\n- UniqueID: `%s`",
        playerName or "N/A", code or "N/A", usesLeftText, perUserLeftText, expiryText, summary, uniqueId or "N/A"
    )
end

local function buildPostRedeemDiscordContext(row, parsed, uniqueId)
    local isUnlimited = row.unlimited == 1 or row.unlimited == true
    local usesAfter = row.uses
    if not isUnlimited then
        usesAfter = math.max(tonumber(row.uses or 0) - 1, 0)
    end
    local usedBefore = 0
    if type(parsed.redeemedBy[uniqueId]) == "number" then
        usedBefore = parsed.redeemedBy[uniqueId]
    end
    return {
        per_user_limit = row.per_user_limit,
        uses = usesAfter,
        expiry = row.expiry,
        redeemedByUsed = usedBefore + 1,
    }
end

local function failRedeem(src, code, reason, opts)
    opts = opts or {}
    if opts.recordFailure ~= false then
        recordRedeemFailure(src)
    end
    if reason and opts.log ~= false then
        logRedeemAttempt(src, code, reason)
    end
    local err = opts.error or redeemErrorGeneric()
    if opts.returnResult then
        return {
            success = false,
            error = err,
            rateLimited = opts.rateLimited,
            ready = opts.ready,
        }
    end
    if opts.notify ~= false then
        Bridge.Notify.SendNotify(src, err, "error", 6000)
    end
    return nil
end

local function loadRedeemCandidate(src, code, mode)
    local allowed, rateLimited, locked = consumeRedeemRateLimit(src)
    if not allowed then
        local err = locked and redeemErrorLocked() or redeemErrorRateLimit()
        return { ok = false, error = err, rateLimited = rateLimited or locked }
    end

    local sanitized = sanitizeRedeemCode(code)
    if not sanitized then
        recordRedeemFailure(src)
        if mode == "validate" then
            return { ok = false, error = redeemErrorGeneric() }
        end
        return { ok = false, error = redeemErrorGeneric(), reason = "invalid_code_format", rawCode = code }
    end

    local uniqueId = Bridge.Framework.GetPlayerIdentifier(src)
    local row = (MySQL.query.await(REDEMPTION_CODE_SELECT, { sanitized }) or {})[1]
    local eligible, denyReason, parsed = evaluateRedemptionEligibility(src, row, uniqueId)
    if not eligible then
        recordRedeemFailure(src)
        if mode == "validate" then
            return { ok = false, error = redeemErrorGeneric() }
        end
        return { ok = false, error = redeemErrorGeneric(), reason = denyReason or "ineligible", code = sanitized, uniqueId = uniqueId }
    end

    return {
        ok = true,
        code = sanitized,
        row = row,
        parsed = parsed,
        uniqueId = uniqueId,
    }
end

local function queryRedeemUiStateInternal(src, code, forceRefresh)
    local sanitized = sanitizeRedeemCode(code)
    if not sanitized then
        return { ready = false }
    end

    local cacheKey = getRateLimitKey(src) .. ":" .. sanitized
    local now = GetGameTimer()
    if not forceRefresh then
        local cached = _uiStateCache[cacheKey]
        if cached and (now - cached.at) < UI_STATE_CACHE_MS then
            return { ready = cached.ready, showMoneyChoice = cached.showMoneyChoice }
        end

        local throttleKey = getRateLimitKey(src)
        if _uiStateThrottle[throttleKey] and (now - _uiStateThrottle[throttleKey]) < UI_STATE_THROTTLE_MS then
            if cached then
                return { ready = cached.ready, showMoneyChoice = cached.showMoneyChoice }
            end
        end
    end
    _uiStateThrottle[getRateLimitKey(src)] = now

    local uniqueId = Bridge.Framework.GetPlayerIdentifier(src)
    local row = (MySQL.query.await(REDEMPTION_CODE_SELECT, { sanitized }) or {})[1]
    local eligible, _denyReason, parsed = evaluateRedemptionEligibility(src, row, uniqueId)

    local result
    if not eligible then
        result = { ready = false }
    else
        result = { ready = true, showMoneyChoice = itemsHasMoney(parsed.items) }
    end

    _uiStateCache[cacheKey] = {
        at = now,
        ready = result.ready == true,
        showMoneyChoice = result.showMoneyChoice == true,
    }
    return result
end

local function processRedemption(src, code, clientAccount, opts)
    opts = opts or {}
    local returnResult = opts.returnResult == true
    local notifyOnSuccess = opts.notifyOnSuccess ~= false

    if blockIfDead(src) then
        local err = redeemErrorGeneric()
        if returnResult then return { success = false, error = err } end
        return Bridge.Notify.SendNotify(src, err, "error", 6000)
    end

    local candidate = loadRedeemCandidate(src, code, "redeem")
    if not candidate.ok then
        if candidate.rateLimited then
            local err = candidate.error
            if returnResult then
                return { success = false, error = err, rateLimited = true }
            end
            return Bridge.Notify.SendNotify(src, err, "error", 6000)
        end
        if candidate.reason == "invalid_code_format" then
            return failRedeem(src, candidate.rawCode or code, "invalid_code_format", { returnResult = returnResult })
        end
        return failRedeem(src, candidate.code or code, candidate.reason or "ineligible", { returnResult = returnResult })
    end

    code = candidate.code
    local uniqueId = candidate.uniqueId
    local row = candidate.row
    local parsed = candidate.parsed
    local playerName = GetPlayerName(src)
    local items = parsed.items

    local moneyAccount, accountOk = resolveMoneyAccount(clientAccount, items)
    if not accountOk then
        return failRedeem(src, code, "invalid_account", { returnResult = returnResult })
    end

    local cycleCtx = parsed.cycleCtx
    if not tryAtomicReserveRedemption(code, uniqueId, cycleCtx) then
        invalidateUiStateCache(src, code)
        return failRedeem(src, code, "atomic_reserve_failed", { returnResult = returnResult })
    end

    local allOk, receivedSummary, rewardData = grantRewardsFromRow(src, items, moneyAccount, playerName, uniqueId)
    if not allOk then
        rollbackAtomicReserve(code, uniqueId, cycleCtx)
        invalidateUiStateCache(src, code)
        return failRedeem(src, code, "grant_failed", { returnResult = returnResult })
    end

    recordRedeemSuccess(src)
    invalidateUiStateCache(src, code)
    scheduleDashboardRefresh()

    local notifyMsg = concat(receivedSummary, "\n")
    if notifyOnSuccess then
        TriggerClientEvent("midnight-redeem:notifyUser", src, "Code Redeemed Successfully!", notifyMsg, "success")
    end

    local discordContext = buildPostRedeemDiscordContext(row, parsed, uniqueId)
    CreateThread(function()
        SendToDiscord("Code Redeemed", buildRedeemDiscordMessage(src, code, uniqueId, playerName, items, receivedSummary, moneyAccount, discordContext), 15844367)
    end)
    recordRedeemStats(items, moneyAccount)

    if returnResult then
        return { success = true, rewards = rewardData }
    end
end

function handleCodeRedemption(src, code, option)
    processRedemption(src, code, option, { returnResult = false, notifyOnSuccess = true })
end

RegisterServerEvent("midnight-redeem:redeemCode", function(code, option)
    handleCodeRedemption(source, code, option)
end)

lib.callback.register("midnight-redeem:redeemCodeWithResult", function(src, code, option)
    return processRedemption(src, code, option, { returnResult = true, notifyOnSuccess = true })
end)

lib.callback.register("midnight-redeem:queryRedeemUiState", function(src, code, forceRefresh)
    return queryRedeemUiStateInternal(src, code, forceRefresh == true)
end)

lib.callback.register("midnight-redeem:validateCode", function(src, code, option)
    local candidate = loadRedeemCandidate(src, code, "validate")
    if not candidate.ok then
        if candidate.rateLimited then
            return { success = false, error = candidate.error }
        end
        return { success = false, error = candidate.error or redeemErrorGeneric() }
    end
    return {
        success = true,
        validated = true,
        hasMoneyRewards = itemsHasMoney(candidate.parsed.items),
    }
end)

lib.callback.register("midnight-redeem:applyReward", function(src, code, option)
    return { success = false, error = redeemErrorGeneric() }
end)
