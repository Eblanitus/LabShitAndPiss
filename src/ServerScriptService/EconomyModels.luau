-- Модели хозяйственных построек экономики.
-- Дрон-носильщик — гусеничный/колёсный риг, движение его деталей — клиент CarrierVisuals.
-- Биореактора больше нет: трупы перерабатывает бак алхимического стола (TableDigest).
-- Станция носильщиков — П-образный гараж (шаблон ServerStorage.CarrierStationTemplate,
-- процедурный фолбэк той же формы, если шаблона ещё нет).
--
-- Договор для постройки (как у Стены, TowerModels.buildWallModel): Model с PrimaryPart "Root"
-- в точке (0, 0, 0) модели; пивот ставится на TOWER_Y над полом, низ модели — на -1.6;
-- след на полу — не шире Towers[тип].footprint (по умолчанию Grid.BuildSize = 4 studs).
-- Логика смотрит только на атрибуты модели, которые ставит TowerBuilder/Carriers:
--   Type, HP, MaxHP, CellX, CellZ — как у любой постройки.
-- На модели стола (не постройки): Processing — сколько грузов в баке (TableDigest);
--   Carriers — сколько всего носильщиков, Unreachable — сколько трупов лежит без проезда (Carriers).
--
-- Договор для дрона-носильщика: Model с PrimaryPart "Root", пивот — центр корпуса на полу
-- (Carriers ставит его на высоту пола + Economy.carrierLift). Атрибуты, которые ведёт Carriers:
--   State — "idle" | "out" (едет к трупу) | "wait" (ждёт напарников у туши) | "back" (везёт) | "park" (едет в бокс);
--   Loaded — везёт ли груз; Crew — сколько дронов тянет эту тушу вместе;
--   Element — элемент станции (красит светящиеся детали; заряженный дрон взрывается при гибели).
-- Деталь "Cargo" (если есть) Carriers показывает только с грузом.
--
-- Перекраска по атрибуту Element (bindElementTint): детали с GlbMaterial Glow_White / Glass /
-- Panel_Light (или, если атрибута нет, по имени Glow_/Glass/Panel_Light) берут цвет элемента;
-- пустые — свой нейтральный. Прозрачность стекла авторская, поэтому её не затираем в 0.
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")
local ServerStorage = game:GetService("ServerStorage")

local Economy = require(ReplicatedStorage:WaitForChild("Economy"))
local Elements = require(ReplicatedStorage:WaitForChild("Elements"))
local CarrierRig = require(ServerScriptService:WaitForChild("CarrierRig"))

local EconomyModels = {}

local BASE_Y = -1.6 -- низ постройки в координатах модели (как у Стены и Колбы)

local function part(model, name, size, cframe, color, material, transparency)
	local p = Instance.new("Part")
	p.Name = name
	p.Size = size
	p.CFrame = cframe
	p.Color = color
	p.Material = material or Enum.Material.SmoothPlastic
	p.Transparency = transparency or 0
	p.Anchored = true
	p.CanCollide = false
	p.CanTouch = false
	p.TopSurface = Enum.SurfaceType.Smooth
	p.BottomSurface = Enum.SurfaceType.Smooth
	p.Parent = model
	return p
end

local function rootOf(model)
	local root = Instance.new("Part")
	root.Name = "Root"
	root.Size = Vector3.new(0.2, 0.2, 0.2)
	root.Transparency = 1
	root.Anchored = true
	root.CanCollide = false
	root.CanQuery = false
	root.CFrame = CFrame.new()
	root.Parent = model
	model.PrimaryPart = root
	return root
end

-- ===== Перекраска по элементу =====
-- Три вида деталей, реагирующих на элемент: светящаяся, стекло, светлая панель.
local EMPTY_TINT = {
	Glow_White = Color3.fromRGB(255, 255, 255),
	Glass = Color3.fromRGB(225, 240, 245),
	Panel_Light = Color3.fromRGB(176, 182, 192),
}

local function tintKind(p)
	local attr = p:GetAttribute("GlbMaterial")
	if EMPTY_TINT[attr] then
		return attr
	end
	-- У процедурных деталей (и старых шаблонов) атрибута может не быть — смотрим имя.
	local name = p.Name
	if name:find("Glow_") then
		return "Glow_White"
	end
	if name:find("Glass") then
		return "Glass"
	end
	if name:find("Panel_Light") then
		return "Panel_Light"
	end
	return nil
end

local function applyTint(p, kind, elementKey)
	local elementData = elementKey and Elements[elementKey]
	if elementData and elementData.color then
		p.Color = elementData.color
	else
		p.Color = EMPTY_TINT[kind]
	end
	-- Стекло сохраняет авторскую прозрачность (0.55) — не затираем её в 0.
	if kind ~= "Glass" then
		p.Transparency = 0
	else
		p.Transparency = 0.55
	end
end

local function bindElementTint(model)
	local parts = {}
	for _, inst in model:GetDescendants() do
		if inst:IsA("BasePart") then
			local kind = tintKind(inst)
			if kind then
				table.insert(parts, { part = inst, kind = kind })
			end
		end
	end
	if #parts == 0 then
		return
	end
	local function refresh()
		local elementKey = model:GetAttribute("Element")
		for _, entry in parts do
			applyTint(entry.part, entry.kind, elementKey)
		end
	end
	refresh()
	local conn = model:GetAttributeChangedSignal("Element"):Connect(refresh)
	model.Destroying:Connect(function()
		conn:Disconnect()
	end)
end

-- ===== Станция носильщиков =====

-- Процедурный фолбэк: П-образный гараж, открытый карман смотрит на -Z.
local function buildStationFallback(towerData)
	local model = Instance.new("Model")
	model.Name = towerData.name
	local root = rootOf(model)

	local shape = typeof(towerData.footprintShape) == "table" and towerData.footprintShape or {}
	local width = shape.width or towerData.footprint or 7.4
	local depth = shape.depth or 5.6
	local pocketW = shape.pocketWidth or 4.6

	local height = 3.0
	local midY = BASE_Y + height / 2
	local zFront = -depth / 2
	local zBack = depth / 2
	local backT = 0.6 -- тонкая задняя стенка: боксы (z = 1.55) должны лежать в кармане
	local zBackCenter = zBack - backT / 2
	local wingT = math.max((width - pocketW) / 2, 0.4)
	local wingX = pocketW / 2 + wingT / 2

	local function stationPart(name, size, cf, color, material, glb)
		local p = part(model, name, size, cf, color, material)
		p.CanCollide = true
		if glb then
			p:SetAttribute("GlbMaterial", glb)
		end
		return p
	end

	-- Задняя стенка и два крыла буквы «П» (карман открыт в сторону -Z).
	stationPart("Back", Vector3.new(width, height, backT), CFrame.new(0, midY, zBackCenter),
		Color3.fromRGB(90, 96, 104), Enum.Material.Metal, "Steel_Mid")
	stationPart("Wing_L", Vector3.new(wingT, height, depth), CFrame.new(-wingX, midY, 0),
		Color3.fromRGB(90, 96, 104), Enum.Material.Metal, "Steel_Mid")
	stationPart("Wing_R", Vector3.new(wingT, height, depth), CFrame.new(wingX, midY, 0),
		Color3.fromRGB(90, 96, 104), Enum.Material.Metal, "Steel_Mid")

	-- Бронестворки у входа в карман (клиент CarrierVisuals опускает пару при выезде дрона).
	local doorW = pocketW / 2
	local doorT = 0.3
	local doorZ = zFront - doorT / 2
	local glowY = midY + height / 2 - 0.35
	for _, side in { { suffix = "L", sign = -1 }, { suffix = "R", sign = 1 } } do
		local x = side.sign * doorW / 2
		stationPart("Door_" .. side.suffix, Vector3.new(doorW, height, doorT),
			CFrame.new(x, midY, doorZ), Color3.fromRGB(56, 60, 66), Enum.Material.Metal, "Steel_Dark")
		stationPart("Glow_door_" .. side.suffix, Vector3.new(doorW - 0.3, 0.25, 0.1),
			CFrame.new(x, glowY, doorZ - doorT / 2 - 0.05), Color3.fromRGB(255, 255, 255),
			Enum.Material.Neon, "Glow_White")
	end

	-- Маркеры боксов дронов — на Root (координаты станции, низ на полу).
	local bayL = Instance.new("Attachment")
	bayL.Name = "BayL"
	bayL.Position = Vector3.new(-1.18, BASE_Y, 1.55)
	bayL.Parent = root
	local bayR = Instance.new("Attachment")
	bayR.Name = "BayR"
	bayR.Position = Vector3.new(1.18, BASE_Y, 1.55)
	bayR.Parent = root

	bindElementTint(model)
	return model
end

-- Станция носильщиков: П-образный гараж с двумя боксами для дронов.
function EconomyModels.CarrierStation(towerData)
	local template = ServerStorage:FindFirstChild("CarrierStationTemplate")
	if template then
		local model = template:Clone()
		model.Name = towerData.name
		bindElementTint(model)
		return model
	end
	return buildStationFallback(towerData)
end

-- ===== Дрон-носильщик =====

-- Колёсная колба CarrierRig. Ужат до CARRIER_SCALE: путь Carriers ищет по занятости клеток
-- без запаса на ширину тела — габарит не больше прежнего ровера, поэтому дрон не задевает
-- постройки, мимо которых проходит центр.
local CARRIER_SCALE = 0.42

function EconomyModels.Carrier()
	local template = ServerStorage:FindFirstChild("CarrierDroneTemplate")
	if template then
		local model = template:Clone()
		model.Name = "Носильщик"
		local cargo = model:FindFirstChild("Cargo")
		if cargo and cargo:IsA("BasePart") then
			cargo.Transparency = 1
		end
		bindElementTint(model)
		return model
	end
	local model = CarrierRig.Build(CARRIER_SCALE, Economy.carrierLift)
	model.Name = "Носильщик"
	return model
end

return EconomyModels