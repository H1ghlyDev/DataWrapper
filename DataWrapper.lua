--!strict
local DataStoreService = game:GetService("DataStoreService")
local Players = game:GetService("Players")

type Primitive = number | string | boolean
export type DataValue = Primitive | { [string]: any } | { [number]: any }
export type DataTable = { [string]: DataValue }

type Updater = (current: DataValue?) -> DataValue

type Config = {
	DataStoreName: string?,
	AutoSaveInterval: number?,
	MaxRetries: number?,
	RetryDelay: number?,
	CreateLeaderstats: boolean?,
}

export type DataWrapper = {
	Config: {
		DataStoreName: string,
		AutoSaveInterval: number,
		MaxRetries: number,
		RetryDelay: number,
		CreateLeaderstats: boolean,
	},

	_datastore: GlobalDataStore,
	Cache: { [number]: DataTable },
	Dirty: { [number]: boolean },
	Players: { [number]: Player },
	Leaderstats: { [number]: Folder },
	NextAutoSave: { [number]: number },
	Running: boolean,

	Init: (self: DataWrapper, config: Config?) -> (),
	Load: (self: DataWrapper, player: Player, defaultData: DataTable?) -> DataTable,
	Unload: (self: DataWrapper, player: Player) -> boolean,
	Shutdown: (self: DataWrapper) -> (),

	GetData: (self: DataWrapper, userId: number) -> DataTable?,
	Get: (self: DataWrapper, userId: number, path: string, fallback: any?) -> any,
	Set: (self: DataWrapper, userId: number, path: string, valueOrUpdater: DataValue | Updater) -> any,
	SetProfile: (self: DataWrapper, userId: number, profile: DataTable) -> (),
	Increment: (self: DataWrapper, userId: number, path: string, amount: number?) -> number,
	Append: (self: DataWrapper, userId: number, path: string, value: any) -> (),
	Save: (self: DataWrapper, userId: number) -> boolean,
	SaveAll: (self: DataWrapper) -> (),
}

local DataWrapper = {} :: DataWrapper

-- Optimization: Cache split paths globally to stop heavy memory thrashing inside Get/Set
local pathCache: { [string]: { string } } = {}

local function splitPath(path: string): { string }
	local cached = pathCache[path]
	if not cached then
		cached = string.split(path, ".")
		pathCache[path] = cached
	end
	return cached
end

-- Optimization: Leverage native C-level table.clone before deeply copying children
local function deepClone(value: any): any
	if type(value) ~= "table" then
		return value
	end

	local clone = table.clone(value)
	for k, v in pairs(clone) do
		clone[k] = deepClone(v)
	end
	return clone
end

local function mergeDefaults(defaults: DataTable, saved: DataTable): DataTable
	local result = table.clone(defaults)

	for key, savedValue in pairs(saved) do
		local defaultValue = defaults[key]

		if type(defaultValue) == "table" and type(savedValue) == "table" then
			result[key] = mergeDefaults(defaultValue :: DataTable, savedValue :: DataTable)
		else
			result[key] = deepClone(savedValue)
		end
	end

	return result
end

local function getAtPath(root: DataTable, path: string): any
	local parts = splitPath(path)
	local current: any = root

	for i = 1, #parts do
		if type(current) ~= "table" then
			return nil
		end
		current = current[parts[i]]
		if current == nil then
			return nil
		end
	end

	return current
end

local function setAtPath(root: DataTable, path: string, value: any): any
	local parts = splitPath(path)
	local current: any = root

	for i = 1, #parts - 1 do
		local key = parts[i]
		local nextValue = current[key]

		if type(nextValue) ~= "table" then
			nextValue = {}
			current[key] = nextValue
		end

		current = nextValue
	end

	local lastKey = parts[#parts]
	local oldValue = current[lastKey]
	current[lastKey] = value

	return oldValue
end

local function retry<T>(attempts: number, delaySeconds: number, callback: () -> T): (boolean, T?)
	local lastResult: any = nil

	for attempt = 1, attempts do
		local success, result = pcall(callback)
		if success then
			return true, result
		end

		lastResult = result

		if attempt < attempts then
			task.wait(delaySeconds)
		end
	end

	return false, lastResult
end

local function syncLeaderstat(folder: Folder, key: string, value: DataValue)
	local valueType = typeof(value)
	local className: string?

	if valueType == "number" then
		className = "NumberValue"
	elseif valueType == "string" then
		className = "StringValue"
	elseif valueType == "boolean" then
		className = "BoolValue"
	else
		return
	end

	local existing = folder:FindFirstChild(key)

	if existing ~= nil and existing.ClassName ~= className then
		existing:Destroy()
		existing = nil
	end

	if existing == nil then
		local newValue = Instance.new(className)
		newValue.Name = key
		newValue.Parent = folder
		existing = newValue
	end

	if className == "NumberValue" then
		(existing :: NumberValue).Value = value :: number
	elseif className == "StringValue" then
		(existing :: StringValue).Value = value :: string
	elseif className == "BoolValue" then
		(existing :: BoolValue).Value = value :: boolean
	end
end

function DataWrapper:Init(config: Config?)
	self.Config = {
		DataStoreName = (config and config.DataStoreName) or "_DataStore",
		AutoSaveInterval = (config and config.AutoSaveInterval) or 30,
		MaxRetries = (config and config.MaxRetries) or 5,
		RetryDelay = (config and config.RetryDelay) or 1.5,
		CreateLeaderstats = if config and config.CreateLeaderstats ~= nil then config.CreateLeaderstats else true,
	}

	self._datastore = DataStoreService:GetDataStore(self.Config.DataStoreName)
	self.Cache = {}
	self.Dirty = {}
	self.Players = {}
	self.Leaderstats = {}
	self.NextAutoSave = {}
	self.Running = true

	-- Optimization: High-frequency polling loop for individual rolling saves (destroys data clusters)
	task.spawn(function()
		while self.Running do
			task.wait(1)
			if not self.Running then break end

			local now = os.clock()
			for userId, nextSaveTime in self.NextAutoSave do
				if now >= nextSaveTime and self.Dirty[userId] then
					-- Immediately delay next window + inject random jitter (-5s to +5s) to smooth limits
					self.NextAutoSave[userId] = now + self.Config.AutoSaveInterval + math.random(-5, 5)

					-- Non-blocking thread execution protects the scheduler loop
					task.spawn(function()
						self:Save(userId)
					end)
				end
			end
		end
	end)

	game:BindToClose(function()
		self:Shutdown()
	end)
end

function DataWrapper:GetData(userId: number): DataTable?
	return self.Cache[userId]
end

function DataWrapper:Get(userId: number, path: string, fallback: any?): any
	local data = self.Cache[userId]
	if data == nil then
		return fallback
	end

	local result = getAtPath(data, path)
	if result == nil then
		return fallback
	end

	return result
end

function DataWrapper:Set(userId: number, path: string, valueOrUpdater: DataValue | Updater): any
	local data = self.Cache[userId]
	if data == nil then
		data = {}
		self.Cache[userId] = data
	end

	local currentValue = getAtPath(data, path)
	local newValue: any

	if type(valueOrUpdater) == "function" then
		newValue = (valueOrUpdater :: Updater)(currentValue)
	else
		newValue = valueOrUpdater
	end

	setAtPath(data, path, newValue)
	self.Dirty[userId] = true

	local player = self.Players[userId]
	if player ~= nil and self.Config.CreateLeaderstats then
		local leaderstats = self.Leaderstats[userId]
		if leaderstats ~= nil then
			local pathParts = splitPath(path)
			if #pathParts == 1 then
				syncLeaderstat(leaderstats, pathParts[1], newValue)
			end
		end
	end

	return newValue
end

function DataWrapper:SetProfile(userId: number, profile: DataTable)
	self.Cache[userId] = deepClone(profile)
	self.Dirty[userId] = true

	local player = self.Players[userId]
	if player ~= nil and self.Config.CreateLeaderstats then
		local leaderstats = self.Leaderstats[userId]
		if leaderstats ~= nil then
			for key, value in pairs(self.Cache[userId]) do
				if typeof(value) == "number" or typeof(value) == "string" or typeof(value) == "boolean" then
					syncLeaderstat(leaderstats, key, value)
				end
			end
		end
	end
end

function DataWrapper:Increment(userId: number, path: string, amount: number?): number
	local addAmount = amount or 1
	return self:Set(userId, path, function(current)
		local currentNumber = 0
		if typeof(current) == "number" then
			currentNumber = current
		end
		return currentNumber + addAmount
	end) :: number
end

function DataWrapper:Append(userId: number, path: string, value: any)
	local data = self.Cache[userId]
	if data == nil then
		data = {}
		self.Cache[userId] = data
	end

	local currentValue = getAtPath(data, path)
	local list: { any }

	if type(currentValue) == "table" then
		list = currentValue
	else
		list = {}
	end

	table.insert(list, value)
	setAtPath(data, path, list)
	self.Dirty[userId] = true
end

function DataWrapper:Load(player: Player, defaultData: DataTable?): DataTable
	local userId = player.UserId

	if self.Cache[userId] ~= nil then
		self.Players[userId] = player
		return self.Cache[userId]
	end

	local baseData: DataTable = defaultData and deepClone(defaultData) or {}

	local success, result = retry(self.Config.MaxRetries, self.Config.RetryDelay, function()
		return self._datastore:GetAsync(tostring(userId))
	end)

	if success and typeof(result) == "table" then
		baseData = mergeDefaults(baseData, result :: DataTable)
	else
		self.Dirty[userId] = true
	end

	self.Cache[userId] = baseData
	self.Players[userId] = player
	self.Dirty[userId] = self.Dirty[userId] or false

	-- Establish staggered timeline for this player specifically
	self.NextAutoSave[userId] = os.clock() + self.Config.AutoSaveInterval + math.random(-5, 5)

	if self.Config.CreateLeaderstats then
		local leaderstats = player:FindFirstChild("leaderstats") :: Folder?
		if leaderstats == nil then
			leaderstats = Instance.new("Folder")
			leaderstats.Name = "leaderstats"
			leaderstats.Parent = player
		end

		self.Leaderstats[userId] = leaderstats

		for key, value in pairs(baseData) do
			if typeof(value) == "number" or typeof(value) == "string" or typeof(value) == "boolean" then
				syncLeaderstat(leaderstats, key, value)
			end
		end
	end

	return baseData
end

function DataWrapper:Save(userId: number): boolean
	local data = self.Cache[userId]
	if data == nil or not self.Dirty[userId] then
		return true
	end

	local snapshot = deepClone(data)

	local success, _ = retry(self.Config.MaxRetries, self.Config.RetryDelay, function()
		self._datastore:UpdateAsync(tostring(userId), function()
			return snapshot
		end)
	end)

	if success then
		self.Dirty[userId] = nil
		return true
	end

	return false
end

-- Kept for structural compatibility, but optimizations now lean completely on the running manager thread
function DataWrapper:SaveAll()
	for userId, isDirty in pairs(self.Dirty) do
		if isDirty then
			task.spawn(function()
				self:Save(userId)
			end)
		end
	end
end

function DataWrapper:Unload(player: Player): boolean
	local userId = player.UserId

	local saved = self:Save(userId)
	if not saved then
		return false
	end

	self.Cache[userId] = nil
	self.Dirty[userId] = nil
	self.Players[userId] = nil
	self.NextAutoSave[userId] = nil

	local leaderstats = self.Leaderstats[userId]
	if leaderstats ~= nil then
		leaderstats:Destroy()
	end
	self.Leaderstats[userId] = nil

	return true
end

function DataWrapper:Shutdown()
	if not self.Running then
		return
	end

	self.Running = false

	local dirtyUsers = {}
	for userId, isDirty in pairs(self.Dirty) do
		if isDirty then
			table.insert(dirtyUsers, userId)
		end
	end

	local remaining = #dirtyUsers
	if remaining == 0 then return end

	local currentThread = coroutine.running()

	-- Optimization: Concurrent Mass Parallelism. Fire all saves simultaneously 
	-- during server shutdown instead of forcing a slow, blocking, sequential loop.
	for _, userId in ipairs(dirtyUsers) do
		task.spawn(function()
			self:Save(userId)
			remaining -= 1
			if remaining == 0 then
				task.spawn(currentThread)
			end
		end)
	end

	coroutine.yield()
end

return DataWrapper
