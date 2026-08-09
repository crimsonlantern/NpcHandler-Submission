-- Discord: northernheaven. | Roblox: MandateOfHeaven

local RunService = game:GetService("RunService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

-- Client-facing NPC animation replication is kept separate from server-side simulation.
local NpcAnimate = ReplicatedStorage:WaitForChild("Remotes").Npc.NpcAnimate
local NpcHandler = require(ServerScriptService:WaitForChild("Modules").Npc.NpcHandler)
local NpcMovement = require(ServerScriptService:WaitForChild("Modules").Npc.NpcMovement)
local NpcAttack = require(ServerScriptService:WaitForChild("Modules").Npc.NpcAttack)
local NpcAbility = require(ServerScriptService:WaitForChild("Modules").Npc.NpcAbility)
local SpawnedNpcsFolder = game.Workspace:WaitForChild("SpawnedNpcs")

-- These local aliases reduce repeated global/property lookups inside the high-frequency NPC update path.
local mathPow = math.pow
local mathHuge = math.huge
local vec3New = Vector3.new
local cfNew = CFrame.new
local clock = tick
local tableClear = table.clear

-- Settings centralize simulation thresholds so movement, activation, and rotation behavior can be tuned without changing the update logic.
local Settings = {
	TickClose = 0.01,
	TickMedium = 0.15,
	TickFar = 0.3,
	DistClose = 200,
	DistMedium = 600,
	MaxActiveRange = 1000,

	WalkStartDist = 5,
	WalkStopDist = 1.5,
	ShuffleStartDist = 2.5,
	ShuffleStopDist = 0.8,
	ShuffleSpeedMultiplier = 0.4,
	RunDist = 25,
	RunSpeedMultiplier = 1.5,
	StateChangeCooldown = 0.3,

	BaseFps = 60,
	WalkRotateSharpness = 0.12,
	IdleRotateSharpness = 0.10,
	ShuffleRotateSharpness = 0.15,
	RunRotateSharpness = 0.08,

	PropertyUpdateInterval = 10,

	SpawnCount = 10,
	SpawnPosition = CFrame.new(-300.76, -456.575, -212.727),
}

-- Squared distance thresholds avoid unnecessary square-root operations during repeated proximity checks.
local DistCloseSq = Settings.DistClose ^ 2
local DistMediumSq = Settings.DistMedium ^ 2
local MaxActiveRangeSq = Settings.MaxActiveRange ^ 2
local WalkStartDistSq = Settings.WalkStartDist ^ 2
local WalkStopDistSq = Settings.WalkStopDist ^ 2
local ShuffleStartDistSq = Settings.ShuffleStartDist ^ 2
local ShuffleStopDistSq = Settings.ShuffleStopDist ^ 2
local RunDistSq = Settings.RunDist ^ 2

local WalkRotBase = 1 - Settings.WalkRotateSharpness
local IdleRotBase = 1 - Settings.IdleRotateSharpness
local ShuffleRotBase = 1 - Settings.ShuffleRotateSharpness
local RunRotBase = 1 - Settings.RunRotateSharpness

-- The player cache stores only the character and root coordinates needed by target selection.
local PlayerCache = {}
local PlayerCount = 0

local function RefreshPlayerCache()
	local count = 0
	for _, player in Players:GetPlayers() do
		local char = player.Character
		if not char then continue end
		local hrp = char:FindFirstChild("HumanoidRootPart")
		if not hrp then continue end

		local p = hrp.Position
		count += 1

		local entry = PlayerCache[count]
		if entry then
			entry[1] = char
			entry[2] = p.X
			entry[3] = p.Y
			entry[4] = p.Z
		else
			PlayerCache[count] = { char, p.X, p.Y, p.Z }
		end
	end
	for i = count + 1, PlayerCount do
		PlayerCache[i] = nil
	end
	PlayerCount = count
end

-- Target selection compares squared Euclidean distance, which keeps the hot path entirely numeric until the nearest character is known.
local function GetClosestPlayer(npcX, npcY, npcZ)
	local nearestChar = nil
	local nearestSq = mathHuge

	for i = 1, PlayerCount do
		local entry = PlayerCache[i]
		local dx = entry[2] - npcX
		local dy = entry[3] - npcY
		local dz = entry[4] - npcZ
		local sq = dx * dx + dy * dy + dz * dz
		if sq < nearestSq then
			nearestChar = entry[1]
			nearestSq = sq
		end
	end

	return nearestChar, nearestSq
end

-- NPCs farther from players are updated less frequently because distant behavior is less visually sensitive.
local function GetTickRate(distSq)
	if distSq <= DistCloseSq then
		return Settings.TickClose
	elseif distSq <= DistMediumSq then
		return Settings.TickMedium
	else
		return Settings.TickFar
	end
end

-- Humanoid properties are refreshed periodically rather than every Heartbeat, reducing repeated property writes.
local function UpdateNpcProperties(npcInfo)
	local humanoid = npcInfo.Humanoid

	if humanoid and humanoid.Health <= 0 then npcInfo["Dead"] = true end

	if not humanoid then
		humanoid = npcInfo.Model:FindFirstChild("Humanoid")
		npcInfo.Humanoid = humanoid
	end
	if humanoid then
		humanoid.WalkSpeed = npcInfo.Speed
	end
end

-- The state resolver is deliberately deterministic: distance and NPC capabilities determine whether the NPC idles, walks, shuffles, or runs.
local function ResolveNewState(state, distToGoalSq, isFar, canShuffle, canRun)
	if state == "Stun" then return state end
	if state == "HeavyAttacking" or state == "LightAttacking" then
		return state
	end

	local wantsRun = isFar and canRun

	if state == "Idle" then
		if distToGoalSq > WalkStartDistSq then
			return wantsRun and "Running" or "Walking"
		elseif canShuffle and distToGoalSq > ShuffleStartDistSq then
			return "Shuffling"
		end

	elseif state == "Walking" then
		if distToGoalSq < WalkStopDistSq then
			return "Idle"
		elseif canShuffle and distToGoalSq < ShuffleStartDistSq then
			return "Shuffling"
		elseif wantsRun then
			return "Running"
		end

	elseif state == "Running" then
		if not canRun then
			return "Walking"
		end
		if distToGoalSq < WalkStopDistSq then
			return "Idle"
		elseif not isFar then
			return "Walking"
		end

	elseif state == "Shuffling" then
		if distToGoalSq > WalkStartDistSq then
			return wantsRun and "Running" or "Walking"
		elseif distToGoalSq < ShuffleStopDistSq then
			return "Idle"
		end
	end

	return state
end

-- State transitions are rate-limited to prevent rapid oscillation when an NPC hovers around a movement threshold.
local function TryTransitionState(npcInfo, state, distToGoalSq, distToPlayerSq, now)
	if state == "Stun" then return state end

	local lastStateChange = npcInfo.LastStateChange or 0
	if (now - lastStateChange) < Settings.StateChangeCooldown then
		return state
	end

	local isFar = distToPlayerSq > RunDistSq
	local newState = ResolveNewState(state, distToGoalSq, isFar, npcInfo.CanShuffle, npcInfo.CanRun)

	if newState ~= state then
		npcInfo.State = newState
		npcInfo.LastStateChange = now
	end

	return newState
end

-- Movement speed is derived from the current state so the main simulation loop does not duplicate speed-selection logic.
local function GetMoveSpeed(npcInfo, state)
	local speed = npcInfo.Speed or 1
	if state == "Shuffling" then
		return speed * Settings.ShuffleSpeedMultiplier
	elseif state == "Running" then
		return speed * Settings.RunSpeedMultiplier
	end
	return speed
end

-- Rotation interpolation uses state-specific sharpness values to keep movement responsive without snapping the NPC's orientation.
local function GetRotationAlpha(state, walkAlpha, shuffleAlpha, runAlpha)
	if state == "Shuffling" then
		return shuffleAlpha
	elseif state == "Running" then
		return runAlpha
	end
	return walkAlpha
end

local function GetLookTarget(state, npcInfo, goalX, goalZ)
	if state == "Shuffling" then
		local targetHRP = npcInfo.Target and npcInfo.Target:FindFirstChild("HumanoidRootPart")
		if targetHRP then
			return targetHRP.Position.X, targetHRP.Position.Z
		end
	end
	return goalX, goalZ
end

-- Movement is performed in X/Z space while preserving the root's current Y position, preventing this controller from overriding vertical physics.
local function MoveTowardsGoal(root, rootCF, npcInfo, state, dt, walkAlpha, shuffleAlpha, runAlpha)
	local goalPos = npcInfo.GoalPosition
	local pos = rootCF.Position
	local posX, posY, posZ = pos.X, pos.Y, pos.Z

	local gx, gz = goalPos.X, goalPos.Z
	local dx = gx - posX
	local dz = gz - posZ
	local distSq = dx * dx + dz * dz

	if distSq <= 0.01 then return end

	local dist = distSq ^ 0.5
	local speed = GetMoveSpeed(npcInfo, state)
	local moveStep = math.min(speed * dt, dist)

	local invDist = 1 / dist
	local newX = posX + dx * invDist * moveStep
	local newZ = posZ + dz * invDist * moveStep
	local newPos = vec3New(newX, posY, newZ)

	local lookX, lookZ = GetLookTarget(state, npcInfo, gx, gz)
	local lookDx = lookX - newX
	local lookDz = lookZ - newZ

	if (lookDx * lookDx + lookDz * lookDz) > 0.01 then
		local alpha = GetRotationAlpha(state, walkAlpha, shuffleAlpha, runAlpha)
		local goalCF = cfNew(newPos, vec3New(lookX, posY, lookZ))
		local smoothCF = rootCF:Lerp(goalCF, alpha)
		root.CFrame = (smoothCF - smoothCF.Position) + newPos
	else
		root.CFrame = rootCF - pos + newPos
	end
end

-- Idle NPCs still rotate toward their target, allowing combat-facing behavior without advancing their position.
local function RotateTowardsTarget(root, rootCF, npcInfo, idleAlpha)
	local target = npcInfo.Target
	if not target then return end

	local targetHRP = target:FindFirstChild("HumanoidRootPart")
	if not targetHRP then return end

	local pos = rootCF.Position
	local tp = targetHRP.Position
	local lookDx = tp.X - pos.X
	local lookDz = tp.Z - pos.Z

	if (lookDx * lookDx + lookDz * lookDz) > 0.01 then
		local goalCF = cfNew(pos, vec3New(tp.X, pos.Y, tp.Z))
		root.CFrame = rootCF:Lerp(goalCF, idleAlpha)
	end
end

-- SmoothMove centralizes the final transform decision so every movement state shares the same interpolation and facing rules.
local function SmoothMove(root, npcInfo, dt, walkAlpha, idleAlpha, shuffleAlpha, runAlpha)
	if not npcInfo.GoalPosition then return end

	local rootCF = root.CFrame
	local state = npcInfo.State

	if state == "Walking" or state == "Shuffling" or state == "Running" then
		MoveTowardsGoal(root, rootCF, npcInfo, state, dt, walkAlpha, shuffleAlpha, runAlpha)
	else
		RotateTowardsTarget(root, rootCF, npcInfo, idleAlpha)
	end
end

-- TickNpc performs the lower-frequency simulation work: target assignment, goal calculation, property refreshes, and state evaluation.
local function TickNpc(npcInfo, state, now, distToPlayerSq, target, SpawnedNpcRef)
	npcInfo.LastUpdate = now
	npcInfo.Target = target

	local tickCount = (npcInfo.TickCount or 0) + 1
	npcInfo.TickCount = tickCount

	if tickCount % Settings.PropertyUpdateInterval == 0 then
		UpdateNpcProperties(npcInfo)
	end

	local goalPos = NpcMovement.CalculateTargetPosition(npcInfo, SpawnedNpcRef)
	npcInfo.GoalPosition = goalPos

	local rx, rz = npcInfo.Root.Position.X, npcInfo.Root.Position.Z
	local gdx = goalPos.X - rx
	local gdz = goalPos.Z - rz
	local distToGoalSq = gdx * gdx + gdz * gdz

	return TryTransitionState(npcInfo, state, distToGoalSq, distToPlayerSq, now)
end

-- Rotation alphas are converted from frame-based sharpness into frame-rate-independent values using the actual Heartbeat delta.
local function ComputeRotationAlphas(dt)
	local dtScaled = dt * Settings.BaseFps
	return
		1 - mathPow(WalkRotBase, dtScaled),
		1 - mathPow(IdleRotBase, dtScaled),
		1 - mathPow(ShuffleRotBase, dtScaled),
		1 - mathPow(RunRotBase, dtScaled)
end

-- AnimationInfo batches state changes so clients receive one RemoteEvent update per Heartbeat instead of one event per NPC transition.
local AnimationInfo = {}
local SpawnedNpcRef = NpcHandler.GlobalNpcData.SpawnedNpc

-- A single Heartbeat drives all active NPCs, avoiding one independent update loop per NPC and making update cost easier to control.
RunService.Heartbeat:Connect(function(dt)
	RefreshPlayerCache()
	if PlayerCount == 0 then return end

	local now = clock()
	local hasAnimUpdate = false
	local walkAlpha, idleAlpha, shuffleAlpha, runAlpha = ComputeRotationAlphas(dt)

	for _, npcInfo in SpawnedNpcRef do
		if npcInfo.Dead then continue end

		local state = npcInfo.State
		if state == "Stun" then continue end
		if state == "Ragdolled" then continue end

		local root = npcInfo.Root
		local rootPos = root.Position
		local rx, ry, rz = rootPos.X, rootPos.Y, rootPos.Z
		local target, distToPlayerSq = GetClosestPlayer(rx, ry, rz)

		if not target or distToPlayerSq > MaxActiveRangeSq then
			if state ~= "Idle" then
				npcInfo.State = "Idle"
			end
			continue
		end

		-- Ability casting takes priority over ordinary movement and attacks because an active cast may impose its own timing and facing rules.
		-- Active ability cast: skip everything else
		if NpcAbility.IsCasting(npcInfo, now) then
			if npcInfo.PreviousState ~= "Casting" then
				AnimationInfo[npcInfo.NpcId] = { State = "Casting" }
				npcInfo.PreviousState = "Casting"
				hasAnimUpdate = true
			end

			NpcAbility.UpdateActiveCast(npcInfo, now)

			if not NpcAbility.IsFacingLocked(npcInfo, now) then
				RotateTowardsTarget(root, root.CFrame, npcInfo, idleAlpha)
			end
			continue
		end

		if state == "Casting" then
			npcInfo.State = "Idle"
			state = "Idle"
		end

		-- Heavy attacks stop translation while preserving target-facing rotation; the attack module owns the attack timing itself.
		-- Heavy attack: lock movement, just rotate
		if npcInfo.UseM1 and NpcAttack.IsAttacking(npcInfo, now) and not NpcAttack.IsLightAttacking(npcInfo, now) then
			if npcInfo.PreviousState ~= "HeavyAttacking" then
				AnimationInfo[npcInfo.NpcId] = { State = "HeavyAttacking" }
				npcInfo.PreviousState = "HeavyAttacking"
				hasAnimUpdate = true
			end

			RotateTowardsTarget(root, root.CFrame, npcInfo, idleAlpha)
			continue
		end

		-- Light attacks can continue moving, allowing the client animation layer to blend the attack over normal locomotion.
		if npcInfo.UseM1 and NpcAttack.IsLightAttacking(npcInfo, now) then
			if npcInfo.PreviousState ~= "LightAttacking" then
				AnimationInfo[npcInfo.NpcId] = { State = "LightAttacking" }
				npcInfo.PreviousState = "LightAttacking"
				hasAnimUpdate = true
			end

			local tickRate = GetTickRate(distToPlayerSq)
			local lastUpdate = npcInfo.LastUpdate or 0

			if now - lastUpdate >= tickRate then
				TickNpc(npcInfo, "Walking", now, distToPlayerSq, target, SpawnedNpcRef)
			end

			SmoothMove(root, npcInfo, dt, walkAlpha, idleAlpha, shuffleAlpha, runAlpha)
			continue
		end

		if npcInfo.UseM1 and (state == "HeavyAttacking" or state == "LightAttacking") then
			npcInfo.State = "Idle"
			state = "Idle"
		end

		-- Ordinary NPC simulation is throttled by distance, while attack and ability modules are invoked only when their update window is reached.
		local tickRate = GetTickRate(distToPlayerSq)
		local lastUpdate = npcInfo.LastUpdate or 0

		if now - lastUpdate >= tickRate then
			state = TickNpc(npcInfo, state, now, distToPlayerSq, target, SpawnedNpcRef)

			if npcInfo.UseM1 then
				local attacked, attackType = NpcAttack.TryAttack(npcInfo, distToPlayerSq, now)

				if attacked then
					local animState = if attackType == "Light" then "LightAttacking" else "HeavyAttacking"
					AnimationInfo[npcInfo.NpcId] = { State = animState }
					npcInfo.PreviousState = animState
					hasAnimUpdate = true

					if attackType == "Heavy" then
						continue
					end
				elseif state ~= npcInfo.PreviousState then
					AnimationInfo[npcInfo.NpcId] = { State = state }
					npcInfo.PreviousState = state
					hasAnimUpdate = true
				end
			else
				if npcInfo.Abilities then
					NpcAbility.TryAbility(npcInfo, distToPlayerSq, now)
				end
				if not NpcAbility.IsCasting(npcInfo, now) and state ~= npcInfo.PreviousState then
					AnimationInfo[npcInfo.NpcId] = { State = state }
					npcInfo.PreviousState = state
					hasAnimUpdate = true
				end
			end
		end

		if state ~= "Stun" and not NpcAbility.IsLocked(npcInfo, now) then
			SmoothMove(root, npcInfo, dt, walkAlpha, idleAlpha, shuffleAlpha, runAlpha)
		end
	end

	-- Only changed animation states are replicated, and the temporary batch is cleared immediately after transmission.
	if hasAnimUpdate then
		NpcAnimate:FireAllClients(AnimationInfo)
		tableClear(AnimationInfo)
	end
end)
