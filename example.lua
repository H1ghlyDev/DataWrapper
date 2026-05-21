--!strict

local Players = game:GetService("Players")
local ServerScriptService = game:GetService("ServerScriptService")

local DataWrapper = require(ServerScriptService.DataWrapper)

DataWrapper:Init({
	DataStoreName = "PlayerData",
	AutoSaveInterval = 30,
	MaxRetries = 5,
	RetryDelay = 1.5,
	CreateLeaderstats = true,
})

local DEFAULT_DATA = {
	Coins = 0,
	Level = 1,
	Settings = {
		MusicEnabled = true,
		Sensitivity = 1,
	},
	Inventory = {},
}

Players.PlayerAdded:Connect(function(player)
	local data = DataWrapper:Load(player, DEFAULT_DATA)

	print(player.Name .. " loaded data:")
	print(data.Coins, data.Level)

	-- Read a value
	local coins = DataWrapper:Get(player.UserId, "Coins", 0)
	print("Coins:", coins)

	-- Set a value directly
	DataWrapper:Set(player.UserId, "Level", 5)

	-- Set a nested value
	DataWrapper:Set(player.UserId, "Settings.MusicEnabled", false)

	-- Increment a number
	DataWrapper:Increment(player.UserId, "Coins", 100)

	-- Append to a list
	DataWrapper:Append(player.UserId, "Inventory", "Sword")
	DataWrapper:Append(player.UserId, "Inventory", "Shield")

	-- Use an updater function
	DataWrapper:Set(player.UserId, "Coins", function(current)
		local value = if typeof(current) == "number" then current else 0
		return value + 25
	end)

	print("Updated Coins:", DataWrapper:Get(player.UserId, "Coins", 0))
end)

Players.PlayerRemoving:Connect(function(player)
	local success = DataWrapper:Unload(player)

	if success then
		print(player.Name .. " saved and unloaded successfully.")
	else
		warn("Failed to save " .. player.Name .. "'s data.")
	end
end)

game:BindToClose(function()
	DataWrapper:Shutdown()
end)
