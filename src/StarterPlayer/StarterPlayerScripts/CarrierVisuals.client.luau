-- Дроны-носильщики на клиенте: кузов, колёса/гусеницы и анимация подбора/сдачи груза.
-- Сервер ставит только атрибуты на дроне (State, Loaded, Crew, Element) и двигает дрона
-- целиком; гонять CFrame каждой детали с сервера значило бы реплицировать их каждый кадр
-- ради картинки (тот же довод, что у BuildingVisuals).
--
-- Поддерживаются оба рига дрона:
--   новый  — CabHinge, BoomSlide, RakeHinge (на Boom_Steel_Light), PusherSlide, PusherS1..S4;
--   старый — BinHinge + WheelJoint (колёсная колба CarrierRig).
-- Новый риг:
--   при переходе в State = "wait" (подбор) — подъём корпуса, вынос/опускание клешни и возврат;
--   при сдаче груза (Loaded true -> false) — подъём корпуса, выдвижение толкателя и возврат.
--
-- Плюс бронестворки Станции носильщиков: при обновлении BayOpen1/BayOpen2 пара створок
-- опускается на DOOR_DROP вниз, держится DOOR_HOLD и поднимается обратно.
local RunService = game:GetService("RunService")
local Workspace = game:GetService("Workspace")
local TweenService = game:GetService("TweenService")

local carriersFolder = Workspace:WaitForChild("Carriers")
local towersFolder = Workspace:WaitForChild("Towers")

local TIP_TIME = 0.5 -- сек на подъём кузова (старый риг)
local TIP_HOLD = 1.1 -- сек от сдачи груза до команды «опустить» (старый риг)
local WAIT_ANCHOR = 15

local PICK_DUR = 1.1 -- сек на цикл подбора (новый риг)
local DUMP_DUR = 1.2 -- сек на цикл сдачи груза (новый риг)
local BOOM_OUT = 0.55 -- насколько выносится стрела вперёд (+ -Z)
local PUSH_OUT = 1.35 -- насколько выдвигается толкатель вперёд (+ -Z)
local PUSHER_SHARES = { 0.25, 0.5, 0.75, 1.0 }
local CAB_ANGLE = math.rad(28)
local RAKE_ANGLE = math.rad(35)

local DOOR_DROP = 2.32 -- насколько опускается бронестворка станции
local DOOR_LOWER_TIME = 0.3
local DOOR_HOLD = 1.8 -- сколько створка держится опущенной
local DOOR_RAISE_TIME = 0.35

local drones = {} -- [model] = entry
local stationBays = {} -- [station] = { [bay] = { items, tweens, token } }

local function smooth(t)
	return t * t * (3 - 2 * t)
end

local function seg(p, a, b)
	if p <= a then
		return 0
	elseif p >= b then
		return 1
	end
	return (p - a) / (b - a)
end

-- Трапеция 0 -> 1 -> 0 на отрезке p ∈ [0, 1].
local function trapezoid(p, riseA, riseB, fallA, fallB)
	return math.min(seg(p, riseA, riseB), 1 - seg(p, fallA, fallB))
end

local function pickPose(p)
	local cab = trapezoid(p, 0.0, 0.25, 0.72, 1.0)
	local boom = trapezoid(p, 0.2, 0.45, 0.55, 0.78)
	local rake = trapezoid(p, 0.35, 0.5, 0.5, 0.72)
	return cab, boom, rake
end

local function dumpPose(p)
	local cab = trapezoid(p, 0.0, 0.22, 0.78, 1.0)
	local push = trapezoid(p, 0.18, 0.45, 0.65, 0.9)
	return cab, push
end

local function applyNewRig(entry, cab, boom, rake, push)
	if entry.cabHinge then
		entry.cabHinge.C0 = entry.cabBase * CFrame.Angles(CAB_ANGLE * cab, 0, 0)
	end
	if entry.boomSlide then
		entry.boomSlide.C0 = entry.boomBase * CFrame.new(0, 0, -BOOM_OUT * boom)
	end
	if entry.rakeHinge then
		entry.rakeHinge.C0 = entry.rakeBase * CFrame.Angles(RAKE_ANGLE * rake, 0, 0)
	end
	if entry.pusherSlide then
		entry.pusherSlide.C0 = entry.pusherBase * CFrame.new(0, 0, -PUSH_OUT * push)
	end
	for i, item in entry.pusherS do
		local share = PUSHER_SHARES[i] or 1
		item.joint.C0 = item.base * CFrame.new(0, 0, -PUSH_OUT * share * push)
	end
end

local function attachDrone(model)
	if drones[model] or not model:IsA("Model") then
		return
	end
	task.spawn(function()
		local root = model:WaitForChild("Root", WAIT_ANCHOR)
		if not root or not model.Parent then
			return
		end
		local entry = {
			root = root,
			loaded = model:GetAttribute("Loaded") == true,
			lastState = nil,
			pick = 0,
			pickActive = false,
			dump = 0,
			dumpActive = false,
			last = root.Position,
		}

		local function findJoint(name)
			local joint = root:FindFirstChild(name)
			if joint and joint:IsA("Motor6D") then
				return joint
			end
			joint = model:FindFirstChild(name, true)
			if joint and joint:IsA("Motor6D") then
				return joint
			end
			return nil
		end

		local cabHinge = findJoint("CabHinge")
		if cabHinge then
			-- Новый гусеничный риг.
			entry.newRig = true
			entry.cabHinge = cabHinge
			entry.cabBase = cabHinge.C0
			local boom = findJoint("BoomSlide")
			if boom then
				entry.boomSlide = boom
				entry.boomBase = boom.C0
			end
			local rake = findJoint("RakeHinge")
			if rake then
				entry.rakeHinge = rake
				entry.rakeBase = rake.C0
			end
			local pusher = findJoint("PusherSlide")
			if pusher then
				entry.pusherSlide = pusher
				entry.pusherBase = pusher.C0
			end
			entry.pusherS = {}
			for i = 1, 4 do
				local joint = findJoint("PusherS" .. i)
				if joint then
					entry.pusherS[i] = { joint = joint, base = joint.C0 }
				end
			end
		else
			local hinge = findJoint("BinHinge")
			if not hinge then
				return
			end
			-- Старый колёсный риг (CarrierRig).
			entry.newRig = false
			entry.hinge = hinge
			entry.hingeBase = hinge.C0
			entry.tipAngle = math.rad(hinge:GetAttribute("TipAngle") or 45)
			entry.tip = 0
			entry.tipUntil = 0
			entry.wheels = {}
			local function addWheel(joint)
				if joint:IsA("Motor6D") and joint.Name == "WheelJoint" then
					table.insert(entry.wheels, { joint = joint, base = joint.C0, angle = 0, radius = joint:GetAttribute("Radius") or 0.8 })
				end
			end
			for _, joint in root:GetChildren() do
				addWheel(joint)
			end
			root.ChildAdded:Connect(addWheel)
		end

		drones[model] = entry
	end)
end

RunService.RenderStepped:Connect(function(dt)
	local now = os.clock()
	for model, entry in drones do
		if not model.Parent or not entry.root.Parent then
			drones[model] = nil
		else
			local loaded = model:GetAttribute("Loaded") == true
			if entry.newRig then
				local state = model:GetAttribute("State")
				if state == "wait" and entry.lastState ~= "wait" then
					entry.pick = 0
					entry.pickActive = true
				end
				entry.lastState = state
				if entry.loaded and not loaded then
					entry.dump = 0
					entry.dumpActive = true
				end
				entry.loaded = loaded
				if entry.pickActive then
					entry.pick += dt / PICK_DUR
					if entry.pick >= 1 then
						entry.pick = 0
						entry.pickActive = false
					end
				end
				if entry.dumpActive then
					entry.dump += dt / DUMP_DUR
					if entry.dump >= 1 then
						entry.dump = 0
						entry.dumpActive = false
					end
				end
				local pCab, pBoom, pRake = 0, 0, 0
				if entry.pickActive then
					pCab, pBoom, pRake = pickPose(entry.pick)
				end
				local dCab, push = 0, 0
				if entry.dumpActive then
					dCab, push = dumpPose(entry.dump)
				end
				applyNewRig(entry, math.max(pCab, dCab), pBoom, pRake, push)
			else
				-- Старый риг: кузов опрокидывается после сдачи груза, колёса крутятся по пути.
				if entry.loaded and not loaded then
					entry.tipUntil = now + TIP_HOLD
				end
				entry.loaded = loaded
				local want = now < entry.tipUntil and 1 or 0
				if entry.tip ~= want then
					local step = dt / TIP_TIME
					entry.tip = want > entry.tip and math.min(entry.tip + step, 1) or math.max(entry.tip - step, 0)
					entry.hinge.C0 = entry.hingeBase * CFrame.Angles(entry.tipAngle * smooth(entry.tip), 0, 0)
				end
				local position = entry.root.Position
				local moved = (position - entry.last):Dot(entry.root.CFrame.LookVector)
				entry.last = position
				if math.abs(moved) > 1e-4 then
					for _, wheel in entry.wheels do
						wheel.angle = (wheel.angle + moved / wheel.radius) % (2 * math.pi)
						wheel.joint.C0 = wheel.base * CFrame.Angles(wheel.angle, 0, 0)
					end
				end
			end
		end
	end
end)

for _, model in carriersFolder:GetChildren() do
	attachDrone(model)
end
carriersFolder.ChildAdded:Connect(attachDrone)

-- ===== Бронестворки Станции носильщиков =====

local function animateBay(station, bay)
	local anim = stationBays[station]
	local set = anim and anim[bay]
	if not set then
		return
	end
	for _, tw in set.tweens do
		tw:Cancel()
	end
	set.tweens = {}
	for _, item in set.items do
		if item.part.Parent then
			local target = item.base + Vector3.new(0, -DOOR_DROP, 0)
			local tw = TweenService:Create(item.part, TweenInfo.new(DOOR_LOWER_TIME, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), { CFrame = target })
			table.insert(set.tweens, tw)
			tw:Play()
		end
	end
	set.token += 1
	local token = set.token
	task.delay(DOOR_HOLD, function()
		if not station.Parent or set.token ~= token then
			return
		end
		for _, item in set.items do
			if item.part.Parent then
				local tw = TweenService:Create(item.part, TweenInfo.new(DOOR_RAISE_TIME, Enum.EasingStyle.Quad, Enum.EasingDirection.InOut), { CFrame = item.base })
				tw:Play()
			end
		end
	end)
end

local function attachStation(station)
	if stationBays[station] then
		return
	end
	local doorL = station:FindFirstChild("Door_L", true)
	local doorR = station:FindFirstChild("Door_R", true)
	local glowL = station:FindFirstChild("Glow_door_L", true)
	local glowR = station:FindFirstChild("Glow_door_R", true)
	if not (doorL and doorR) then
		return
	end
	local function makeSet(list)
		local items = {}
		for _, p in list do
			if p and p:IsA("BasePart") then
				table.insert(items, { part = p, base = p.CFrame })
			end
		end
		return { items = items, tweens = {}, token = 0 }
	end
	stationBays[station] = {
		[1] = makeSet({ doorL, glowL }),
		[2] = makeSet({ doorR, glowR }),
	}
	station:GetAttributeChangedSignal("BayOpen1"):Connect(function()
		animateBay(station, 1)
	end)
	station:GetAttributeChangedSignal("BayOpen2"):Connect(function()
		animateBay(station, 2)
	end)
	station.Destroying:Connect(function()
		local anim = stationBays[station]
		if anim then
			for _, set in anim do
				for _, tw in set.tweens do
					tw:Cancel()
				end
			end
		end
		stationBays[station] = nil
	end)
	-- Если ворота открыли незадолго до подключения клиента — проиграть опускание сразу.
	local serverNow = Workspace:GetServerTimeNow()
	for bay = 1, 2 do
		local opened = station:GetAttribute("BayOpen" .. bay)
		if typeof(opened) == "number" and serverNow - opened < DOOR_HOLD + 2 then
			animateBay(station, bay)
		end
	end
end

local function attachTower(child)
	if child:IsA("Model") and child:GetAttribute("Type") == "CarrierStation" then
		attachStation(child)
	end
end

for _, child in towersFolder:GetChildren() do
	attachTower(child)
end
towersFolder.ChildAdded:Connect(attachTower)