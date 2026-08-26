-- Dashboard data, stats, and refresh

print("^2[midnight_redeem] Loading server/dashboard.lua^7")

local json_decode = (json and json.decode) or function() return nil end
local function safe_json_decode(str, fallback)
    local ok, t = pcall(json_decode, str or "[]")
    return (ok and t) or (fallback or {})
end

local _openAdminClients = {}
local _refreshPending = false
local _dashboardRefreshScheduled = false
local DASHBOARD_REFRESH_DEBOUNCE_MS = 3000
_dashboardData = {
    stats = { total = 0, full = 0, expired = 0, active = 0, unlimited = 0, recent = {} },
    weekly = {
        generated = { current = 0, previous = 0, change = 0 },
        thisWeek = { current = 0, previous = 0, change = 0 },
        lastWeek = { current = 0, previous = 0, change = 0 },
        active = { current = 0, previous = 0, change = 0 },
        redeemed = { current = 0, previous = 0, change = 0 },
        expired = { current = 0, previous = 0, change = 0 }
    },
    daily = {
        monday = { current = 0, previous = 0, change = 0 },
        tuesday = { current = 0, previous = 0, change = 0 },
        wednesday = { current = 0, previous = 0, change = 0 },
        thursday = { current = 0, previous = 0, change = 0 },
        friday = { current = 0, previous = 0, change = 0 },
        saturday = { current = 0, previous = 0, change = 0 },
        sunday = { current = 0, previous = 0, change = 0 }
    },
    codes = {},
    allCodes = {},
    rewards = {},
    lastRefresh = 0
}

function registerAdminClient(source)
    if source and source > 0 then
        _openAdminClients[source] = true
    end
end

function unregisterAdminClient(source)
    if source and source > 0 then
        _openAdminClients[source] = nil
    end
end

function pushDashboardToAdmins(allData, primarySource)
    if primarySource and primarySource > 0 then
        TriggerClientEvent("midnight-redeem:sendAllDashboardData", primarySource, allData)
    end
    for adminSrc, _ in pairs(_openAdminClients) do
        if adminSrc ~= primarySource and GetPlayerPing(adminSrc) > 0 then
            TriggerClientEvent("midnight-redeem:sendAllDashboardData", adminSrc, allData)
        end
    end
end

function buildAllDashboardData()
    return {
        stats = _dashboardData.stats or {},
        weekly = _dashboardData.weekly or {},
        daily = _dashboardData.daily or {},
        codes = _dashboardData.codes or {},
        allCodes = _dashboardData.allCodes or {},
        rewards = _dashboardData.rewards or {}
    }
end

function broadcastDashboardAfterRefresh(primarySource)
    CreateThread(function()
        while _isRefreshing do
            Wait(50)
        end
        pushDashboardToAdmins(buildAllDashboardData(), primarySource)
    end)
end

function slimCodeListRow(row, includeDetails)
    local redeemedBy = safe_json_decode(row.redeemed_by, {})
    local redemptionCount = 0
    if type(redeemedBy) == "table" then
        for _, count in pairs(redeemedBy) do
            if type(count) == "number" then
                redemptionCount = redemptionCount + count
            end
        end
    end
    local entry = {
        code = row.code,
        uses = tonumber(row.uses) or 0,
        expiry = row.expiry,
        per_user_limit = tonumber(row.per_user_limit) or 1,
        created_by = row.created_by or "Unknown",
        created_at = row.created_at,
        updated_at = row.updated_at,
        unlimited = row.unlimited == 1 or row.unlimited == true,
        restricted_to_enabled = row.restricted_to_enabled == 1 or row.restricted_to_enabled == true,
        restricted_to_type = row.restricted_to_type,
        restricted_to_value = row.restricted_to_value,
        redemption_count = redemptionCount
    }
    if includeDetails then
        entry.items = safe_json_decode(row.items, {})
        entry.redeemed_by = redeemedBy
    end
    return entry
end

_refreshInterval = (Config and Config.DashboardRefreshInterval) or 180
_refreshTimer = nil
_isRefreshing = false

_queryCache = {}
local _queryCacheTtl = 30

_performanceCounters = {
    cacheHits = 0,
    cacheMisses = 0,
    queriesExecuted = 0,
    cacheEvictions = 0
}

      function getCachedQuery(key)
    local cached = _queryCache[key]
    if cached and (os.time() - cached.timestamp) < _queryCacheTtl then
        _performanceCounters.cacheHits = _performanceCounters.cacheHits + 1
        return cached.data
    end
    _performanceCounters.cacheMisses = _performanceCounters.cacheMisses + 1
    return nil
end

      function setCachedQuery(key, data)
    _queryCache[key] = {
        data = data,
        timestamp = os.time()
    }
end

      function cleanCache()
    local now = os.time()
    for key, cached in pairs(_queryCache) do
        if (now - cached.timestamp) > _queryCacheTtl then
            _queryCache[key] = nil
            _performanceCounters.cacheEvictions = _performanceCounters.cacheEvictions + 1
        end
    end
end

      function sanitizeNumbersForJSON(value)
    if type(value) == 'table' then
        local newTable = {}
        for k, v in pairs(value) do
            newTable[k] = sanitizeNumbersForJSON(v)
        end
        return newTable
    elseif type(value) == 'number' then
        if value ~= value then
            return 0
        elseif value == math.huge then
            return 0
        elseif value == -math.huge then
            return 0
        end
    end
    return value
end

function getDashboardStats()
    local success, result = pcall(function()
        local statsQuery = MySQL.query.await([[
            SELECT 
                COUNT(*) as total,
                SUM(CASE WHEN uses <= 0 THEN 1 ELSE 0 END) as full,
                SUM(CASE WHEN expiry IS NOT NULL 
                         AND expiry != 'Never' 
                         AND (
                             (expiry > 1000000000000 AND FLOOR(expiry / 1000) <= UNIX_TIMESTAMP(NOW())) OR 
                             (expiry <= 1000000000000 AND expiry <= UNIX_TIMESTAMP(NOW())) OR
                             (expiry REGEXP '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}$' AND expiry <= NOW())
                         ) THEN 1 ELSE 0 END) as expired,
                SUM(CASE WHEN unlimited = 1 THEN 1 ELSE 0 END) as unlimited
            FROM midnight_codes
        ]])
        
        if not statsQuery or #statsQuery == 0 then
            return { total = 0, full = 0, expired = 0, active = 0, unlimited = 0, recent = {} }
        end
        
        local stats = statsQuery[1]
        local total = stats.total or 0
        local full = stats.full or 0
        local expired = stats.expired or 0
        local unlimited = stats.unlimited or 0
        local active = total - (full + expired)
        
        local recentCodes = MySQL.query.await([[
            SELECT code, uses, expiry, created_by, created_at, 
                   COALESCE(updated_at, created_at) as updated_at,
                   CASE 
                       WHEN updated_at IS NOT NULL AND updated_at > created_at THEN updated_at
                       ELSE created_at 
                   END as sort_time
            FROM midnight_codes 
            ORDER BY sort_time DESC 
            LIMIT 20
        ]]) or {}
        
        local recent = {}
        for _, code in ipairs(recentCodes) do
            local status = "Active"
            if code.uses <= 0 then
                status = "Fully Redeemed"
            elseif code.expiry and code.expiry ~= "Never" then
                local expiryTime = nil
                if type(code.expiry) == "number" then
                    expiryTime = code.expiry > 1000000000000 and math.floor(code.expiry / 1000) or code.expiry
                elseif type(code.expiry) == "string" and code.expiry:match("^%d%d%d%d%-%d%d%-%d%d %d%d:%d%d:%d%d$") then
                    expiryTime = os.time(os.date("*t", code.expiry))
                end
                
                if expiryTime and expiryTime <= os.time() then
                    status = "Expired"
                end
            end
            
            local createdTime = "N/A"
            if code.created_at then
                if type(code.created_at) == "string" then
                    createdTime = code.created_at
                elseif type(code.created_at) == "number" then
                    local timestamp = code.created_at > 1000000000000 and math.floor(code.created_at / 1000) or code.created_at
                    local success, formatted = pcall(os.date, "%m/%d/%Y, %H:%M", timestamp)
                    createdTime = success and formatted or "N/A"
                end
            end
            
            local updatedTime = "N/A"
            if code.updated_at and code.updated_at ~= code.created_at then
                if type(code.updated_at) == "string" then
                    updatedTime = code.updated_at
                elseif type(code.updated_at) == "number" then
                    local timestamp = code.updated_at > 1000000000000 and math.floor(code.updated_at / 1000) or code.updated_at
                    local success, formatted = pcall(os.date, "%m/%d/%Y, %H:%M", timestamp)
                    updatedTime = success and formatted or "N/A"
                end
            end
            
            table.insert(recent, {
                code = code.code or "?",
                uses = code.uses or 0,
                status = status,
                creator = code.created_by or "Unknown",
                created = createdTime,
                edited = updatedTime,
                expiry = code.expiry or "Never"
            })
        end
        
        return {
            total = total,
            full = full,
            expired = expired,
            active = active,
            unlimited = unlimited,
            recent = recent
        }
    end)
    
    if not success then
        return { total = 0, full = 0, expired = 0, active = 0, unlimited = 0, recent = {} }
    end
    
    return result
end

function getWeeklyStats()
    local success, result = pcall(function()
        local now = os.time()
        local sevenDaysAgo = now - (7 * 24 * 60 * 60)
        local fourteenDaysAgo = now - (14 * 24 * 60 * 60)
        local twentyOneDaysAgo = now - (21 * 24 * 60 * 60)
        local nowMs = now * 1000

        local function calculateChange(current, previous)
            if previous == 0 then
                return current > 0 and 100 or 0
            end
            return math.floor(((current - previous) / previous) * 100)
        end

        local function isExpiryActive(expiry)
            if expiry == nil or expiry == '' or expiry == 'Never' then
                return true
            end
            if type(expiry) == 'number' then
                local expirySec = expiry > 1000000000000 and math.floor(expiry / 1000) or expiry
                return expirySec > now
            end
            if type(expiry) == 'string' then
                local y, m, d, h, mi, s = expiry:match('(%d+)-(%d+)-(%d+)%s+(%d+):(%d+):(%d+)')
                if y then
                    return os.time({
                        year = tonumber(y), month = tonumber(m), day = tonumber(d),
                        hour = tonumber(h), min = tonumber(mi), sec = tonumber(s)
                    }) > now
                end
                local expiryNum = tonumber(expiry)
                if expiryNum then
                    local expirySec = expiryNum > 1000000000000 and math.floor(expiryNum / 1000) or expiryNum
                    return expirySec > now
                end
            end
            return true
        end

        local function createdAtToUnix(createdAt)
            if type(createdAt) == 'number' then
                return createdAt > 1000000000000 and math.floor(createdAt / 1000) or createdAt
            end
            if type(createdAt) == 'string' then
                local y, m, d, h, mi, s = createdAt:match('(%d+)-(%d+)-(%d+)%s+(%d+):(%d+):(%d+)')
                if y then
                    return os.time({
                        year = tonumber(y), month = tonumber(m), day = tonumber(d),
                        hour = tonumber(h), min = tonumber(mi), sec = tonumber(s)
                    })
                end
            end
            return nil
        end

        local thisWeekGenerated = MySQL.scalar.await([[
            SELECT COUNT(*) FROM midnight_codes
            WHERE created_at >= FROM_UNIXTIME(?)
        ]], { sevenDaysAgo }) or 0

        local lastWeekGenerated = MySQL.scalar.await([[
            SELECT COUNT(*) FROM midnight_codes
            WHERE created_at >= FROM_UNIXTIME(?) AND created_at < FROM_UNIXTIME(?)
        ]], { fourteenDaysAgo, sevenDaysAgo }) or 0

        local lastTwoWeeksGenerated = MySQL.scalar.await([[
            SELECT COUNT(*) FROM midnight_codes
            WHERE created_at >= FROM_UNIXTIME(?)
        ]], { fourteenDaysAgo }) or 0

        local previousTwoWeeksGenerated = MySQL.scalar.await([[
            SELECT COUNT(*) FROM midnight_codes
            WHERE created_at >= FROM_UNIXTIME(?) AND created_at < FROM_UNIXTIME(?)
        ]], { twentyOneDaysAgo, fourteenDaysAgo }) or 0

        local allCodes = MySQL.query.await([[
            SELECT code, expiry, unlimited, uses, created_at FROM midnight_codes
        ]]) or {}

        local currentWeekActive = 0
        local previousWeekActive = 0
        local currentWeekExpired = 0
        local previousWeekExpired = 0

        for _, code in ipairs(allCodes) do
            local createdUnix = createdAtToUnix(code.created_at)
            local expiryActive = isExpiryActive(code.expiry)
            local hasUses = code.unlimited == 1 or code.unlimited == true or tonumber(code.uses or 0) > 0

            if hasUses and expiryActive then
                currentWeekActive = currentWeekActive + 1
            end
            if createdUnix and createdUnix >= fourteenDaysAgo and createdUnix < sevenDaysAgo and hasUses and expiryActive then
                previousWeekActive = previousWeekActive + 1
            end

            local hasExpiry = code.expiry ~= nil and code.expiry ~= '' and code.expiry ~= 'Never'
            if hasExpiry and not expiryActive then
                if createdUnix and createdUnix >= sevenDaysAgo then
                    currentWeekExpired = currentWeekExpired + 1
                end
                if createdUnix and createdUnix >= fourteenDaysAgo and createdUnix < sevenDaysAgo then
                    previousWeekExpired = previousWeekExpired + 1
                end
            end
        end

        local currentWeekRedeemed = MySQL.scalar.await([[
            SELECT COUNT(*) FROM midnight_codes
            WHERE created_at >= FROM_UNIXTIME(?)
            AND unlimited = 0 AND uses <= 0
        ]], { sevenDaysAgo }) or 0

        local previousWeekRedeemed = MySQL.scalar.await([[
            SELECT COUNT(*) FROM midnight_codes
            WHERE created_at >= FROM_UNIXTIME(?) AND created_at < FROM_UNIXTIME(?)
            AND unlimited = 0 AND uses <= 0
        ]], { fourteenDaysAgo, sevenDaysAgo }) or 0

        return {
            generated = {
                current = lastTwoWeeksGenerated,
                previous = previousTwoWeeksGenerated,
                change = calculateChange(lastTwoWeeksGenerated, previousTwoWeeksGenerated)
            },
            thisWeek = {
                current = thisWeekGenerated,
                previous = lastWeekGenerated,
                change = calculateChange(thisWeekGenerated, lastWeekGenerated)
            },
            lastWeek = {
                current = lastWeekGenerated,
                previous = previousTwoWeeksGenerated,
                change = calculateChange(lastWeekGenerated, previousTwoWeeksGenerated)
            },
            active = {
                current = currentWeekActive,
                previous = previousWeekActive,
                change = calculateChange(currentWeekActive, previousWeekActive)
            },
            redeemed = {
                current = currentWeekRedeemed,
                previous = previousWeekRedeemed,
                change = calculateChange(currentWeekRedeemed, previousWeekRedeemed)
            },
            expired = {
                current = currentWeekExpired,
                previous = previousWeekExpired,
                change = calculateChange(currentWeekExpired, previousWeekExpired)
            }
        }
    end)

    local emptyWeekly = {
        generated = { current = 0, previous = 0, change = 0 },
        thisWeek = { current = 0, previous = 0, change = 0 },
        lastWeek = { current = 0, previous = 0, change = 0 },
        active = { current = 0, previous = 0, change = 0 },
        redeemed = { current = 0, previous = 0, change = 0 },
        expired = { current = 0, previous = 0, change = 0 }
    }

    if not success then
        if Config.Debug then
            print('[midnight_redeem] getWeeklyStats failed:', result)
        end
        return emptyWeekly
    end

    return result or emptyWeekly
end

function getDailyStats()
    local success, result = pcall(function()
        local now = os.time()
        local currentWeekStart = getWeekStart(now)
        local previousWeekStart = currentWeekStart - (7 * 24 * 60 * 60)
        local currentWeekEnd = currentWeekStart + (7 * 24 * 60 * 60)

        local mysqlDowToDay = {
            [1] = "sunday",
            [2] = "monday",
            [3] = "tuesday",
            [4] = "wednesday",
            [5] = "thursday",
            [6] = "friday",
            [7] = "saturday"
        }

        local dailyStats = {}
        for _, day in ipairs({"monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"}) do
            dailyStats[day] = { current = 0, previous = 0, change = 0 }
        end

        local currentRows = MySQL.query.await([[
            SELECT DAYOFWEEK(created_at) as dow, COUNT(*) as cnt
            FROM midnight_codes
            WHERE created_at >= FROM_UNIXTIME(?) AND created_at < FROM_UNIXTIME(?)
            GROUP BY DAYOFWEEK(created_at)
        ]], { currentWeekStart, currentWeekEnd }) or {}

        local previousRows = MySQL.query.await([[
            SELECT DAYOFWEEK(created_at) as dow, COUNT(*) as cnt
            FROM midnight_codes
            WHERE created_at >= FROM_UNIXTIME(?) AND created_at < FROM_UNIXTIME(?)
            GROUP BY DAYOFWEEK(created_at)
        ]], { previousWeekStart, currentWeekStart }) or {}

        for _, row in ipairs(currentRows) do
            local day = mysqlDowToDay[tonumber(row.dow)]
            if day then
                dailyStats[day].current = tonumber(row.cnt) or 0
            end
        end

        for _, row in ipairs(previousRows) do
            local day = mysqlDowToDay[tonumber(row.dow)]
            if day then
                dailyStats[day].previous = tonumber(row.cnt) or 0
            end
        end

        for _, day in ipairs({"monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"}) do
            local entry = dailyStats[day]
            if entry.previous > 0 then
                entry.change = math.floor(((entry.current - entry.previous) / entry.previous) * 100)
            elseif entry.current > 0 then
                entry.change = 100
            end
        end

        return dailyStats
    end)
    
    if not success then
        return {
            monday = { current = 0, previous = 0, change = 0 },
            tuesday = { current = 0, previous = 0, change = 0 },
            wednesday = { current = 0, previous = 0, change = 0 },
            thursday = { current = 0, previous = 0, change = 0 },
            friday = { current = 0, previous = 0, change = 0 },
            saturday = { current = 0, previous = 0, change = 0 },
            sunday = { current = 0, previous = 0, change = 0 }
        }
    end
    
    return result
end

function fetchAllCodeListRows()
    local success, result = pcall(function()
        local results = MySQL.query.await([[
            SELECT code, uses, expiry, items, per_user_limit, created_by, created_at, updated_at, redeemed_by, unlimited, restricted_to_enabled, restricted_to_type, restricted_to_value
            FROM midnight_codes
            ORDER BY created_at DESC
        ]]) or {}

        local codes = {}
        for _, row in ipairs(results) do
            table.insert(codes, slimCodeListRow(row, false))
        end

        return codes
    end)

    if not success then
        return {}
    end

    return result
end

function getAllCodesWithDetails()
    return fetchAllCodeListRows()
end

function getAllCodesForSearch()
    return fetchAllCodeListRows()
end

function getRewardsStats()
    local cached = getCachedQuery("rewards_stats")
    if cached then
        return cached
    end

    local success, result = pcall(function()
        local topRewards = MySQL.query.await([[
            SELECT 
                reward_type,
                reward_name,
                reward_amount,
                redemption_count,
                last_redeemed
            FROM midnight_redeem_stats
            ORDER BY redemption_count DESC
            LIMIT 10
        ]]) or {}
        
        local stats = {
            topItems = {},
            topMoney = {},
            topVehicles = {},
            topOverall = {}
        }
        
        for _, row in ipairs(topRewards) do
            local rewardData = {
                name = row.reward_name,
                amount = row.reward_amount,
                count = row.redemption_count,
                lastRedeemed = row.last_redeemed
            }
            
            if row.reward_type == "item" and #stats.topItems < 3 then
                table.insert(stats.topItems, rewardData)
            elseif row.reward_type == "money" and #stats.topMoney < 3 then
                table.insert(stats.topMoney, rewardData)
            elseif row.reward_type == "vehicle" and #stats.topVehicles < 3 then
                table.insert(stats.topVehicles, rewardData)
            end
            
            if #stats.topOverall < 3 then
                table.insert(stats.topOverall, rewardData)
            end
        end
        
        return stats
    end)
    
    if not success then
        return {
            topItems = {},
            topMoney = {},
            topVehicles = {},
            topOverall = {}
        }
    end

    setCachedQuery("rewards_stats", result)
    return result
end

function scheduleDashboardRefresh()
    if _refreshPending or _dashboardRefreshScheduled then
        return
    end
    _dashboardRefreshScheduled = true
    CreateThread(function()
        Wait(DASHBOARD_REFRESH_DEBOUNCE_MS)
        _dashboardRefreshScheduled = false
        refreshDashboardData(nil)
    end)
end

function refreshDashboardData(source)
    if _refreshPending then
        return
    end
    _refreshPending = true
    _isRefreshing = true
    _dashboardData.lastRefresh = os.time()
    
    CreateThread(function()
        local success, result = pcall(function()
            _dashboardData.stats = getDashboardStats()
            
            _dashboardData.weekly = sanitizeNumbersForJSON(getWeeklyStats())
            _dashboardData.daily = sanitizeNumbersForJSON(getDailyStats())
            local codeList = fetchAllCodeListRows()
            _dashboardData.codes = codeList
            _dashboardData.allCodes = codeList
            _dashboardData.rewards = getRewardsStats()
        end)
        
        if not success then
            _dashboardData.stats = { total = 0, full = 0, expired = 0, active = 0, unlimited = 0, recent = {} }
            _dashboardData.weekly = {
                generated = { current = 0, previous = 0, change = 0 },
                thisWeek = { current = 0, previous = 0, change = 0 },
                lastWeek = { current = 0, previous = 0, change = 0 },
                active = { current = 0, previous = 0, change = 0 },
                redeemed = { current = 0, previous = 0, change = 0 },
                expired = { current = 0, previous = 0, change = 0 }
            }
            _dashboardData.daily = { monday = { current = 0, previous = 0, change = 0 }, tuesday = { current = 0, previous = 0, change = 0 }, wednesday = { current = 0, previous = 0, change = 0 }, thursday = { current = 0, previous = 0, change = 0 }, friday = { current = 0, previous = 0, change = 0 }, saturday = { current = 0, previous = 0, change = 0 }, sunday = { current = 0, previous = 0, change = 0 } }
            _dashboardData.codes = {}
            _dashboardData.allCodes = {}
            _dashboardData.rewards = { topItems = {}, topMoney = {}, topVehicles = {}, topOverall = {} }
        end
        
        _isRefreshing = false
        _refreshPending = false
        
        cleanCache()
    end)
end

function getWeekStart(timestamp)
    local date = os.date("*t", timestamp)
    local dayOfWeek = date.wday
    local mondayOffset = (dayOfWeek == 1) and 6 or (dayOfWeek - 2)
    local weekStart = timestamp - (mondayOffset * 24 * 60 * 60)
    
    local weekStartDate = os.date("*t", weekStart)
    weekStartDate.hour = 0
    weekStartDate.min = 0
    weekStartDate.sec = 0
    
    return os.time(weekStartDate)
end

print("^2[midnight_redeem] Dashboard module file finished loading^7")
