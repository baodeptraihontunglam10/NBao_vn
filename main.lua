--!strict
-- NBao-vn | Complete 3D Cam-Aim Ball Control + Orbit Ball-Cam + Inf Dash + Speed + Inf Stamina + FPS Boost + Anti-Ban Guard
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local GuiService = game:GetService("GuiService")
local Lighting = game:GetService("Lighting")
local CoreGui = game:GetService("CoreGui")

local player = Players.LocalPlayer
local EXISTING_NAME = "NBao_vn_ControlBall_UI"
local CAM_BIND_NAME = "NBao_vn_BallCamBind"

local oldGui = CoreGui:FindFirstChild(EXISTING_NAME)
if oldGui then
	oldGui:Destroy()
end
pcall(function()
	RunService:UnbindFromRenderStep(CAM_BIND_NAME)
end)

local state = {
	unloaded = false,
	controlEnabled = false,
	controlSpeed = 85,
	minBallSpeed = 20,
	maxBallSpeed = 220,

	speedEnabled = false,
	playerSpeed = 28,
	minPlayerSpeed = 16,
	maxPlayerSpeed = 90,

	infStamina = false,
	infDash = false,
	fpsBoost = false,

	-- Anti-Ban Guard state (client-side pacing, jitter & sanity clamps)
	antiBanEnabled = true,
	antiBanBackoffUntil = 0,
	antiBanBackoffSec = 0.65,
	antiBanStrikes = 0,
	lastSpeedSync = 0,
	lastStaminaSync = 0,
	lastCooldownClear = 0,
	lastVelocityAudit = 0,
	lastBallPos = nil :: Vector3?,
	lastBallAuditAt = 0,
	lastForceName = "",
	lastActionStamp = 0,
	actionHistory = {} :: { number },
	antiBanRng = Random.new(20261225),

	dashForce = 85,
	dashDuration = 0.16,
	lastDashAt = 0,

	-- Ball-cam orbit state
	camLocked = false,
	prevCameraType = nil :: Enum.CameraType?,
	prevCameraSubject = nil :: Instance?,
	prevMouseBehavior = Enum.MouseBehavior.Default,
	camYaw = 0,
	camPitch = -0.25,
	camDistance = 16,
	camHeightOffset = 2.2,
	orbitingCam = false,
	lastMousePos = nil :: Vector2?,

	activeDrag = nil :: "frame" | "ballSlider" | "speedSlider" | nil,
	dragStartMouse = Vector2.zero,
	dragStartPos = UDim2.new(),
	hoveringUi = false,
	prevMouseIcon = UserInputService.MouseIconEnabled,
	cachedBall = nil :: BasePart?,
	lastBallScan = 0,
	controlStartedAt = 0,
}

local connections: { RBXScriptConnection } = {}
local activeForce: BodyVelocity? = nil
local lightingBackup: {
	GlobalShadows: boolean,
	EnvironmentDiffuseScale: number,
	EnvironmentSpecularScale: number,
	Brightness: number,
	FogEnd: number,
}? = nil
local terrainBackup: {
	WaterWaveSize: number,
	WaterReflectance: number,
	WaterTransparency: number,
	Decoration: boolean,
}? = nil
local disabledEffects: { { instance: Instance, prevEnabled: boolean } } = {}
local modifiedParts: { { part: BasePart, prevMaterial: Enum.Material, prevCastShadow: boolean } } = {}

local function track(conn: RBXScriptConnection): RBXScriptConnection
	table.insert(connections, conn)
	return conn
end

-- ============================================================================
-- Anti-Ban Guard Module (Pacing, Jitter, Burst Throttle & Sanity Clamps)
-- ============================================================================
local AntiBan = {}

function AntiBan.jitter(minSec: number, maxSec: number): number
	if not state.antiBanEnabled then
		return minSec
	end
	return state.antiBanRng:NextNumber(minSec, maxSec)
end

function AntiBan.tripBackoff(now: number, reason: string)
	if not state.antiBanEnabled then
		return
	end
	state.antiBanStrikes += 1
	local dur = math.clamp(state.antiBanBackoffSec * (1 + state.antiBanStrikes * 0.35), 0.5, 4.0)
	state.antiBanBackoffUntil = math.max(state.antiBanBackoffUntil, now + dur)
	state.lastForceName = reason
end

function AntiBan.allowAction(now: number, burstCap: number?, windowSec: number?): boolean
	if not state.antiBanEnabled then
		return true
	end
	if now < state.antiBanBackoffUntil then
		return false
	end

	local cap = burstCap or 36
	local win = windowSec or 2.0
	local cutoff = now - win
	local writeIdx = 1
	for readIdx = 1, #state.actionHistory do
		local ts = state.actionHistory[readIdx]
		if ts >= cutoff then
			state.actionHistory[writeIdx] = ts
			writeIdx += 1
		end
	end
	for i = #state.actionHistory, writeIdx, -1 do
		table.remove(state.actionHistory, i)
	end

	if #state.actionHistory >= cap then
		AntiBan.tripBackoff(now, "BURST_THROTTLE")
		return false
	end

	table.insert(state.actionHistory, now)
	state.lastActionStamp = now
	if state.antiBanStrikes > 0 and now > state.antiBanBackoffUntil + 2.0 then
		state.antiBanStrikes = math.max(0, state.antiBanStrikes - 1)
	end
	return true
end

function AntiBan.clampSpeed(desired: number): number
	if not state.antiBanEnabled then
		return desired
	end
	return math.clamp(desired, state.minPlayerSpeed, 68)
end

function AntiBan.clampBallSpeed(desired: number): number
	if not state.antiBanEnabled then
		return desired
	end
	return math.clamp(desired, state.minBallSpeed, 185)
end

function AntiBan.auditBallDisplacement(ball: BasePart, now: number): boolean
	if not state.antiBanEnabled then
		state.lastBallPos = ball.Position
		state.lastBallAuditAt = now
		return true
	end

	local prevPos = state.lastBallPos
	local prevAt = state.lastBallAuditAt
	state.lastBallPos = ball.Position
	state.lastBallAuditAt = now

	if not prevPos or prevAt <= 0 then
		return true
	end

	local dt = math.max(now - prevAt, 1e-3)
	local speed = (ball.Position - prevPos).Magnitude / dt
	-- Flag abrupt teleport/snap spikes that can trigger server sanity checks.
	if speed > 360 then
		AntiBan.tripBackoff(now, "SNAP_SPIKE")
		return false
	end
	return true
end

local function clearBallForces()
	if activeForce then
		activeForce:Destroy()
		activeForce = nil
	end
end

local function getOrbitBasis(): (Vector3, Vector3, Vector3)
	local rot = CFrame.Angles(0, state.camYaw, 0) * CFrame.Angles(state.camPitch, 0, 0)
	local look = rot.LookVector
	local flatForward = Vector3.new(look.X, 0, look.Z)
	if flatForward.Magnitude < 1e-4 then
		flatForward = Vector3.new(0, 0, -1)
	else
		flatForward = flatForward.Unit
	end
	local flatRight = Vector3.new(-flatForward.Z, 0, flatForward.X)
	return look.Unit, flatForward, flatRight
end

local function restoreCamera()
	pcall(function()
		RunService:UnbindFromRenderStep(CAM_BIND_NAME)
	end)
	local cam = workspace.CurrentCamera
	state.orbitingCam = false
	state.lastMousePos = nil
	if not cam then
		state.camLocked = false
		return
	end

	if state.camLocked then
		cam.CameraType = state.prevCameraType or Enum.CameraType.Custom
		local char = player.Character
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		cam.CameraSubject = state.prevCameraSubject or hum
		UserInputService.MouseBehavior = state.prevMouseBehavior
		state.camLocked = false
		state.prevCameraType = nil
		state.prevCameraSubject = nil
	end
end

local function updateBallCamFrame(dt: number)
	if state.unloaded or not state.controlEnabled then return end
	local cam = workspace.CurrentCamera
	if not cam then return end

	local keyYaw = 0
	local keyPitch = 0
	if UserInputService:IsKeyDown(Enum.KeyCode.Left) then keyYaw += 1 end
	if UserInputService:IsKeyDown(Enum.KeyCode.Right) then keyYaw -= 1 end
	if UserInputService:IsKeyDown(Enum.KeyCode.Up) then keyPitch += 1 end
	if UserInputService:IsKeyDown(Enum.KeyCode.Down) then keyPitch -= 1 end
	if keyYaw ~= 0 or keyPitch ~= 0 then
		state.camYaw += keyYaw * dt * 2.4
		state.camPitch = math.clamp(state.camPitch + keyPitch * dt * 2.0, -1.1, 0.75)
	end

	if state.orbitingCam and not state.hoveringUi and not state.activeDrag then
		local cur = UserInputService:GetMouseLocation()
		if state.lastMousePos then
			local delta = cur - state.lastMousePos
			state.camYaw -= delta.X * 0.0065
			state.camPitch = math.clamp(state.camPitch - delta.Y * 0.0065, -1.1, 0.75)
		end
		state.lastMousePos = cur
	end

	local ball = state.cachedBall
	if not ball or not ball.Parent or not ball:IsDescendantOf(workspace) then
		return
	end

	if cam.CameraType ~= Enum.CameraType.Scriptable then
		cam.CameraType = Enum.CameraType.Scriptable
	end
	cam.CameraSubject = ball

	local look = getOrbitBasis()
	local focus = ball.Position + Vector3.new(0, state.camHeightOffset, 0)
	local desiredPos = focus - look * state.camDistance

	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	local exclude: { Instance } = { ball }
	if player.Character then
		table.insert(exclude, player.Character)
	end
	params.FilterDescendantsInstances = exclude

	local ray = workspace:Raycast(focus, desiredPos - focus, params)
	if ray then
		desiredPos = ray.Position + ray.Normal * 0.8
	end

	local targetCF = CFrame.lookAt(desiredPos, focus)
	cam.CFrame = cam.CFrame:Lerp(targetCF, math.clamp(dt * 28, 0, 1))
end

local function engageBallCamera(ball: BasePart)
	local cam = workspace.CurrentCamera
	if not cam then return end

	if not state.camLocked then
		state.prevCameraType = cam.CameraType
		state.prevCameraSubject = cam.CameraSubject
		state.prevMouseBehavior = UserInputService.MouseBehavior
		state.camLocked = true

		local look = cam.CFrame.LookVector
		state.camYaw = math.atan2(-look.X, -look.Z)
		state.camPitch = math.clamp(-math.asin(math.clamp(look.Y, -0.9, 0.9)), -1.1, 0.75)
	end

	cam.CameraType = Enum.CameraType.Scriptable
	cam.CameraSubject = ball

	pcall(function()
		RunService:UnbindFromRenderStep(CAM_BIND_NAME)
	end)
	RunService:BindToRenderStep(CAM_BIND_NAME, Enum.RenderPriority.Camera.Value + 1, updateBallCamFrame)
end

local function setFpsBoost(enabled: boolean)
	state.fpsBoost = enabled

	if enabled then
		if not lightingBackup then
			lightingBackup = {
				GlobalShadows = Lighting.GlobalShadows,
				EnvironmentDiffuseScale = Lighting.EnvironmentDiffuseScale,
				EnvironmentSpecularScale = Lighting.EnvironmentSpecularScale,
				Brightness = Lighting.Brightness,
				FogEnd = Lighting.FogEnd,
			}
		end
		Lighting.GlobalShadows = false
		Lighting.EnvironmentDiffuseScale = 0
		Lighting.EnvironmentSpecularScale = 0
		Lighting.FogEnd = 1e6

		local terrain = workspace:FindFirstChildOfClass("Terrain")
		if terrain and not terrainBackup then
			terrainBackup = {
				WaterWaveSize = terrain.WaterWaveSize,
				WaterReflectance = terrain.WaterReflectance,
				WaterTransparency = terrain.WaterTransparency,
				Decoration = terrain.Decoration,
			}
			pcall(function()
				terrain.WaterWaveSize = 0
				terrain.WaterReflectance = 0
				terrain.WaterTransparency = 1
				terrain.Decoration = false
			end)
		end

		table.clear(disabledEffects)
		for _, obj in ipairs(Lighting:GetDescendants()) do
			if obj:IsA("PostEffect") or obj:IsA("Atmosphere") then
				local ok, cur = pcall(function() return (obj :: any).Enabled end)
				if ok and cur ~= false then
					table.insert(disabledEffects, { instance = obj, prevEnabled = true })
					pcall(function() (obj :: any).Enabled = false end)
				end
			end
		end

		table.clear(modifiedParts)
		local char = player.Character
		local processed = 0
		for _, obj in ipairs(workspace:GetDescendants()) do
			if obj:IsA("BasePart") then
				if not char or not obj:IsDescendantOf(char) then
					if obj.CastShadow or obj.Material == Enum.Material.Glass or obj.Material == Enum.Material.Neon then
						table.insert(modifiedParts, {
							part = obj,
							prevMaterial = obj.Material,
							prevCastShadow = obj.CastShadow,
						})
						obj.CastShadow = false
						if obj.Material == Enum.Material.Glass then
							obj.Material = Enum.Material.SmoothPlastic
						end
					end
				end
			elseif obj:IsA("ParticleEmitter") or obj:IsA("Trail") or obj:IsA("Beam") or obj:IsA("Fire") or obj:IsA("Smoke") or obj:IsA("Sparkles") then
				if obj.Enabled then
					table.insert(disabledEffects, { instance = obj, prevEnabled = true })
					obj.Enabled = false
				end
			elseif obj:IsA("Decal") or obj:IsA("Texture") then
				if obj.Transparency < 1 then
					table.insert(disabledEffects, { instance = obj, prevEnabled = true })
					obj.LocalTransparencyModifier = 1
				end
			end

			processed += 1
			if processed % 1500 == 0 then
				task.wait()
				if not state.fpsBoost or state.unloaded then return end
			end
		end

		pcall(function()
			local settingsObj = (settings() :: any)
			local renderSettings = settingsObj and settingsObj:FindFirstChild("Rendering")
			if renderSettings then
				renderSettings.QualityLevel = Enum.QualityLevel.Level01
			end
		end)
	else
		if lightingBackup then
			Lighting.GlobalShadows = lightingBackup.GlobalShadows
			Lighting.EnvironmentDiffuseScale = lightingBackup.EnvironmentDiffuseScale
			Lighting.EnvironmentSpecularScale = lightingBackup.EnvironmentSpecularScale
			Lighting.Brightness = lightingBackup.Brightness
			Lighting.FogEnd = lightingBackup.FogEnd
			lightingBackup = nil
		end

		local terrain = workspace:FindFirstChildOfClass("Terrain")
		if terrain and terrainBackup then
			pcall(function()
				terrain.WaterWaveSize = terrainBackup.WaterWaveSize
				terrain.WaterReflectance = terrainBackup.WaterReflectance
				terrain.WaterTransparency = terrainBackup.WaterTransparency
				terrain.Decoration = terrainBackup.Decoration
			end)
			terrainBackup = nil
		end

		for _, entry in ipairs(disabledEffects) do
			if entry.instance and entry.instance.Parent then
				if entry.instance:IsA("Decal") or entry.instance:IsA("Texture") then
					entry.instance.LocalTransparencyModifier = 0
				else
					pcall(function() (entry.instance :: any).Enabled = entry.prevEnabled end)
				end
			end
		end
		table.clear(disabledEffects)

		for _, entry in ipairs(modifiedParts) do
			if entry.part and entry.part.Parent then
				entry.part.Material = entry.prevMaterial
				entry.part.CastShadow = entry.prevCastShadow
			end
		end
		table.clear(modifiedParts)
	end
end

local function isCharacterPart(inst: Instance): boolean
	for _, p in ipairs(Players:GetPlayers()) do
		local char = p.Character
		if char and inst:IsDescendantOf(char) then
			return true
		end
	end
	return false
end

local function findBall(forceRescan: boolean?): BasePart?
	if not forceRescan and state.cachedBall and state.cachedBall.Parent and state.cachedBall:IsDescendantOf(workspace) then
		return state.cachedBall
	end

	local now = os.clock()
	if not forceRescan and (now - state.lastBallScan < 0.25) then
		return state.cachedBall
	end
	state.lastBallScan = now

	local exactNames = { "MatchBall", "Football", "Ball", "SoccerBall" }
	for _, name in ipairs(exactNames) do
		local direct = workspace:FindFirstChild(name)
		if direct then
			if direct:IsA("BasePart") then
				state.cachedBall = direct
				return direct
			elseif direct:IsA("Model") and direct.PrimaryPart then
				state.cachedBall = direct.PrimaryPart
				return direct.PrimaryPart
			end
		end
	end

	local bestBall: BasePart? = nil
	local bestScore = -1
	local char = player.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart") :: BasePart?

	for _, obj in ipairs(workspace:GetDescendants()) do
		if obj:IsA("BasePart") and not obj.Anchored and not isCharacterPart(obj) then
			local lower = string.lower(obj.Name)
			local isBallNamed = string.find(lower, "ball", 1, true) ~= nil
				or string.find(lower, "soccer", 1, true) ~= nil
			local isSphere = obj:IsA("Part") and (obj :: Part).Shape == Enum.PartType.Ball

			if isBallNamed or isSphere then
				local score = (isBallNamed and 10 or 0) + (isSphere and 5 or 0)
				if hrp then
					local dist = (obj.Position - hrp.Position).Magnitude
					score -= math.min(dist * 0.02, 4)
				end
				if score > bestScore then
					bestScore = score
					bestBall = obj
				end
			end
		end
	end

	state.cachedBall = bestBall
	return bestBall
end

local function applyPlayerSpeed(now: number)
	if not state.speedEnabled then return end
	if state.antiBanEnabled and (now - state.lastSpeedSync) < AntiBan.jitter(0.06, 0.12) then
		return
	end
	state.lastSpeedSync = now

	local char = player.Character
	if not char then return end

	local safeSpeed = AntiBan.clampSpeed(state.playerSpeed)
	local hum = char:FindFirstChildOfClass("Humanoid")
	if hum and hum.WalkSpeed ~= safeSpeed then
		hum.WalkSpeed = safeSpeed
	end

	local hrp = char:FindFirstChild("HumanoidRootPart") :: BasePart?
	if hum and hrp and hum.MoveDirection.Magnitude > 0.05 then
		local desired = hum.MoveDirection.Unit * safeSpeed
		local cur = hrp.AssemblyLinearVelocity
		hrp.AssemblyLinearVelocity = Vector3.new(desired.X, cur.Y, desired.Z)
	end
end

local function applyInfStamina(now: number)
	if not state.infStamina then return end
	if state.antiBanEnabled and (now - state.lastStaminaSync) < AntiBan.jitter(0.18, 0.32) then
		return
	end
	state.lastStaminaSync = now

	local function scanContainer(root: Instance?)
		if not root then return end
		for _, inst in ipairs(root:GetDescendants()) do
			if inst:IsA("NumberValue") or inst:IsA("IntValue") then
				local n = string.lower(inst.Name)
				if string.find(n, "stamina", 1, true) or string.find(n, "energy", 1, true) then
					inst.Value = 100
				end
			end
		end
	end

	scanContainer(player)
	scanContainer(player.Character)

	if player.Character then
		for attrName, attrVal in pairs(player.Character:GetAttributes()) do
			local n = string.lower(attrName)
			if type(attrVal) == "number" and (string.find(n, "stamina", 1, true) or string.find(n, "energy", 1, true)) then
				player.Character:SetAttribute(attrName, 100)
			end
		end
	end
end

local function clearDashCooldowns(now: number)
	if state.antiBanEnabled and (now - state.lastCooldownClear) < AntiBan.jitter(0.14, 0.26) then
		return
	end
	state.lastCooldownClear = now

	local function resetRoot(root: Instance?)
		if not root then return end
		for _, inst in ipairs(root:GetDescendants()) do
			local lower = string.lower(inst.Name)
			if (inst:IsA("NumberValue") or inst:IsA("IntValue"))
				and (string.find(lower, "cooldown", 1, true) or string.find(lower, "dashcd", 1, true) or string.find(lower, "cd", 1, true))
			then
				pcall(function() (inst :: any).Value = 0 end)
			elseif inst:IsA("BoolValue") and string.find(lower, "dashdebounce", 1, true) then
				inst.Value = false
			end
		end
		for attrName, attrVal in pairs(root:GetAttributes()) do
			local lower = string.lower(attrName)
			if type(attrVal) == "number" and (string.find(lower, "cooldown", 1, true) or string.find(lower, "dashcd", 1, true)) then
				root:SetAttribute(attrName, 0)
			elseif type(attrVal) == "boolean" and string.find(lower, "debounce", 1, true) then
				root:SetAttribute(attrName, false)
			end
		end
	end

	resetRoot(player)
	resetRoot(player.Character)
end

local function performInfDash()
	if not state.infDash or state.unloaded then return end
	local now = os.clock()
	local minGap = if state.antiBanEnabled then AntiBan.jitter(0.14, 0.22) else 0.08
	if now - state.lastDashAt < minGap then return end
	if not AntiBan.allowAction(now, 14, 2.0) then return end
	state.lastDashAt = now

	clearDashCooldowns(now)

	local char = player.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart") :: BasePart?
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	if not hrp then return end

	local _, flatForward = getOrbitBasis()
	local dir = flatForward
	if hum and hum.MoveDirection.Magnitude > 0.05 then
		dir = Vector3.new(hum.MoveDirection.X, 0, hum.MoveDirection.Z).Unit
	end

	local safeDashForce = if state.antiBanEnabled then math.min(state.dashForce, 92) else state.dashForce
	local bv = Instance.new("BodyVelocity")
	bv.Name = "NBaoInfDash"
	bv.MaxForce = Vector3.new(1e5, 0, 1e5)
	bv.Velocity = dir * safeDashForce
	bv.Parent = hrp

	hrp.AssemblyLinearVelocity = Vector3.new(dir.X * safeDashForce, hrp.AssemblyLinearVelocity.Y, dir.Z * safeDashForce)

	task.delay(state.dashDuration, function()
		if bv.Parent then bv:Destroy() end
	end)
end

-- ScreenGui
local screenGui = Instance.new("ScreenGui")
screenGui.Name = EXISTING_NAME
screenGui.ResetOnSpawn = false
screenGui.IgnoreGuiInset = false
screenGui.DisplayOrder = 1000
screenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
screenGui.Parent = CoreGui

local frame = Instance.new("Frame")
frame.Name = "MainFrame"
frame.Size = UDim2.new(0, 292, 0, 412)
frame.Position = UDim2.new(0.5, -146, 0.45, 0)
frame.BackgroundColor3 = Color3.fromRGB(16, 18, 26)
frame.BorderSizePixel = 0
frame.Active = true
frame.Parent = screenGui
Instance.new("UICorner", frame).CornerRadius = UDim.new(0, 10)

local frameStroke = Instance.new("UIStroke")
frameStroke.Color = Color3.fromRGB(56, 189, 248)
frameStroke.Thickness = 1.5
frameStroke.Parent = frame

local dragHeader = Instance.new("TextLabel")
dragHeader.Size = UDim2.new(1, -56, 0, 28)
dragHeader.Position = UDim2.new(0, 12, 0, 8)
dragHeader.BackgroundTransparency = 1
dragHeader.Text = "NBao-vn | 3D Cam-Aim & Guard"
dragHeader.TextColor3 = Color3.fromRGB(240, 248, 255)
dragHeader.Font = Enum.Font.GothamBold
dragHeader.TextSize = 15
dragHeader.TextXAlignment = Enum.TextXAlignment.Left
dragHeader.Parent = frame

local closeBtn = Instance.new("TextButton")
closeBtn.Name = "CloseButton"
closeBtn.Size = UDim2.new(0, 26, 0, 26)
closeBtn.Position = UDim2.new(1, -36, 0, 8)
closeBtn.BackgroundColor3 = Color3.fromRGB(36, 40, 56)
closeBtn.Text = "X"
closeBtn.TextColor3 = Color3.fromRGB(248, 113, 113)
closeBtn.Font = Enum.Font.GothamBold
closeBtn.TextSize = 14
closeBtn.Parent = frame
Instance.new("UICorner", closeBtn).CornerRadius = UDim.new(0, 6)

local function makeToggle(textOff: string, yPos: number): TextButton
	local btn = Instance.new("TextButton")
	btn.Size = UDim2.new(1, -24, 0, 34)
	btn.Position = UDim2.new(0, 12, 0, yPos)
	btn.BackgroundColor3 = Color3.fromRGB(30, 36, 52)
	btn.Text = textOff
	btn.TextColor3 = Color3.fromRGB(203, 213, 225)
	btn.Font = Enum.Font.GothamBold
	btn.TextSize = 12
	btn.Parent = frame
	Instance.new("UICorner", btn).CornerRadius = UDim.new(0, 8)
	return btn
end

local function makeSlider(labelText: string, initialAlpha: number, yLabel: number, yBar: number)
	local lbl = Instance.new("TextLabel")
	lbl.Size = UDim2.new(1, -24, 0, 18)
	lbl.Position = UDim2.new(0, 12, 0, yLabel)
	lbl.BackgroundTransparency = 1
	lbl.Text = labelText
	lbl.TextColor3 = Color3.fromRGB(148, 163, 184)
	lbl.Font = Enum.Font.GothamMedium
	lbl.TextSize = 12
	lbl.TextXAlignment = Enum.TextXAlignment.Left
	lbl.Parent = frame

	local bg = Instance.new("TextButton")
	bg.Size = UDim2.new(1, -24, 0, 16)
	bg.Position = UDim2.new(0, 12, 0, yBar)
	bg.BackgroundColor3 = Color3.fromRGB(30, 36, 52)
	bg.BorderSizePixel = 0
	bg.Text = ""
	bg.AutoButtonColor = false
	bg.Parent = frame
	Instance.new("UICorner", bg).CornerRadius = UDim.new(1, 0)

	local fill = Instance.new("Frame")
	fill.Size = UDim2.new(initialAlpha, 0, 1, 0)
	fill.BackgroundColor3 = Color3.fromRGB(56, 189, 248)
	fill.BorderSizePixel = 0
	fill.Parent = bg
	Instance.new("UICorner", fill).CornerRadius = UDim.new(1, 0)

	local thumb = Instance.new("Frame")
	thumb.Size = UDim2.new(0, 18, 0, 18)
	thumb.AnchorPoint = Vector2.new(0.5, 0.5)
	thumb.Position = UDim2.new(initialAlpha, 0, 0.5, 0)
	thumb.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
	thumb.BorderSizePixel = 0
	thumb.Parent = bg
	Instance.new("UICorner", thumb).CornerRadius = UDim.new(1, 0)

	return lbl, bg, fill, thumb
end

local controlBtn = makeToggle("CONTROL BALL: OFF [F]", 44)
local ballAlpha = (state.controlSpeed - state.minBallSpeed) / (state.maxBallSpeed - state.minBallSpeed)
local ballSpeedLbl, ballSliderBg, ballFill, ballThumb = makeSlider(
	string.format("Ball Control Speed: %d", state.controlSpeed),
	ballAlpha,
	84,
	106
)

local speedToggleBtn = makeToggle("CUSTOM SPEED: OFF", 132)
local playerAlpha = (state.playerSpeed - state.minPlayerSpeed) / (state.maxPlayerSpeed - state.minPlayerSpeed)
local playerSpeedLbl, playerSliderBg, playerFill, playerThumb = makeSlider(
	string.format("Player Speed: %d", state.playerSpeed),
	playerAlpha,
	172,
	194
)

local staminaBtn = makeToggle("INF STAMINA: OFF", 222)
local dashBtn = makeToggle("INF DASH (NO CD): OFF [Q]", 264)
local antiBanBtn = makeToggle("ANTI-BAN GUARD: ON", 306)
local fpsBtn = makeToggle("FPS BOOST: OFF", 348)

local cursorDot = Instance.new("Frame")
cursorDot.Name = "NBaoCursor"
cursorDot.Size = UDim2.new(0, 12, 0, 12)
cursorDot.AnchorPoint = Vector2.new(0.5, 0.5)
cursorDot.BackgroundColor3 = Color3.fromRGB(56, 189, 248)
cursorDot.BorderSizePixel = 0
cursorDot.ZIndex = 100
cursorDot.Visible = false
cursorDot.Parent = screenGui
Instance.new("UICorner", cursorDot).CornerRadius = UDim.new(1, 0)
local cursorStroke = Instance.new("UIStroke")
cursorStroke.Color = Color3.fromRGB(255, 255, 255)
cursorStroke.Thickness = 1.5
cursorStroke.Parent = cursorDot

local function paintToggle(btn: TextButton, active: boolean, onText: string, offText: string)
	btn.Text = active and onText or offText
	btn.BackgroundColor3 = active and Color3.fromRGB(14, 165, 233) or Color3.fromRGB(30, 36, 52)
	btn.TextColor3 = active and Color3.fromRGB(255, 255, 255) or Color3.fromRGB(203, 213, 225)
end

local function setControlEnabled(enabled: boolean)
	state.controlEnabled = enabled
	if enabled then
		state.controlStartedAt = os.clock()
		state.lastBallPos = nil
		state.lastBallAuditAt = 0
		local ball = findBall(true)
		if ball then
			engageBallCamera(ball)
		end
	else
		clearBallForces()
		restoreCamera()
	end
	paintToggle(controlBtn, enabled, "CONTROL BALL: ON [F]", "CONTROL BALL: OFF [F]")
end

local function setSpeedEnabled(enabled: boolean)
	state.speedEnabled = enabled
	paintToggle(speedToggleBtn, enabled, "CUSTOM SPEED: ON", "CUSTOM SPEED: OFF")
end

local function setInfStamina(enabled: boolean)
	state.infStamina = enabled
	paintToggle(staminaBtn, enabled, "INF STAMINA: ON", "INF STAMINA: OFF")
	if enabled then applyInfStamina(os.clock()) end
end

local function setInfDash(enabled: boolean)
	state.infDash = enabled
	paintToggle(dashBtn, enabled, "INF DASH (NO CD): ON [Q]", "INF DASH (NO CD): OFF [Q]")
	if enabled then clearDashCooldowns(os.clock()) end
end

local function setAntiBanEnabled(enabled: boolean)
	state.antiBanEnabled = enabled
	state.antiBanBackoffUntil = 0
	paintToggle(antiBanBtn, enabled, "ANTI-BAN GUARD: ON", "ANTI-BAN GUARD: OFF")
end

local function toggleFpsBoost()
	setFpsBoost(not state.fpsBoost)
	paintToggle(fpsBtn, state.fpsBoost, "FPS BOOST: ON", "FPS BOOST: OFF")
end

local function updateBallSlider(posX: number)
	local absPos = ballSliderBg.AbsolutePosition.X
	local absSize = ballSliderBg.AbsoluteSize.X
	if absSize <= 0 then return end
	local alpha = math.clamp((posX - absPos) / absSize, 0, 1)
	ballFill.Size = UDim2.new(alpha, 0, 1, 0)
	ballThumb.Position = UDim2.new(alpha, 0, 0.5, 0)
	state.controlSpeed = math.floor(state.minBallSpeed + (state.maxBallSpeed - state.minBallSpeed) * alpha + 0.5)
	ballSpeedLbl.Text = string.format("Ball Control Speed: %d", state.controlSpeed)
end

local function updatePlayerSlider(posX: number)
	local absPos = playerSliderBg.AbsolutePosition.X
	local absSize = playerSliderBg.AbsoluteSize.X
	if absSize <= 0 then return end
	local alpha = math.clamp((posX - absPos) / absSize, 0, 1)
	playerFill.Size = UDim2.new(alpha, 0, 1, 0)
	playerThumb.Position = UDim2.new(alpha, 0, 0.5, 0)
	state.playerSpeed = math.floor(state.minPlayerSpeed + (state.maxPlayerSpeed - state.minPlayerSpeed) * alpha + 0.5)
	playerSpeedLbl.Text = string.format("Player Speed: %d", state.playerSpeed)
end

local function unloadScript()
	if state.unloaded then return end
	state.unloaded = true
	state.controlEnabled = false
	state.speedEnabled = false
	state.infStamina = false
	state.infDash = false
	if state.fpsBoost then
		setFpsBoost(false)
	end
	clearBallForces()
	restoreCamera()
	UserInputService.MouseIconEnabled = state.prevMouseIcon

	for _, conn in ipairs(connections) do
		if conn.Connected then conn:Disconnect() end
	end
	table.clear(connections)

	if screenGui and screenGui.Parent then
		screenGui:Destroy()
	end
end

track(closeBtn.MouseButton1Click:Connect(unloadScript))
track(controlBtn.MouseButton1Click:Connect(function() setControlEnabled(not state.controlEnabled) end))
track(speedToggleBtn.MouseButton1Click:Connect(function() setSpeedEnabled(not state.speedEnabled) end))
track(staminaBtn.MouseButton1Click:Connect(function() setInfStamina(not state.infStamina) end))
track(dashBtn.MouseButton1Click:Connect(function() setInfDash(not state.infDash) end))
track(antiBanBtn.MouseButton1Click:Connect(function() setAntiBanEnabled(not state.antiBanEnabled) end))
track(fpsBtn.MouseButton1Click:Connect(toggleFpsBoost))

track(frame.MouseEnter:Connect(function()
	state.prevMouseIcon = UserInputService.MouseIconEnabled
	state.hoveringUi = true
	UserInputService.MouseIconEnabled = true
end))

track(frame.MouseLeave:Connect(function()
	state.hoveringUi = false
	if not state.activeDrag then
		UserInputService.MouseIconEnabled = state.prevMouseIcon
	end
end))

track(frame.InputBegan:Connect(function(input: InputObject)
	if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
		state.activeDrag = "frame"
		state.dragStartMouse = Vector2.new(input.Position.X, input.Position.Y)
		state.dragStartPos = frame.Position
	end
end))

track(ballSliderBg.InputBegan:Connect(function(input: InputObject)
	if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
		state.activeDrag = "ballSlider"
		updateBallSlider(input.Position.X)
	end
end))

track(playerSliderBg.InputBegan:Connect(function(input: InputObject)
	if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
		state.activeDrag = "speedSlider"
		updatePlayerSlider(input.Position.X)
	end
end))

track(UserInputService.InputBegan:Connect(function(input: InputObject, processed: boolean)
	if state.unloaded then return end
	if not processed then
		if input.KeyCode == Enum.KeyCode.F then
			setControlEnabled(not state.controlEnabled)
			return
		elseif input.KeyCode == Enum.KeyCode.Q and state.infDash then
			performInfDash()
			return
		end
	end

	if state.controlEnabled and not state.hoveringUi and not state.activeDrag then
		if input.UserInputType == Enum.UserInputType.MouseButton2 or input.UserInputType == Enum.UserInputType.MouseButton3 then
			state.orbitingCam = true
			state.lastMousePos = UserInputService:GetMouseLocation()
		end
	end
end))

track(UserInputService.InputChanged:Connect(function(input: InputObject)
	if state.unloaded then return end

	if input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch then
		if state.activeDrag == "ballSlider" then
			updateBallSlider(input.Position.X)
		elseif state.activeDrag == "speedSlider" then
			updatePlayerSlider(input.Position.X)
		elseif state.activeDrag == "frame" then
			local delta = Vector2.new(input.Position.X, input.Position.Y) - state.dragStartMouse
			frame.Position = UDim2.new(
				state.dragStartPos.X.Scale,
				state.dragStartPos.X.Offset + delta.X,
				state.dragStartPos.Y.Scale,
				state.dragStartPos.Y.Offset + delta.Y
			)
		elseif state.controlEnabled and not state.hoveringUi and not state.activeDrag then
			local rightHeld = UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton2)
			local midHeld = UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton3)
			local locked = UserInputService.MouseBehavior == Enum.MouseBehavior.LockCenter

			if state.orbitingCam or rightHeld or midHeld or locked then
				local dx = input.Delta.X
				local dy = input.Delta.Y
				if math.abs(dx) < 0.001 and math.abs(dy) < 0.001 and state.lastMousePos then
					local cur = UserInputService:GetMouseLocation()
					dx = cur.X - state.lastMousePos.X
					dy = cur.Y - state.lastMousePos.Y
					state.lastMousePos = cur
				end
				state.camYaw -= dx * 0.0065
				state.camPitch = math.clamp(state.camPitch - dy * 0.0065, -1.1, 0.75)
			end
		end
	elseif input.UserInputType == Enum.UserInputType.MouseWheel and state.controlEnabled and not state.hoveringUi then
		state.camDistance = math.clamp(state.camDistance - input.Position.Z * 2.5, 6, 48)
	end
end))

track(UserInputService.InputEnded:Connect(function(input: InputObject)
	if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
		state.activeDrag = nil
		if not state.hoveringUi then
			UserInputService.MouseIconEnabled = state.prevMouseIcon
		end
	elseif input.UserInputType == Enum.UserInputType.MouseButton2 or input.UserInputType == Enum.UserInputType.MouseButton3 then
		state.orbitingCam = false
		state.lastMousePos = nil
	end
end))

track(RunService.RenderStepped:Connect(function()
	if state.unloaded then return end

	local active = state.hoveringUi or state.activeDrag ~= nil
	cursorDot.Visible = active
	if active then
		local mousePos = UserInputService:GetMouseLocation()
		local inset = GuiService:GetGuiInset()
		cursorDot.Position = UDim2.fromOffset(mousePos.X - inset.X, mousePos.Y - inset.Y)
		UserInputService.MouseIconEnabled = true
	end

	if state.controlEnabled then
		findBall(false)
	elseif state.camLocked then
		restoreCamera()
	end
end))

track(RunService.Heartbeat:Connect(function(dt: number)
	if state.unloaded then return end
	local now = os.clock()

	applyPlayerSpeed(now)

	if state.infStamina then
		applyInfStamina(now)
	end

	if state.infDash then
		clearDashCooldowns(now)
	end

	if not state.controlEnabled then
		clearBallForces()
		return
	end

	local ball = findBall(false)
	if not ball or ball.Anchored then
		clearBallForces()
		return
	end

	if not AntiBan.auditBallDisplacement(ball, now) then
		clearBallForces()
		return
	end

	if state.antiBanEnabled and now < state.antiBanBackoffUntil then
		clearBallForces()
		return
	end

	local weld = ball:FindFirstChild("OwnerWeld")
	if weld and weld:IsA("WeldConstraint") and (now - state.controlStartedAt < 2.5) then
		weld.Enabled = false
	end

	local look = getOrbitBasis()
	local aimDir = look
	if aimDir.Y < 0.08 and aimDir.Y > -0.08 then
		aimDir = Vector3.new(aimDir.X, 0, aimDir.Z).Unit
	end
	local safeBallSpeed = AntiBan.clampBallSpeed(state.controlSpeed)
	local targetVel = aimDir * safeBallSpeed

	if not activeForce or activeForce.Parent ~= ball then
		clearBallForces()
		local bv = Instance.new("BodyVelocity")
		bv.Name = "NBaoControlForce"
		bv.MaxForce = Vector3.new(2e5, 8e4, 2e5)
		bv.P = 4500
		bv.Velocity = targetVel
		bv.Parent = ball
		activeForce = bv
	else
		activeForce.MaxForce = Vector3.new(2e5, 8e4, 2e5)
		activeForce.Velocity = activeForce.Velocity:Lerp(targetVel, math.clamp(dt * 18, 0, 1))
	end

	local curVel = ball.AssemblyLinearVelocity
	local blendedVel = curVel:Lerp(targetVel, math.clamp(dt * 14, 0, 1))
	local maxUp = math.max(35, safeBallSpeed * 0.75)
	ball.AssemblyLinearVelocity = Vector3.new(
		blendedVel.X,
		math.clamp(blendedVel.Y, -65, maxUp),
		blendedVel.Z
	)
end))
