-- Дроны-носильщики (по вики экономики v1.1): наземные дроны на колёсах/гусеницах ездят от
-- алхимического стола к трупам и обратно и сбрасывают груз в бак под столешницей (TableDigest).
-- Труп возят по частям: лапу тянет один дрон, тушу гиганта — только несколько вместе
-- (Corpses: record.crew). Ездят по карте, поэтому глухой лабиринт отрезает доход:
-- постройки для них непроходимы, путь ищется по сетке (Grid.GetOccupant).
--
-- Сколько дронов: Economy.tableCarriers (свои у стола) плюс Towers.CarrierStation.carriers за
-- каждую Станцию носильщиков на поле. Стол разбит — дронов нет: везти некуда.
-- Числа движения — Economy (carrierSpeed и прочие).
--
-- Дроны Станции паркуются в её двух боксах (BayL/BayR), несут элемент станции (перекраска,
-- заряд взрыва) и при случайном столкновении с жуком гибнут: заряженный — взрывается по
-- площади, и станция выпускает замену через Economy.carrierRespawnTime. Жуки на дронов и
-- станцию не агрятся (EnemySense их не видит) — столкновение именно случайное.
--
-- Точки подключения для модели и интерфейса: модель дрона — EconomyModels.Carrier
-- (атрибуты State, Loaded, Crew, Element; деталь Cargo), модель станции — EconomyModels.CarrierStation
-- (атрибуты Element, BayOpen1/BayOpen2), папка Workspace.Carriers; на модели стола —
-- атрибуты Carriers (всего дронов) и Unreachable (трупов без проезда).
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")
local RunService = game:GetService("RunService")
local Workspace = game:GetService("Workspace")
local TweenService = game:GetService("TweenService")

local Towers = require(ReplicatedStorage:WaitForChild("Towers"))
local Economy = require(ReplicatedStorage:WaitForChild("Economy"))
local Elements = require(ReplicatedStorage:WaitForChild("Elements"))
local Effects = require(ReplicatedStorage:WaitForChild("Effects"))
local Grid = require(ServerScriptService:WaitForChild("Grid"))
local Corpses = require(ServerScriptService:WaitForChild("Corpses"))
local Arena = require(ReplicatedStorage:WaitForChild("Arena"))
local LabTable = require(ServerScriptService:WaitForChild("LabTable"))
local TableDigest = require(ServerScriptService:WaitForChild("TableDigest"))
local EconomyModels = require(ServerScriptService:WaitForChild("EconomyModels"))
local Targeting = require(ServerScriptService:WaitForChild("Targeting"))
local Impulse = require(ServerScriptService:WaitForChild("Impulse"))

local towersFolder = Workspace:WaitForChild("Towers")

local folder = Workspace:FindFirstChild("Carriers")
if not folder then
	folder = Instance.new("Folder")
	folder.Name = "Carriers"
	folder.Parent = Workspace
end

local Carriers = {}

-- Дом дронов — стол активной локации. Стол клеток сетки не занимает (LabTable), поэтому
-- волна проезда спокойно стартует из его клетки.
local home = nil
local drones = {} -- { model, state, path, index, at, job, share, retire, station, bay, parkCFrame }
local jobs = {} -- [record] = { record, members = {дроны}, arrived = число }

-- Служебное станций: подписки на атрибуты Element и ожидающие респавны боксов.
local stationConns = {} -- [station] = { RBXScriptConnection... }
local respawnTokens = {} -- [station] = { [bay] = token }
local respawnSerial = 0

-- ===== Проезд: одна волна от стола на всю сетку =====
--
-- Дешевле, чем путь на каждый труп: занятость меняется редко (стройка, снос), а трупов
-- десятки. parent[клетка] — откуда в неё пришли от стола; путь к трупу — цепочка родителей.
local flood = nil -- { parent = {}, dist = {} } или nil — пересчитать
local cols = Grid.Cols

local function key(cx, cz)
	return (cz - 1) * cols + cx
end

local NEIGHBOURS = {
	{ 1, 0 }, { -1, 0 }, { 0, 1 }, { 0, -1 },
	{ 1, 1 }, { 1, -1 }, { -1, 1 }, { -1, -1 },
}

-- Дрон проезжает клетку, если в ней ничего не стоит — кроме Станций: из них дроны и выезжают.
local function passable(cx, cz)
	if not Grid.InBounds(cx, cz) then
		return false
	end
	local occupant = Grid.GetOccupant(cx, cz)
	if not occupant then
		return true
	end
	return occupant:GetAttribute("Type") == "CarrierStation"
end

local function buildFlood()
	cols = Grid.Cols
	local parent, dist = {}, {}
	local sx, sz = Grid.ToCell(home:GetPivot().Position)
	local start = key(sx, sz)
	dist[start] = 0
	local queue, head = { { sx, sz } }, 1
	while queue[head] do
		local cell = queue[head]
		head += 1
		local cx, cz = cell[1], cell[2]
		local here = dist[key(cx, cz)]
		for _, step in NEIGHBOURS do
			local nx, nz = cx + step[1], cz + step[2]
			local nk = key(nx, nz)
			-- Диагональ — только если обе смежные клетки проезжие: иначе дрон срезал бы угол постройки.
			if dist[nk] == nil and passable(nx, nz)
				and (step[1] == 0 or step[2] == 0 or (passable(cx + step[1], cz) and passable(cx, cz + step[2]))) then
				dist[nk] = here + 1
				parent[nk] = key(cx, cz)
				table.insert(queue, { nx, nz })
			end
		end
	end
	flood = { parent = parent, dist = dist, cols = cols }
end

local function floodReady()
	if not home or not home.Parent or not LabTable.IsAlive() then
		return nil
	end
	if not flood or flood.cols ~= Grid.Cols then
		buildFlood()
	end
	return flood
end

-- Ближайшая к точке проезжая клетка, до которой есть проезд (труп мог упасть у самой стены).
local function reachableCell(position)
	local f = floodReady()
	if not f then
		return nil
	end
	local cx, cz = Grid.ToCell(position)
	local best, bestDist = nil, math.huge
	for radius = 0, 3 do
		for dz = -radius, radius do
			for dx = -radius, radius do
				if math.max(math.abs(dx), math.abs(dz)) == radius then
					local k = key(cx + dx, cz + dz)
					local d = Grid.InBounds(cx + dx, cz + dz) and f.dist[k]
					if d and d < bestDist then
						best, bestDist = k, d
					end
				end
			end
		end
		if best then
			return best, bestDist
		end
	end
	return nil
end

-- Путь от стола до клетки: точки в мире, спрямлённые по поворотам.
local function pathTo(targetKey)
	local f = flood
	local cells = {}
	local k = targetKey
	while k do
		table.insert(cells, 1, k)
		k = f.parent[k]
	end
	local points = {}
	local lastDir = nil
	for i, cellKey in cells do
		local cz = math.floor((cellKey - 1) / f.cols) + 1
		local cx = cellKey - (cz - 1) * f.cols
		local dir = nil
		if i < #cells then
			dir = cells[i + 1] - cellKey
		end
		if i == 1 or i == #cells or dir ~= lastDir then
			table.insert(points, Grid.ToWorld(cx, cz) + Vector3.new(0, Economy.carrierLift, 0))
		end
		lastDir = dir
	end
	return points
end

Grid.Changed.Event:Connect(function()
	flood = nil
end)

-- ===== Дроны =====

local function setState(drone, state)
	drone.state = state
	if drone.model.Parent then
		drone.model:SetAttribute("State", state)
	end
end

local function setLoaded(drone, loaded)
	drone.model:SetAttribute("Loaded", loaded)
	local cargo = drone.model:FindFirstChild("Cargo")
	if cargo and cargo:IsA("BasePart") then
		cargo.Transparency = loaded and 0 or 1
	end
end

-- Круг стоянок вокруг стола: описан вокруг столешницы (полудиагональ габарита) с запасом,
-- чтобы дрон не стоял в ножках. Габарит — Arena.tableHalf, пока не мерян — LabTable.REACH.
local function homeRing()
	local half = Arena.tableHalf or Vector3.zero
	local radius = math.sqrt(half.X * half.X + half.Z * half.Z)
	if radius <= 0 then
		radius = LabTable.REACH
	end
	return radius + 1
end

local function homePoint(index)
	local center = home:GetPivot().Position
	local angle = index * 2.4
	local ring = homeRing()
	local floor = Grid.ToWorld(Grid.ToCell(center))
	return Vector3.new(center.X + math.cos(angle) * ring, floor.Y + Economy.carrierLift, center.Z + math.sin(angle) * ring)
end

-- Объезд стола по кругу стоянок: от стоянки до точки, где путь выходит из-под стола,
-- прямая шла бы сквозь ножки и бак. Точки — по дуге через ~30°.
local function ringDetour(route, from, to)
	local center = home:GetPivot().Position
	local ring = homeRing()
	local a0 = math.atan2(from.Z - center.Z, from.X - center.X)
	local a1 = math.atan2(to.Z - center.Z, to.X - center.X)
	local turn = (a1 - a0 + math.pi) % (2 * math.pi) - math.pi
	local steps = math.floor(math.abs(turn) / math.rad(30))
	for i = 1, steps do
		local angle = a0 + turn * i / (steps + 1)
		table.insert(route, Vector3.new(center.X + math.cos(angle) * ring, from.Y, center.Z + math.sin(angle) * ring))
	end
end

-- ===== Станции: точки боксов, открытие ворот, элемент дрона =====

local BAY_OFFSET = {
	[1] = Vector3.new(-1.18, 0, 1.55),
	[2] = Vector3.new(1.18, 0, 1.55),
}

-- Мировая точка парковки дрона в боксе станции: маркер BayL/BayR на Root, поднятый на
-- Economy.carrierLift над полом; лицом наружу из кармана — по LookVector станции.
local function bayCFrame(station, bay)
	local pivot = station:GetPivot()
	local root = station:FindFirstChild("Root")
	local attachment = root and root:FindFirstChild(bay == 1 and "BayL" or "BayR")
	local floor
	if attachment and attachment:IsA("Attachment") then
		floor = attachment.WorldPosition
	else
		local offset = BAY_OFFSET[bay] or BAY_OFFSET[2]
		floor = pivot:PointToWorldSpace(Vector3.new(offset.X, -1.6, offset.Z))
	end
	local position = floor + Vector3.new(0, Economy.carrierLift, 0)
	return CFrame.lookAt(position, position + pivot.LookVector)
end

local function openBay(station, bay)
	if station and station.Parent then
		station:SetAttribute("BayOpen" .. bay, Workspace:GetServerTimeNow())
	end
end

local function applyStationElement(station)
	local elementKey = station:GetAttribute("Element")
	for _, drone in drones do
		if drone.station == station then
			drone.model:SetAttribute("Element", elementKey)
		end
	end
end

local function watchStation(station)
	if stationConns[station] then
		return
	end
	local conns = {}
	table.insert(conns, station:GetAttributeChangedSignal("Element"):Connect(function()
		applyStationElement(station)
	end))
	stationConns[station] = conns
end

local function stationDrones(station, bay)
	for _, drone in drones do
		if drone.station == station and drone.bay == bay and not drone.retire then
			return drone
		end
	end
	return nil
end

local function isPendingRespawn(station, bay)
	local tokens = respawnTokens[station]
	return tokens ~= nil and tokens[bay] ~= nil
end

-- Объявлен заранее: scheduleRespawn ниже вызывает его по истечении таймера.
local spawnDrone

local function scheduleRespawn(station, bay)
	if not station or not station.Parent then
		return
	end
	respawnTokens[station] = respawnTokens[station] or {}
	respawnSerial += 1
	local token = respawnSerial
	respawnTokens[station][bay] = token
	task.delay(Economy.carrierRespawnTime, function()
		local tokens = respawnTokens[station]
		if not tokens or tokens[bay] ~= token then
			return
		end
		tokens[bay] = nil
		if not station.Parent or (station:GetAttribute("HP") or 0) <= 0 then
			return
		end
		if not (home and home.Parent and LabTable.IsAlive()) then
			return
		end
		if stationDrones(station, bay) then
			return
		end
		spawnDrone(station, bay)
		openBay(station, bay)
	end)
end

-- ===== Спавн и удаление =====

function spawnDrone(station, bay)
	local model = EconomyModels.Carrier()
	local drone = { model = model, station = station, bay = bay }
	if station then
		local cf = bayCFrame(station, bay)
		drone.at = cf.Position
		drone.parkCFrame = cf
		model:PivotTo(cf)
		model:SetAttribute("Element", station:GetAttribute("Element"))
	else
		drone.at = homePoint(#drones + 1)
		model:PivotTo(CFrame.new(drone.at))
		model:SetAttribute("Element", nil)
	end
	model:SetAttribute("Loaded", false)
	model.Parent = folder
	table.insert(drones, drone)
	setState(drone, "idle")
	setLoaded(drone, false)
	return drone
end

local function removeDrone(drone)
	local index = table.find(drones, drone)
	if index then
		table.remove(drones, index)
	end
	if drone.model.Parent then
		drone.model:Destroy()
	end
end

local function leaveJob(drone)
	local job = drone.job
	drone.job = nil
	if not job then
		return
	end
	if drone.state == "wait" then
		job.arrived = math.max(0, job.arrived - 1)
	end
	local index = table.find(job.members, drone)
	if index then
		table.remove(job.members, index)
	end
	if #job.members == 0 then
		jobs[job.record] = nil
	end
end

-- Дрон разворачивается домой по тому же пути (без груза — задание сорвалось).
local function sendBack(drone, loaded)
	-- Пройденные точки в обратном порядке. Свою стоянку станционный дрон в возврат не берёт:
	-- сначала доезжает до стола, а в бокс едет отдельным переходом "park".
	local back = {}
	local count = math.min(drone.index - 1, #drone.path)
	for i = count, 1, -1 do
		if not (drone.station and i == 1) then
			table.insert(back, drone.path[i])
		end
	end
	if #back == 0 then
		back = { drone.at }
	end
	drone.path, drone.index = back, 1
	setLoaded(drone, loaded)
	setState(drone, "back")
end

-- Из-под стола — в свой бокс станции. Если уже на месте (или станции нет) — просто idle.
local function startPark(drone)
	if not drone.station or not drone.bay then
		setState(drone, "idle")
		return
	end
	local station = drone.station
	if not station.Parent or (station:GetAttribute("HP") or 0) <= 0 then
		setState(drone, "idle")
		return
	end
	local cf = bayCFrame(station, drone.bay)
	drone.at = cf.Position
	drone.parkCFrame = cf
	local position = drone.model:GetPivot().Position
	if (cf.Position - position).Magnitude < 0.2 then
		drone.model:PivotTo(cf)
		setState(drone, "idle")
		return
	end
	drone.path = { position, cf.Position }
	drone.index = 1
	drone.bayOpened = false
	setState(drone, "park")
end

-- ===== Учёт станций и дронов =====

local function presentStations()
	local present = {}
	for _, tower in towersFolder:GetChildren() do
		if tower:GetAttribute("Type") == "CarrierStation" and (tower:GetAttribute("HP") or 0) > 0 then
			present[tower] = true
		end
	end
	return present
end

local function cleanupStations(present)
	-- Отключить подписки и ожидающие респавны сгинувших станций.
	for station in pairs(stationConns) do
		if not present[station] then
			for _, conn in stationConns[station] do
				conn:Disconnect()
			end
			stationConns[station] = nil
		end
	end
	for station in pairs(respawnTokens) do
		if not present[station] then
			respawnTokens[station] = nil
		end
	end
	-- Дроны погибших станций: простаивающих снять сразу, занятых уволить по возвращении.
	for _, drone in table.clone(drones) do
		local station = drone.station
		if station and not present[station] and not drone.retire then
			if drone.state == "idle" then
				removeDrone(drone)
			else
				drone.retire = true
			end
		end
	end
end

-- Число дронов под стол и Станции: новых — сразу, лишних — по мере возвращения.
local function syncCount()
	local alive = home ~= nil and home.Parent ~= nil and LabTable.IsAlive()
	local present = presentStations()
	cleanupStations(present)

	-- Стол разбит — везти некуда, все дроны уходят (простаивающие сразу).
	if not alive then
		for i = #drones, 1, -1 do
			local drone = drones[i]
			if not drone.retire then
				drone.retire = true
				if drone.state == "idle" then
					removeDrone(drone)
				end
			end
		end
	end

	-- Свои дроны стола.
	local baseCount = 0
	for _, drone in drones do
		if not drone.station and not drone.retire then
			baseCount += 1
		end
	end
	local baseWanted = alive and (Economy.tableCarriers or 0) or 0
	while baseCount < baseWanted do
		spawnDrone(nil)
		baseCount += 1
	end
	if baseCount > baseWanted then
		for i = #drones, 1, -1 do
			if baseCount <= baseWanted then
				break
			end
			local drone = drones[i]
			if not drone.station and not drone.retire then
				drone.retire = true
				baseCount -= 1
				if drone.state == "idle" then
					removeDrone(drone)
				end
			end
		end
	end

	-- Два бокса каждой живой станции.
	local perStation = Towers.CarrierStation and Towers.CarrierStation.carriers or 0
	for station in pairs(present) do
		if alive and perStation > 0 then
			watchStation(station)
			for bay = 1, perStation do
				if not stationDrones(station, bay) and not isPendingRespawn(station, bay) then
					spawnDrone(station, bay)
					openBay(station, bay)
				end
			end
		end
	end

	if home and home.Parent then
		local total = 0
		for _, drone in drones do
			if not drone.retire then
				total += 1
			end
		end
		home:SetAttribute("Carriers", total)
	end
end

local function dropAll()
	for _, drone in table.clone(drones) do
		removeDrone(drone)
	end
	table.clear(jobs)
	for station, conns in stationConns do
		for _, conn in conns do
			conn:Disconnect()
		end
	end
	table.clear(stationConns)
	table.clear(respawnTokens)
end

-- Стол сменился (другая локация): дроны прежнего стола пропадают, новые выедут от нового.
local function adoptTable(model)
	if home == model then
		return
	end
	dropAll()
	home = model
	flood = nil
	syncCount()
end

towersFolder.ChildAdded:Connect(function(child)
	if child:GetAttribute("Type") == "CarrierStation" then
		syncCount()
	end
end)
towersFolder.ChildRemoved:Connect(function(child)
	if child:GetAttribute("Type") == "CarrierStation" then
		syncCount()
	end
end)

-- ===== Задания =====

local function idleDrones()
	local list = {}
	for _, drone in drones do
		if drone.state == "idle" and not drone.retire then
			table.insert(list, drone)
		end
	end
	return list
end

local function assign()
	if not floodReady() then
		return
	end
	local free = idleDrones()
	local total = #drones
	local unreachable = 0

	-- Кандидаты: ближние по проезду первыми; бригаду собирают целиком из свободных разом —
	-- тушу Гиганта, на которую дронов пока не хватает, обходят и возят мелочь.
	local candidates = {}
	for _, record in Corpses.Valuable() do
		if not jobs[record] then
			local cellKey, distance = reachableCell(record.position)
			if cellKey then
				table.insert(candidates, { record = record, cell = cellKey, distance = distance })
			else
				unreachable += 1
			end
		end
	end
	if home then
		home:SetAttribute("Unreachable", unreachable)
	end
	if #free == 0 then
		return
	end
	table.sort(candidates, function(a, b)
		return a.distance < b.distance
	end)

	for _, candidate in candidates do
		local crew = candidate.record.crew or 1
		if crew <= #free and crew <= total then
			local path = pathTo(candidate.cell)
			local job = { record = candidate.record, members = {}, arrived = 0 }
			jobs[candidate.record] = job
			for _ = 1, crew do
				local drone = table.remove(free)
				drone.job = job
				-- Из точки стоянки — к первой точке пути и дальше.
				local route = { drone.at }
				if drone.station then
					-- Станционный дрон выезжает из бокса к столу и дальше по общему пути.
					for _, point in path do
						table.insert(route, point)
					end
				else
					-- Точки под самим столом пропускаются: дрон выезжает со своей стоянки рядом.
					local center = home:GetPivot().Position
					local inside = homeRing() - 0.5
					for _, point in path do
						local flat = (point - center) * Vector3.new(1, 0, 1)
						if #route > 1 or flat.Magnitude > inside then
							if #route == 1 then
								ringDetour(route, drone.at, point)
							end
							table.insert(route, point)
						end
					end
				end
				drone.path, drone.index = route, 1
				table.insert(job.members, drone)
				drone.model:SetAttribute("Crew", crew)
				if drone.station and drone.bay then
					openBay(drone.station, drone.bay)
				end
				setState(drone, "out")
			end
		end
		if #free == 0 then
			break
		end
	end
end

-- Все в бригаде на месте: туша уходит с поля, её ценность делится поровну.
local function pickUp(job)
	local value = Corpses.Take(job.record)
	jobs[job.record] = nil
	local share = value / math.max(#job.members, 1)
	for _, drone in job.members do
		drone.job = nil
		drone.share = share
		sendBack(drone, value > 0)
	end
end

local function arrive(drone)
	if drone.state == "out" then
		local job = drone.job
		if not job or not job.record.alive then
			leaveJob(drone)
			sendBack(drone, false)
			return
		end
		job.arrived += 1
		setState(drone, "wait")
		if job.arrived >= #job.members then
			task.delay(Economy.pickupTime, function()
				if jobs[job.record] == job then
					if job.record.alive then
						pickUp(job)
					else
						jobs[job.record] = nil
						for _, member in job.members do
							member.job = nil
							sendBack(member, false)
						end
					end
				end
			end)
		end
	elseif drone.state == "back" then
		local share = drone.share or 0
		drone.share = nil
		setLoaded(drone, false)
		drone.model:SetAttribute("Crew", nil)
		-- Груз — в бак под столешницей. Стол разбит, пока ехали, — груз пропадает.
		if share > 0 then
			TableDigest.Process(share)
		end
		if drone.retire then
			removeDrone(drone)
		elseif drone.station then
			-- Сдал груз у стола — домой в свой бокс станции.
			startPark(drone)
		else
			setState(drone, "idle")
		end
	elseif drone.state == "park" then
		if drone.retire then
			removeDrone(drone)
		else
			setState(drone, "idle")
		end
	end
end

-- ===== Случайная гибель от жуков и взрыв заряженного дрона =====

local function spawnBlast(position, color)
	local ball = Instance.new("Part")
	ball.Shape = Enum.PartType.Ball
	ball.Material = Enum.Material.Neon
	ball.Color = color or Color3.fromRGB(255, 255, 255)
	ball.Anchored = true
	ball.CanCollide = false
	ball.CanQuery = false
	ball.CanTouch = false
	ball.Size = Vector3.new(0.5, 0.5, 0.5)
	ball.CFrame = CFrame.new(position)
	ball.Parent = Workspace
	local radius = Economy.carrierBlastRadius
	local tween = TweenService:Create(ball, TweenInfo.new(0.35, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {
		Size = Vector3.new(radius * 2, radius * 2, radius * 2),
		Transparency = 1,
	})
	tween:Play()
	tween.Completed:Connect(function()
		ball:Destroy()
	end)
end

local function strikeDrone(drone)
	local model = drone.model
	local position = model:GetPivot().Position
	local elementKey = model:GetAttribute("Element")
	local elementData = elementKey and Elements[elementKey]
	local station, bay = drone.station, drone.bay

	leaveJob(drone)
	removeDrone(drone)

	if elementData then
		local damage = Effects.ShotDamage(Economy.carrierBlastDamage, elementData)
		local enemiesFolder = Workspace:FindFirstChild("Enemies")
		if enemiesFolder then
			for _, enemy in Targeting.EnemiesInRange(position, Economy.carrierBlastRadius, enemiesFolder) do
				if enemy.Parent and (enemy:GetAttribute("HP") or 0) > 0 then
					Effects.HitFrom(enemy, position)
					local dealt = Effects.HitDamage(enemy, elementData, damage)
					if dealt > 0 then
						local hp = math.max(0, (enemy:GetAttribute("HP") or 0) - dealt)
						enemy:SetAttribute("HP", hp)
					end
					Effects.Apply(enemy, elementData, dealt, position, nil)
				end
			end
		end
		spawnBlast(position, elementData.color)
		Impulse.Blast(position, Economy.carrierBlastRadius)
	end

	if station and bay then
		scheduleRespawn(station, bay)
	end
end

-- Движение: по точкам пути с постоянной скоростью, груз — медленнее.
RunService.Heartbeat:Connect(function(dt)
	for _, drone in table.clone(drones) do
		local state = drone.state
		if state == "out" or state == "back" or state == "park" then
			-- Туша пропала, пока ехали (съел Пеликан, лопнула, осыпалась в ничто) — домой.
			if state == "out" and drone.job and not drone.job.record.alive then
				local job = drone.job
				jobs[job.record] = nil
				for _, member in table.clone(job.members) do
					member.job = nil
					if member.state == "out" or member.state == "wait" then
						sendBack(member, false)
					end
				end
			end
			local speed = drone.model:GetAttribute("Loaded") and Economy.carrierLoadedSpeed or Economy.carrierSpeed
			local step = speed * dt
			local position = drone.model:GetPivot().Position
			while step > 0 do
				local target = drone.path[drone.index]
				if not target then
					break
				end
				local delta = target - position
				local distance = delta.Magnitude
				if distance <= step then
					position = target
					step -= distance
					drone.index += 1
				else
					position += delta.Unit * step
					step = 0
				end
			end
			local heading = drone.path[drone.index]
			local look = heading and (heading - position) * Vector3.new(1, 0, 1)
			if look and look.Magnitude > 1e-3 then
				drone.model:PivotTo(CFrame.lookAt(position, position + look))
			else
				drone.model:PivotTo(CFrame.new(position) * drone.model:GetPivot().Rotation)
			end
			if state == "park" and not drone.bayOpened and drone.station and drone.bay and drone.parkCFrame then
				if (drone.parkCFrame.Position - position).Magnitude <= 8 then
					drone.bayOpened = true
					openBay(drone.station, drone.bay)
				end
			end
			if drone.index > #drone.path then
				if state == "back" and not drone.station then
					drone.model:PivotTo(CFrame.new(drone.at))
				elseif state == "park" then
					drone.model:PivotTo(drone.parkCFrame or CFrame.new(drone.at))
				end
				arrive(drone)
			end
		end
	end
end)

-- Столкновения: жуки на дронов не агрятся, поэтому проверяем только едущих (вне idle)
-- раз в 0.1 с, а не каждый кадр. Простаивающие в боксе/у стола неприкосновенны.
local HIT_CHECK_INTERVAL = 0.1
local hitAccum = 0
RunService.Heartbeat:Connect(function(dt)
	hitAccum += dt
	if hitAccum < HIT_CHECK_INTERVAL then
		return
	end
	hitAccum = 0
	local enemiesFolder = Workspace:FindFirstChild("Enemies")
	if not enemiesFolder then
		return
	end
	local reach = Economy.carrierHitRadius + 1.5
	for _, drone in table.clone(drones) do
		-- Базовые дроны стола не имеют станции респавна и не заряжаются — сбиваются только станционные.
		if drone.station and not drone.retire and drone.state ~= "idle" and drone.model.Parent then
			local position = drone.model:GetPivot().Position
			if #Targeting.EnemiesInRange(position, reach, enemiesFolder) > 0 then
				strikeDrone(drone)
			end
		end
	end
end)

task.spawn(function()
	while true do
		task.wait(Economy.assignInterval)
		-- Число дронов сверяется заодно с раздачей: стол разбили, починили новым забегом,
		-- Станцию разгрызли — без отдельных подписок на каждое из этого.
		local ok, err = pcall(function()
			syncCount()
			assign()
		end)
		if not ok then
			warn("[Носильщики] " .. tostring(err))
		end
	end
end)

-- Новый забег: дроны и задания прежнего уходят вместе с ним; свои дроны стола выедут заново
-- на следующей раздаче, когда WaveRunner починит стол (LabTable.Reset).
function Carriers.Reset()
	dropAll()
	flood = nil
end

adoptTable(LabTable.Model())
LabTable.OnChanged(adoptTable)

-- Для проверок: сколько дронов и сколько из них в деле.
function Carriers.Stats()
	local busy = 0
	for _, drone in drones do
		if drone.state ~= "idle" then
			busy += 1
		end
	end
	return #drones, busy
end

return Carriers