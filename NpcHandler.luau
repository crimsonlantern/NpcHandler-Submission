-- Discord: northernheaven. | Roblox: MandateOfHeaven

local HttpService = game:GetService("HttpService")
local PhysicsService = game:GetService("PhysicsService")
local Players = game:GetService("Players")
local ServerScriptService = game:GetService("ServerScriptService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local SkillAnimEvent = ReplicatedStorage:WaitForChild("Remotes"):WaitForChild("SkillAnimEvent")
local NpcHitEffect = ReplicatedStorage:WaitForChild("Remotes"):WaitForChild("NpcHitEffect")
local StunAnimId = "rbxassetid://79775952767041"

local BarrageStunAnims = {
	"rbxassetid://81998417631307",
	"rbxassetid://87426938386407",
}

local Ragdoll = require(ReplicatedStorage:WaitForChild("Shared").RagdollModule)
local TalentHandler = require(ServerScriptService:WaitForChild("Modules").TalentModules.TalentHandler)

local GlobalNpcData = {
	["SpawnedNpc"] = {},
	["StoredNpc"] = {},
}

local NpcHandler = {}
NpcHandler.GlobalNpcData = GlobalNpcData

function NpcHandler.SpawnNpc(NpcInfo)
	local NpcId = HttpService:GenerateGUID(false)

	local NpcData = {}
	GlobalNpcData["SpawnedNpc"][NpcId] = NpcData

	NpcData["NpcId"] = NpcId

	local Ok, Model, Root = pcall(NpcHandler.CreateModel, NpcInfo)
	if not Ok or not Model or not Root then
		warn("[NpcHandler] Failed to create model for", NpcInfo.NpcType, "-", Model)
		GlobalNpcData["SpawnedNpc"][NpcId] = nil
		return nil
	end

	NpcData["Model"] = Model
	NpcData["Root"] = Root
	NpcData["Humanoid"] = Model:FindFirstChild("Humanoid")

	Model.Name = NpcId

	NpcData["NpcType"] = NpcInfo["NpcType"]

	local NpcTypeModule = require(script:FindFirstChild(NpcInfo["NpcType"]))
	NpcData["UseM1"] = NpcTypeModule.UseM1 ~= false
	NpcData["CanRun"] = NpcTypeModule.CanRun ~= false
	NpcData["CanShuffle"] = NpcTypeModule.CanShuffle ~= false
	NpcData["CanRagdoll"] = NpcTypeModule.CanRagdoll ~= false
	NpcData["Abilities"] = NpcTypeModule.Abilities

	NpcData["State"] = "Idle"
	NpcData["Target"] = nil
	NpcData["Hp"] = NpcInfo["Hp"] or 100
	NpcData["MaxHp"] = NpcInfo["MaxHp"] or NpcData["Hp"]
	NpcData["Speed"] = NpcInfo["Speed"] or 16
	NpcData["Damage"] = NpcInfo["Damage"] or 1

	NpcData["SpawnTime"] = tick()
	NpcData["LastUpdate"] = tick()
	NpcData["Dead"] = false

	Model.Parent = NpcInfo["Parent"]
	Model:PivotTo(NpcInfo["SpawnCFrame"])
	Model:SetAttribute("NpcType", NpcInfo["NpcType"])
	Ragdoll:Setup(Model)

	return NpcId
end

function NpcHandler.CreateModel(NpcInfo)
	local Name = NpcInfo["NpcType"]
	local NpcTypeModule = require(script:FindFirstChild(Name))

	local Model, Root = NpcTypeModule.CreateModel()
	local Humanoid = Model:FindFirstChild("Humanoid")

	Humanoid:SetStateEnabled(Enum.HumanoidStateType.Climbing, false)
	Humanoid:SetStateEnabled(Enum.HumanoidStateType.Swimming, false)
	Humanoid:SetStateEnabled(Enum.HumanoidStateType.FallingDown, false)

	for _, Part in Model:GetDescendants() do
		if Part:IsA("BasePart") then
			Part.CollisionGroup = "Npc"
		end
	end

	return Model, Root
end

function NpcHandler.DamageNpc(NpcId, Amount, KillerCharacter, KnockDirection, KnockForce)
	local NpcData = GlobalNpcData["SpawnedNpc"][NpcId]
	if not NpcData or NpcData["Dead"] then return end

	NpcData["Hp"] = math.max(NpcData["Hp"] - Amount, 0)

	if NpcData["Model"] then
		NpcHitEffect:FireAllClients(NpcData["Model"], Amount, 0.3)
	end

	TalentHandler.OnPlayerDealtDamage(Players:GetPlayerFromCharacter(KillerCharacter), NpcId, Amount, false)

	if NpcData["Hp"] <= 0 then
		NpcHandler.KillNpc(NpcId, KillerCharacter, KnockDirection, KnockForce)
	end
end

function NpcHandler.KillNpc(NpcId, KillerCharacter, KnockDirection, KnockForce)
	local NpcData = GlobalNpcData["SpawnedNpc"][NpcId]
	if not NpcData or NpcData["Dead"] then return end

	NpcData["Dead"] = true
	NpcData["State"] = "Dead"
	NpcData["Target"] = nil

	local Model = NpcData["Model"]
	local Root = NpcData["Root"]
	local Humanoid = NpcData["Humanoid"] or (Model and Model:FindFirstChild("Humanoid"))

	if Humanoid then
		Humanoid.BreakJointsOnDeath = false
		Humanoid.Health = 0
	end

	local KillerPlayer = nil
	if KillerCharacter then
		KillerPlayer = Players:GetPlayerFromCharacter(KillerCharacter)
	end

	TalentHandler.OnPlayerKilledNpc(KillerPlayer, NpcId)

	if not KnockDirection and KillerCharacter and Root then
		local KillerHrp = KillerCharacter:FindFirstChild("HumanoidRootPart")
		if KillerHrp then
			KnockDirection = (Root.Position - KillerHrp.Position).Unit + Vector3.new(0, 0.4, 0)
		end
	end

	if Model then
		Ragdoll:Ragdoll(Model, KnockDirection, KnockForce or 60)

		task.defer(function()
			if not Model or not Model.Parent then return end
			for _, Part in Model:GetDescendants() do
				if Part:IsA("BasePart") then
					Part.Anchored = false
					pcall(function()
						Part:SetNetworkOwner(KillerPlayer)
					end)
				end
			end
		end)
	end

	task.delay(5, function()
		NpcHandler.CleanupNpc(NpcId)
	end)
end

function NpcHandler.CleanupNpc(NpcId)
	local NpcData = GlobalNpcData["SpawnedNpc"][NpcId]
	if not NpcData then return end

	print("death effect playing")

	local Model = NpcData["Model"]
	if Model then
		Model:Destroy()
	end

	GlobalNpcData["SpawnedNpc"][NpcId] = nil
end

NpcHandler.BarrageStunAnims = BarrageStunAnims

function NpcHandler.CanRagdoll(NpcId)
	local NpcData = GlobalNpcData["SpawnedNpc"][NpcId]
	if not NpcData then return true end
	if NpcData["Dead"] then return true end
	return NpcData["CanRagdoll"] ~= false
end

function NpcHandler.StunNpc(NpcId, Duration, StunAnims)
	local NpcData = GlobalNpcData["SpawnedNpc"][NpcId]
	if not NpcData or NpcData["Dead"] then return end

	NpcData["State"] = "Stun"
	NpcData["StunEndTime"] = tick() + Duration

	NpcData["AttackEndTime"] = nil
	NpcData["CurrentAttackType"] = nil
	NpcData["GoalPosition"] = nil
	NpcData["PreviousState"] = "Stun"

	local StunId = (NpcData["StunId"] or 0) + 1
	NpcData["StunId"] = StunId

	local Humanoid = NpcData["Humanoid"]
	local OriginalSpeed = NpcData["Speed"]
	if Humanoid then
		Humanoid.WalkSpeed = OriginalSpeed * 0.3
	end

	local Anim
	if StunAnims then
		Anim = StunAnims[math.random(1, #StunAnims)]
	else
		Anim = StunAnimId
	end

	SkillAnimEvent:FireAllClients(NpcData["Model"], Anim, "Play")

	task.delay(Duration, function()
		if not NpcData or NpcData["Dead"] then return end
		if NpcData["StunId"] ~= StunId then return end
		if NpcData["State"] ~= "Stun" then return end
		NpcData["State"] = "Idle"
		NpcData["StunEndTime"] = nil
		if Humanoid and Humanoid.Parent then
			Humanoid.WalkSpeed = OriginalSpeed
		end
		SkillAnimEvent:FireAllClients(NpcData["Model"], Anim, "Stop")
	end)
end

function NpcHandler.RewriteNpc()

end

return NpcHandler
