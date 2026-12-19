-- Шаблоны Станции носильщиков и Гусеничного дрона-носильщика из оптимизированных .glb:
--   Модели/CarrierStation/carrier_station_opt.glb  (11 деталей, 1624 треуг.)
--   Модели/CarrierStation/carrier_drone_opt.glb    (22 детали, 3684 треуг.)
-- Оптимизированные .glb собирает: python tools/carrier_station/merge_glb.py
--
-- Порядок в Roblox Studio:
--   1. Avatar / Home → Import 3D файлов carrier_station_opt.glb и carrier_drone_opt.glb
--      (настройки по умолчанию, оба окажутся в Workspace).
--   2. View → Command Bar → вставить весь этот файл → Enter.
--   3. Ctrl+S / Save to Roblox.
--
-- Что делает скрипт:
--   * Переводит 1 единицу .glb = 1 стад (проверяет габарит по ширине).
--   * Разворачивает на 180° вокруг Y, чтобы перед (-Z в Roblox) смотрел вперёд:
--       - у станции открытый П-карман смотрит на -Z;
--       - у дрона грабли-клешня смотрят на -Z (LookVector).
--   * Назначает цвета, материалы Roblox и атрибут GlbMaterial по имени детали
--     (Import 3D теряет часть свойств).
--   * CarrierStationTemplate кладётся в ServerStorage:
--       - Root на (0, 0, 0), низ корпуса на y = -1.6 (договор EconomyModels / TOWER_Y = 1.6);
--       - Door_L, Glow_door_L, Door_R, Glow_door_R оставлены отдельными деталями для спуска вниз;
--       - маркеры BayL / BayR (Attachment на Root) показывают места парковки внутри боксов.
--   * CarrierDroneTemplate кладётся в ServerStorage:
--       - Root на (0, 0, 0), гусеницы стоят на y = 0;
--       - Cargo — прямой ребёнок модели, Transparency = 1 (Carriers показывает при грузе);
--       - Motor6D-шарниры на Root: CabHinge, BoomSlide, RakeHinge, PusherSlide, PusherS1..S4
--         (анимирует клиент CarrierVisuals.client.luau).
local ServerStorage = game:GetService("ServerStorage")
local Workspace = game:GetService("Workspace")
local ChangeHistoryService = game:GetService("ChangeHistoryService")

local BASE_Y = -1.6 -- низ постройки в локальных координатах модели (как у Стены и Колбы)
-- Import 3D Roblox Studio уже импортирует модели передом в -Z (проверено по координатам в Studio).
local TURN = CFrame.identity

local PALETTE = {
	Steel_Dark = { color = Color3.fromRGB(45, 48, 55), material = Enum.Material.Metal, transparency = 0 },
	Steel_Mid = { color = Color3.fromRGB(65, 70, 78), material = Enum.Material.Metal, transparency = 0 },
	Steel_Light = { color = Color3.fromRGB(95, 100, 110), material = Enum.Material.Metal, transparency = 0 },
	Plastic_Black = { color = Color3.fromRGB(24, 25, 28), material = Enum.Material.SmoothPlastic, transparency = 0 },
	Panel_Light = { color = Color3.fromRGB(176, 182, 192), material = Enum.Material.SmoothPlastic, transparency = 0 },
	Glow_White = { color = Color3.fromRGB(255, 255, 255), material = Enum.Material.Neon, transparency = 0 },
	Glass = { color = Color3.fromRGB(225, 240, 245), material = Enum.Material.Glass, transparency = 0.55 },
	Cargo = { color = Color3.fromRGB(115, 86, 56), material = Enum.Material.Slate, transparency = 1 },
}

local function matRole(partName)
	if partName == "Cargo" then
		return "Cargo"
	end
	if partName == "Door_L" or partName == "Door_R" then
		return "Steel_Mid"
	end
	if partName == "Glow_door_L" or partName == "Glow_door_R" then
		return "Glow_White"
	end
	if partName == "Pusher_s1" or partName == "Pusher_s2" or partName == "Pusher_s3" or partName == "Pusher_s4" then
		return "Steel_Light"
	end
	for role in PALETTE do
		if partName:sub(-#role) == role then
			return role
		end
	end
	return "Steel_Mid"
end

local function applyStyle(part)
	local role = matRole(part.Name)
	local spec = PALETTE[role] or PALETTE.Steel_Mid
	part.Color = spec.color
	part.Material = spec.material
	part.Transparency = spec.transparency
	part:SetAttribute("GlbMaterial", role)
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
end

local function findImport(hint)
	local low = hint:lower()
	for _, parent in { Workspace, ServerStorage } do
		for _, child in parent:GetChildren() do
			if child:IsA("Model") and child.Name:lower():find(low, 1, true) then
				return child
			end
		end
	end
	return nil
end

local function makeRoot(model, anchored)
	local root = Instance.new("Part")
	root.Name = "Root"
	root.Size = Vector3.new(0.2, 0.2, 0.2)
	root.Transparency = 1
	root.Anchored = anchored
	root.CanCollide = false
	root.CanQuery = false
	root.CanTouch = false
	root.CFrame = CFrame.new(0, 0, 0)
	root.Parent = model
	model.PrimaryPart = root
	return root
end

local function flattenAndTransform(src, targetModel, expectedWidth, floorY)
	local meshes = {}
	for _, d in src:GetDescendants() do
		if d:IsA("BasePart") then
			table.insert(meshes, d)
		end
	end
	assert(#meshes > 0, ("В импорте %s нет BasePart"):format(src.Name))

	-- Габарит до выравнивания: вычисляем центр по XZ, нижнюю грань Y и масштаб к expectedWidth.
	local minV = Vector3.new(math.huge, math.huge, math.huge)
	local maxV = Vector3.new(-math.huge, -math.huge, -math.huge)
	for _, p in meshes do
		local cf = p.CFrame
		local half = p.Size * 0.5
		for _, sx in { -1, 1 } do
			for _, sy in { -1, 1 } do
				for _, sz in { -1, 1 } do
					local corner = cf:PointToWorldSpace(Vector3.new(sx * half.X, sy * half.Y, sz * half.Z))
					minV = Vector3.new(math.min(minV.X, corner.X), math.min(minV.Y, corner.Y), math.min(minV.Z, corner.Z))
					maxV = Vector3.new(math.max(maxV.X, corner.X), math.max(maxV.Y, corner.Y), math.max(maxV.Z, corner.Z))
				end
			end
		end
	end
	local size = maxV - minV
	local scale = expectedWidth / math.max(size.X, 1e-4)
	local center = Vector3.new((minV.X + maxV.X) * 0.5, minV.Y, (minV.Z + maxV.Z) * 0.5)

	local parts = {}
	for _, p in meshes do
		local clone = p:Clone()
		local rel = p.CFrame - center
		clone.Size = p.Size * scale
		clone.CFrame = CFrame.new(0, floorY, 0) * TURN * CFrame.new(rel.Position * scale) * rel.Rotation
		clone.Parent = targetModel
		applyStyle(clone)
		-- Снимаем суффикс _001 / дубли импорта
		clone.Name = clone.Name:gsub("%.%d+$", "")
		table.insert(parts, clone)
	end
	return parts
end

local function addWeld(a, b)
	local w = Instance.new("WeldConstraint")
	w.Part0 = a
	w.Part1 = b
	w.Parent = b
end

local function addMotor(name, part0, part1, pivotPos)
	local m = Instance.new("Motor6D")
	m.Name = name
	m.Part0 = part0
	m.Part1 = part1
	local at = CFrame.new(pivotPos)
	m.C0 = part0.CFrame:ToObjectSpace(at)
	m.C1 = part1.CFrame:ToObjectSpace(at)
	m.Parent = part0
	return m
end

local function buildStationTemplate()
	local src = findImport("carrier_station_opt") or findImport("carrier_station")
	if not src then
		warn("[prepare_carrier_station] не найден импорт carrier_station_opt")
		return
	end
	local existing = ServerStorage:FindFirstChild("CarrierStationTemplate")
	if existing then
		existing:Destroy()
	end
	local model = Instance.new("Model")
	model.Name = "CarrierStationTemplate"
	local root = makeRoot(model, true)
	local parts = flattenAndTransform(src, model, 7.50, BASE_Y)
	for _, p in parts do
		p.Anchored = true
		p.Massless = true
		-- Главный твёрдый корпус (остальные — через solidify в TowerBuilder, двери оставим проходимыми)
		if p.Name == "Static_Steel_Dark" or p.Name == "Static_Steel_Mid" then
			p.CanCollide = true
		end
	end
	-- Точки парковки дронов строго за соответствующей створкой (BayL <-> Door_L, BayR <-> Door_R).
	local doorL = model:FindFirstChild("Door_L")
	local doorR = model:FindFirstChild("Door_R")
	local bayL = Instance.new("Attachment")
	bayL.Name = "BayL"
	bayL.Position = Vector3.new(doorL and doorL.Position.X or 1.18, BASE_Y, 1.55)
	bayL.Parent = root
	local bayR = Instance.new("Attachment")
	bayR.Name = "BayR"
	bayR.Position = Vector3.new(doorR and doorR.Position.X or -1.18, BASE_Y, 1.55)
	bayR.Parent = root

	model.Parent = ServerStorage
	src:Destroy()
	print(("[prepare_carrier_station] CarrierStationTemplate готов (%d деталей)"):format(#parts))
end

local function buildDroneTemplate()
	local src = findImport("carrier_drone_opt") or findImport("carrier_drone")
	if not src then
		warn("[prepare_carrier_station] не найден импорт carrier_drone_opt")
		return
	end
	local existing = ServerStorage:FindFirstChild("CarrierDroneTemplate")
	if existing then
		existing:Destroy()
	end
	local model = Instance.new("Model")
	model.Name = "CarrierDroneTemplate"
	local root = makeRoot(model, true)
	local parts = flattenAndTransform(src, model, 1.86, 0.0)

	local byName = {}
	for _, p in parts do
		p.Anchored = false
		p.Massless = true
		byName[p.Name] = p
	end

	-- 1. Статичное шасси -> Weld к Root
	for _, p in parts do
		if p.Name:sub(1, 8) == "Chassis_" or p.Name == "Cargo" then
			addWeld(root, p)
		end
	end

	-- Точный расчёт осей относительно Forma-координат (привязка к Cab_Glass z=+0.76).
	local cabGlass = byName["Cab_Glass"]
	local zShift = cabGlass and (cabGlass.Position.Z - 0.76) or 0
	local function atZ(z)
		return z + zShift
	end

	-- 2. Подвижная кабина (поворот вокруг задней оси hinge_axle: y=0.68, z=+0.74)
	local cabPivot = Vector3.new(0, 0.68, atZ(0.74))
	local cabMaster = byName["Cab_Steel_Dark"]
	if cabMaster then
		addMotor("CabHinge", root, cabMaster, cabPivot)
		for _, p in parts do
			if p.Name:sub(1, 4) == "Cab_" and p ~= cabMaster then
				addWeld(cabMaster, p)
			end
		end
	end

	-- 3. Телескопические тяги Boom (скольжение по -Z вперёд)
	local boomMaster = byName["Boom_Steel_Light"]
	if boomMaster then
		addMotor("BoomSlide", root, boomMaster, Vector3.new(0, 0.52, atZ(-0.72)))
	end

	-- 4. Грабли-клешня (шарнир Boom_axle на переднем конце Boom: y=0.52, z=-0.72)
	local rakeMaster = byName["Rake_Steel_Mid"]
	if rakeMaster and boomMaster then
		addMotor("RakeHinge", boomMaster, rakeMaster, Vector3.new(0, 0.52, atZ(-0.72)))
		for _, p in parts do
			if p.Name:sub(1, 5) == "Rake_" and p ~= rakeMaster then
				addWeld(rakeMaster, p)
			end
		end
	end

	-- 5. Выталкиватель Pusher (головка + 4-ступенчатый телескоп, без хвоста)
	local pusherMaster = byName["Pusher_Steel_Light"]
	if pusherMaster then
		addMotor("PusherSlide", root, pusherMaster, Vector3.new(0, 0.44, atZ(0.58)))
		if byName["Pusher_Steel_Dark"] then
			addWeld(pusherMaster, byName["Pusher_Steel_Dark"])
		end
	end
	for i = 1, 4 do
		local st = byName["Pusher_s" .. i]
		if st then
			addMotor("PusherS" .. i, root, st, st.Position)
		end
	end

	model.Parent = ServerStorage
	src:Destroy()
	print(("[prepare_carrier_station] CarrierDroneTemplate готов (%d деталей)"):format(#parts))
end

local rec = ChangeHistoryService:TryBeginRecording("PrepareCarrierStation")
buildStationTemplate()
buildDroneTemplate()
if rec then
	ChangeHistoryService:FinishRecording(rec, Enum.FinishRecordingOperation.Commit)
end
